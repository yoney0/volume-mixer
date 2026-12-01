import Foundation
import Testing
@testable import VolumeMixerCore

/// 디스크에 파일을 남기지 않는 저장소.
private final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private var values: [String: Any] = [:]

    override func set(_ value: Any?, forKey key: String) {
        values[key] = value
    }

    override func data(forKey key: String) -> Data? {
        values[key] as? Data
    }
}

/// 장치 흉내. 쓴 횟수를 세고, 하드웨어 단계에 맞춰 값을 반올림할 수 있다.
private final class FakeEndpoint: VolumeEndpoint {
    var volume: Float?
    var isMuted: Bool?
    var volumeStep: Float?
    private(set) var volumeWrites = 0

    /// 값을 주지 않으면 그 조절 기능이 없는 장치다.
    init(volume: Float? = nil, isMuted: Bool? = nil, volumeStep: Float? = nil) {
        self.volume = volume
        self.isMuted = isMuted
        self.volumeStep = volumeStep
    }

    var controls: AudioDevice.Controls? {
        AudioDevice.Controls(volume: volume, canSetVolume: volume != nil, isMuted: isMuted, canSetMute: isMuted != nil)
    }

    func setVolume(_ newVolume: Float) {
        volumeWrites += 1
        if let volumeStep {
            volume = (newVolume / volumeStep).rounded() * volumeStep
        } else {
            volume = newVolume
        }
    }

    func setMuted(_ muted: Bool) {
        isMuted = muted
    }
}

/// 사용자가 볼륨 키나 패널로 시스템 볼륨을 바꾼다.
@MainActor
private func userSets(_ volume: Float, _ sync: SystemVolumeSync, _ virtual: FakeEndpoint) {
    virtual.volume = volume
    sync.virtualDidChange()
}

@MainActor
@Suite("장치별 시스템 볼륨")
struct SystemVolumeSyncTests {
    private let defaults = MemoryDefaults()
    private let virtual = FakeEndpoint(volume: 1, isMuted: false)

    private func makeSync() -> SystemVolumeSync {
        SystemVolumeSync(virtual: virtual, defaults: defaults)
    }

    @Test("처음 보는 장치는 자기 볼륨을 따른다")
    func newDeviceKeepsItsOwnVolume() {
        let sync = makeSync()
        let device = FakeEndpoint(volume: 0.2, isMuted: false)
        #expect(sync.attach(uid: "a", endpoint: device) == false)
        #expect(virtual.volume == 0.2)
        #expect(device.volumeWrites == 0)
    }

    @Test("볼륨이 없는 처음 보는 장치는 지금 값을 이어받는다")
    func newSoftwareDeviceInheritsCurrentVolume() {
        let sync = makeSync()
        virtual.volume = 0.4
        #expect(sync.attach(uid: "software", endpoint: FakeEndpoint()) == false)
        #expect(virtual.volume == 0.4)
    }

    @Test("다른 장치로 바꿨다가 돌아오면 그 장치에 설정한 값으로 돌아온다")
    func restoresEachDeviceVolume() {
        let sync = makeSync()
        let first = FakeEndpoint(volume: 0.2, isMuted: false)
        let second = FakeEndpoint(volume: 0.8, isMuted: false)
        sync.attach(uid: "a", endpoint: first)
        userSets(0.5, sync, virtual)
        #expect(first.volume == 0.5)

        sync.attach(uid: "b", endpoint: second)
        #expect(virtual.volume == 0.8)
        #expect(first.volume == 0.5)
        userSets(0.7, sync, virtual)

        #expect(sync.attach(uid: "a", endpoint: first) == true)
        #expect(virtual.volume == 0.5)
        #expect(second.volume == 0.7)

        #expect(sync.attach(uid: "b", endpoint: second) == true)
        #expect(virtual.volume == 0.7)
        #expect(first.volume == 0.5)
    }

    @Test("볼륨이 없는 장치도 장치마다 값을 기억한다")
    func remembersSoftwareDeviceVolume() {
        let sync = makeSync()
        let hardware = FakeEndpoint(volume: 0.2, isMuted: false)
        let software = FakeEndpoint()
        sync.attach(uid: "hardware", endpoint: hardware)
        sync.attach(uid: "software", endpoint: software)
        #expect(virtual.volume == 0.2)
        userSets(0.6, sync, virtual)

        sync.attach(uid: "hardware", endpoint: hardware)
        #expect(virtual.volume == 0.2)
        #expect(hardware.volume == 0.2)

        sync.attach(uid: "software", endpoint: software)
        #expect(virtual.volume == 0.6)
        #expect(hardware.volume == 0.2)
    }

    @Test("떠나 있는 동안 바뀐 장치 값보다 설정해 둔 값이 우선한다")
    func savedVolumeWinsOverDeviceValue() {
        let sync = makeSync()
        let device = FakeEndpoint(volume: 0.5, isMuted: false)
        sync.attach(uid: "a", endpoint: device)
        sync.attach(uid: "b", endpoint: FakeEndpoint(volume: 0.8, isMuted: false))
        device.volume = 0.9

        sync.attach(uid: "a", endpoint: device)
        #expect(virtual.volume == 0.5)
        #expect(device.volume == 0.5)
    }

    @Test("앱을 다시 실행해도 기억한다")
    func survivesRestart() {
        let sync = makeSync()
        sync.attach(uid: "a", endpoint: FakeEndpoint(volume: 0.2, isMuted: false))
        userSets(0.5, sync, virtual)
        sync.saveNow()

        // 드라이버가 다시 올라오면 가상 장치는 100%에서 시작한다.
        virtual.volume = 1
        let device = FakeEndpoint(volume: 0.9, isMuted: false)
        #expect(makeSync().attach(uid: "a", endpoint: device) == true)
        #expect(virtual.volume == 0.5)
        #expect(device.volume == 0.5)
    }

    @Test("되돌린 직후 장치가 스스로 바꾼 값은 무시하고 다시 맞춘다")
    func ignoresDeviceChangesWhileSettling() {
        let sync = makeSync()
        let device = FakeEndpoint(volume: 0.5, isMuted: false)
        sync.attach(uid: "a", endpoint: device)
        sync.attach(uid: "b", endpoint: FakeEndpoint(volume: 0.8, isMuted: false))
        sync.attach(uid: "a", endpoint: device)

        device.volume = 0.9
        sync.targetDidChange()
        #expect(virtual.volume == 0.5)

        sync.finishSettling()
        #expect(device.volume == 0.5)
        #expect(virtual.volume == 0.5)
    }

    @Test("되돌린 직후에도 사용자가 바꾼 값은 바로 적용하고 기억한다")
    func acceptsUserChangesWhileSettling() {
        let sync = makeSync()
        let device = FakeEndpoint(volume: 0.5, isMuted: false)
        let other = FakeEndpoint(volume: 0.8, isMuted: false)
        sync.attach(uid: "a", endpoint: device)
        sync.attach(uid: "b", endpoint: other)
        sync.attach(uid: "a", endpoint: device)

        userSets(0.6, sync, virtual)
        #expect(device.volume == 0.6)
        sync.finishSettling()
        #expect(device.volume == 0.6)

        sync.attach(uid: "b", endpoint: other)
        sync.attach(uid: "a", endpoint: device)
        #expect(virtual.volume == 0.6)
    }

    @Test("안정된 뒤 장치 쪽에서 바꾼 값은 시스템 볼륨과 기억에 반영한다")
    func followsDeviceChangesAfterSettling() {
        let sync = makeSync()
        let device = FakeEndpoint(volume: 0.5, isMuted: false)
        let other = FakeEndpoint(volume: 0.8, isMuted: false)
        sync.attach(uid: "a", endpoint: device)
        sync.attach(uid: "b", endpoint: other)
        sync.attach(uid: "a", endpoint: device)
        sync.finishSettling()

        device.volume = 0.3
        sync.targetDidChange()
        #expect(virtual.volume == 0.3)

        sync.attach(uid: "b", endpoint: other)
        sync.attach(uid: "a", endpoint: device)
        #expect(virtual.volume == 0.3)
    }

    @Test("하드웨어 단계 때문에 값이 달라져도 쓰기를 반복하지 않는다")
    func quantizedDeviceConverges() {
        let sync = makeSync()
        let device = FakeEndpoint(volume: 0.5, isMuted: false, volumeStep: 0.0625)
        sync.attach(uid: "a", endpoint: device)
        let virtualWrites = virtual.volumeWrites

        userSets(0.3, sync, virtual)
        #expect(device.volume == 0.3125)
        // 쓴 직후 장치가 알려 오는 값은 무시하고, 기다리는 시간이 끝나면 한 번만 더 맞춘다.
        sync.targetDidChange()
        #expect(virtual.volume == 0.3)
        sync.finishEchoWindow()
        // 그 뒤 장치의 변화 알림과 그에 따른 가상 장치 변화 알림이 차례로 온다.
        sync.targetDidChange()
        #expect(virtual.volume == 0.3125)
        sync.virtualDidChange()
        sync.targetDidChange()

        #expect(device.volumeWrites == 2)
        #expect(virtual.volumeWrites == virtualWrites + 1)
    }

    @Test("시스템 볼륨을 빠르게 바꾸는 동안 장치가 늦게 알린 예전 값으로 되돌아가지 않는다")
    func ignoresLateDeviceEchoes() {
        let sync = makeSync()
        let device = FakeEndpoint(volume: 0.5, isMuted: false)
        sync.attach(uid: "a", endpoint: device)

        userSets(0.52, sync, virtual)
        userSets(0.56, sync, virtual)
        // 장치가 앞서 받은 값을 늦게 알려 온다.
        device.volume = 0.52
        sync.targetDidChange()
        #expect(virtual.volume == 0.56)

        userSets(0.6, sync, virtual)
        #expect(device.volume == 0.6)
    }

    @Test("기다리는 시간이 끝나면 마지막 값을 장치에 다시 맞추고, 그 뒤 장치에서 바꾼 값은 따른다")
    func resyncsAfterEchoWindow() {
        let sync = makeSync()
        let device = FakeEndpoint(volume: 0.5, isMuted: false)
        sync.attach(uid: "a", endpoint: device)

        userSets(0.7, sync, virtual)
        // 장치가 중간 값에 머물러 있다.
        device.volume = 0.6
        sync.targetDidChange()
        #expect(virtual.volume == 0.7)

        sync.finishEchoWindow()
        #expect(device.volume == 0.7)

        device.volume = 0.3
        sync.targetDidChange()
        #expect(virtual.volume == 0.3)
    }

    @Test("음소거를 바꾼 직후 장치가 늦게 알린 예전 상태로 되돌아가지 않는다")
    func ignoresLateMuteEcho() {
        let sync = makeSync()
        let device = FakeEndpoint(volume: 0.5, isMuted: false)
        sync.attach(uid: "a", endpoint: device)

        virtual.isMuted = true
        sync.virtualDidChange()
        #expect(device.isMuted == true)
        device.isMuted = false
        sync.targetDidChange()
        #expect(virtual.isMuted == true)
    }

    @Test("장치 볼륨을 바로 바꾸면 시스템 볼륨도 함께 바뀌고, 장치가 늦게 알린 값으로 되돌아가지 않는다")
    func directTargetChangeMovesSystemVolume() {
        let sync = makeSync()
        let device = FakeEndpoint(volume: 0.5, isMuted: false)
        sync.attach(uid: "a", endpoint: device)

        sync.targetWillChange(volume: 0.6, muted: nil)
        device.setVolume(0.6)
        #expect(virtual.volume == 0.6)
        sync.targetWillChange(volume: 0.7, muted: true)
        device.setVolume(0.7)
        device.setMuted(true)
        #expect(virtual.volume == 0.7)
        #expect(virtual.isMuted == true)

        // 장치가 앞서 받은 값을 늦게 알려 온다.
        device.volume = 0.6
        sync.targetDidChange()
        #expect(virtual.volume == 0.7)

        sync.finishEchoWindow()
        #expect(device.volume == 0.7)
    }

    @Test("다른 장치로 바뀌면 앞 장치에서 기다리던 것을 이어 가지 않는다")
    func newTargetDoesNotInheritEchoWindow() {
        let sync = makeSync()
        sync.attach(uid: "a", endpoint: FakeEndpoint(volume: 0.5, isMuted: false))
        userSets(0.7, sync, virtual)

        let other = FakeEndpoint(volume: 0.4, isMuted: false)
        sync.attach(uid: "b", endpoint: other)
        other.volume = 0.2
        sync.targetDidChange()
        #expect(virtual.volume == 0.2)
    }

    @Test("음소거도 장치마다 기억한다")
    func remembersMutePerDevice() {
        let sync = makeSync()
        let hardware = FakeEndpoint(volume: 0.5, isMuted: false)
        let software = FakeEndpoint()
        let other = FakeEndpoint(volume: 0.8, isMuted: false)
        sync.attach(uid: "hardware", endpoint: hardware)
        virtual.isMuted = true
        sync.virtualDidChange()
        #expect(hardware.isMuted == true)

        sync.attach(uid: "other", endpoint: other)
        #expect(virtual.isMuted == false)

        sync.attach(uid: "software", endpoint: software)
        #expect(virtual.isMuted == false)
        virtual.isMuted = true
        sync.virtualDidChange()

        sync.attach(uid: "other", endpoint: other)
        #expect(virtual.isMuted == false)
        #expect(other.isMuted == false)

        sync.attach(uid: "hardware", endpoint: hardware)
        #expect(virtual.isMuted == true)

        sync.attach(uid: "software", endpoint: software)
        #expect(virtual.isMuted == true)
    }

    @Test("장치가 사라져 있는 동안 바뀐 값은 그 장치에 기억하지 않는다")
    func doesNotRememberWithoutTarget() {
        let sync = makeSync()
        let device = FakeEndpoint(volume: 0.5, isMuted: false)
        sync.attach(uid: "a", endpoint: device)
        sync.attach(uid: nil, endpoint: nil)
        userSets(0.9, sync, virtual)
        #expect(device.volume == 0.5)

        #expect(sync.attach(uid: "a", endpoint: device) == true)
        #expect(virtual.volume == 0.5)
    }

    @Test("저장값이 깨져 있으면 처음 보는 장치처럼 다룬다")
    func ignoresCorruptedStorage() {
        defaults.set(Data("깨진 값".utf8), forKey: "systemVolumes.v1")
        let device = FakeEndpoint(volume: 0.2, isMuted: false)
        #expect(makeSync().attach(uid: "a", endpoint: device) == false)
        #expect(virtual.volume == 0.2)
    }
}
