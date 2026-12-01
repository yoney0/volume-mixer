import CoreAudio
import Foundation

/// 볼륨과 음소거를 읽고 쓸 수 있는 출력 장치 한쪽.
protocol VolumeEndpoint {
    var controls: AudioDevice.Controls? { get }
    func setVolume(_ volume: Float)
    func setMuted(_ muted: Bool)
}

struct AudioDeviceVolumeEndpoint: VolumeEndpoint {
    let device: AudioObjectID

    var controls: AudioDevice.Controls? {
        DeviceControls.controls(device, .output)
    }

    func setVolume(_ volume: Float) {
        DeviceControls.setVolume(volume, device: device, scope: .output)
    }

    func setMuted(_ muted: Bool) {
        DeviceControls.setMuted(muted, device: device, scope: .output)
    }
}

/// 시스템 볼륨(가상 장치)과 실제 출력 장치의 볼륨을 맞추고, 장치마다 마지막 값을 기억한다.
///
/// 기억해 둔 값이 있는 장치로 바뀌면 그 값으로 되돌린다. 처음 보는 장치는 자기 볼륨을 따르고, 볼륨이 없는 장치는 지금 값을 이어받는다.
@MainActor
final class SystemVolumeSync {
    /// 복원한 직후에 장치가 스스로 보내는 볼륨 변화를 무시하는 시간. 블루투스 장치는 연결된 뒤 값을 다시 알릴 수 있다.
    static let settleDuration: TimeInterval = 2
    /// 앱이 장치의 볼륨을 바꾼 뒤 장치가 알려 오는 값을 무시하는 시간.
    /// 장치는 바뀐 값을 늦게 알리기도 해서, 휠을 빠르게 돌리는 동안 앞서 쓴 값이 돌아와 시스템 볼륨을 되돌리지 않게 한다.
    static let echoDuration: TimeInterval = 1

    private struct SavedVolume: Codable, Equatable {
        var volume: Float
        var isMuted: Bool
    }

    private static let storageKey = "systemVolumes.v1"
    private static let saveDelay: TimeInterval = 0.5
    /// 볼륨 값이 서로를 다시 바꾸지 않도록, 이보다 크게 다를 때만 쓴다.
    private static let tolerance: Float = 0.001

    private let virtual: VolumeEndpoint
    private let defaults: UserDefaults
    /// 키는 장치 UID다.
    private var saved: [String: SavedVolume] = [:]
    private var targetUID: String?
    private var target: VolumeEndpoint?
    private var isSettling = false
    private var isAwaitingEcho = false
    private var echoTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?

    init(virtual: VolumeEndpoint, defaults: UserDefaults = .standard) {
        self.virtual = virtual
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let stored = try? JSONDecoder().decode([String: SavedVolume].self, from: data) {
            saved = stored
        }
    }

    /// 실제 출력 장치가 바뀌었을 때 호출한다. 기억해 둔 값을 되돌렸으면 true를 돌려주고, 안정되면 `finishSettling`을 호출해야 한다.
    @discardableResult
    func attach(uid: String?, endpoint: VolumeEndpoint?) -> Bool {
        // 지금 값은 떠나는 장치의 것이다.
        rememberCurrent()
        isSettling = false
        stopAwaitingEcho()
        guard let uid, let endpoint else {
            targetUID = nil
            target = nil
            return false
        }
        targetUID = uid
        target = endpoint
        if let stored = saved[uid] {
            restore(stored)
            isSettling = true
            return true
        }
        syncVirtualFromTarget()
        rememberCurrent()
        return false
    }

    /// 볼륨 키나 패널로 시스템 볼륨이 바뀌었다.
    func virtualDidChange() {
        syncTargetFromVirtual()
        rememberCurrent()
    }

    /// 실제 장치의 볼륨이 바뀌었다. 앱이 장치의 볼륨을 바꾼 직후라면 앞서 쓴 값이 늦게 돌아온 것으로 보고 무시한다.
    func targetDidChange() {
        guard !isSettling, !isAwaitingEcho else { return }
        syncVirtualFromTarget()
        rememberCurrent()
    }

    /// 패널이나 MCP가 실제 장치의 볼륨이나 음소거를 바로 바꾸기 직전이다.
    /// 시스템 볼륨을 같은 값으로 맞추고, 장치가 알려 오는 값은 잠시 무시한다.
    func targetWillChange(volume: Float?, muted: Bool?) {
        guard target != nil, let current = virtual.controls else { return }
        startAwaitingEcho()
        if let volume, abs(volume - (current.volume ?? -1)) > Self.tolerance {
            virtual.setVolume(volume)
        }
        if let muted, muted != current.isMuted {
            virtual.setMuted(muted)
        }
        rememberCurrent()
    }

    func finishSettling() {
        guard isSettling else { return }
        isSettling = false
        syncTargetFromVirtual()
    }

    /// 장치가 알려 오는 값을 무시하는 시간이 끝났다. 장치가 마지막 값을 놓쳤으면 한 번 더 맞춘다.
    /// 이때는 다시 기다리지 않으므로, 하드웨어 단계 때문에 다른 값이 돌아와도 쓰기가 되풀이되지 않는다.
    func finishEchoWindow() {
        guard isAwaitingEcho else { return }
        stopAwaitingEcho()
        syncTargetFromVirtual(awaitingEcho: false)
    }

    /// 앱을 끝내기 전에 호출한다.
    func saveNow() {
        saveTask?.cancel()
        saveTask = nil
        if let data = try? JSONEncoder().encode(saved) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    private func restore(_ stored: SavedVolume) {
        guard let controls = virtual.controls else { return }
        if abs(stored.volume - (controls.volume ?? -1)) > Self.tolerance {
            virtual.setVolume(stored.volume)
        }
        if stored.isMuted != controls.isMuted {
            virtual.setMuted(stored.isMuted)
        }
        syncTargetFromVirtual()
    }

    private func syncVirtualFromTarget() {
        guard let controls = target?.controls, let current = virtual.controls else { return }
        if controls.canSetVolume, let volume = controls.volume, abs(volume - (current.volume ?? -1)) > Self.tolerance {
            virtual.setVolume(volume)
        }
        if controls.canSetMute, let muted = controls.isMuted, muted != current.isMuted {
            virtual.setMuted(muted)
        }
    }

    /// 시스템 볼륨을 장치에 쓴다. 썼으면 장치가 알려 오는 값을 잠시 무시한다.
    private func syncTargetFromVirtual(awaitingEcho: Bool = true) {
        guard let target, let controls = target.controls, let current = virtual.controls else { return }
        var didWrite = false
        if controls.canSetVolume, let volume = current.volume, abs(volume - (controls.volume ?? -1)) > Self.tolerance {
            target.setVolume(volume)
            didWrite = true
        }
        if controls.canSetMute, let muted = current.isMuted, muted != controls.isMuted {
            target.setMuted(muted)
            didWrite = true
        }
        if didWrite, awaitingEcho {
            startAwaitingEcho()
        }
    }

    /// 장치가 알려 오는 값을 무시하기 시작한다. 이미 기다리는 중이면 기다리는 시간을 처음부터 다시 잰다.
    private func startAwaitingEcho() {
        isAwaitingEcho = true
        echoTask?.cancel()
        echoTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.echoDuration))
            guard let self, !Task.isCancelled else { return }
            self.finishEchoWindow()
        }
    }

    private func stopAwaitingEcho() {
        isAwaitingEcho = false
        echoTask?.cancel()
        echoTask = nil
    }

    private func rememberCurrent() {
        guard let targetUID, let controls = virtual.controls, let volume = controls.volume else { return }
        let current = SavedVolume(volume: volume, isMuted: controls.isMuted ?? false)
        guard saved[targetUID] != current else { return }
        saved[targetUID] = current
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.saveDelay))
            guard let self, !Task.isCancelled else { return }
            self.saveNow()
        }
    }
}
