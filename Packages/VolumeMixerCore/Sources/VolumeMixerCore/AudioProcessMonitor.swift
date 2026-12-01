import AppKit
import CoreAudio
import Darwin
import Foundation

/// 소리를 낼 수 있는 프로세스를 표시할 앱 단위로 묶을 때 쓰는 정보.
struct AppIdentity: Equatable, Sendable {
    var id: AppID
    var name: String
    var bundleURL: URL?
}

enum ProcessIdentityResolver {
    private typealias ResponsibleFunction = @convention(c) (pid_t) -> pid_t

    private static let responsibleFunction: ResponsibleFunction? = {
        guard let handle = dlopen(nil, RTLD_NOW),
              let symbol = dlsym(handle, "responsibility_get_pid_responsible_for_pid") else {
            return nil
        }
        return unsafeBitCast(symbol, to: ResponsibleFunction.self)
    }()

    /// 보조 프로세스는 책임 프로세스(responsible process)를 통해 원래 앱으로 묶는다.
    @MainActor
    static func resolve(pid: pid_t) -> AppIdentity? {
        if let responsible = responsibleFunction?(pid), responsible > 0, responsible != pid,
           let identity = identity(ofPID: responsible) {
            return identity
        }
        return identity(ofPID: pid)
    }

    @MainActor
    private static func identity(ofPID pid: pid_t) -> AppIdentity? {
        if let running = NSRunningApplication(processIdentifier: pid),
           let bundleID = running.bundleIdentifier,
           running.activationPolicy != .prohibited {
            return AppIdentity(id: AppID(bundleID: bundleID), name: running.localizedName ?? bundleID, bundleURL: running.bundleURL)
        }
        guard let path = executablePath(ofPID: pid),
              let appPath = outermostAppBundle(inPath: path),
              let bundle = Bundle(path: appPath),
              let bundleID = bundle.bundleIdentifier else {
            return nil
        }
        let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? URL(fileURLWithPath: appPath).deletingPathExtension().lastPathComponent
        return AppIdentity(id: AppID(bundleID: bundleID), name: name, bundleURL: bundle.bundleURL)
    }

    private static func executablePath(ofPID pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    /// 경로에서 가장 바깥쪽 .app 번들을 찾는다.
    static func outermostAppBundle(inPath path: String) -> String? {
        guard let range = path.range(of: ".app/") else {
            return path.hasSuffix(".app") ? path : nil
        }
        return String(path[path.startIndex..<range.lowerBound]) + ".app"
    }

    /// 여러 앱이 공유하는 번들 ID는 프로세스 단위로 탭을 건다. 번들 ID로 걸면 다른 앱까지 잡힌다.
    static func isSharedBundleID(_ bundleID: String, for app: AppID) -> Bool {
        if bundleID == app.bundleID {
            return false
        }
        return bundleID.isEmpty || bundleID.hasPrefix("com.apple.")
    }
}

/// Core Audio에 연결된 프로세스 하나의 상태.
struct AudioProcessSnapshot: Equatable, Sendable {
    var objectID: AudioObjectID
    var pid: pid_t
    var bundleID: String
    var isRunningOutput: Bool
    var outputDevices: Set<AudioObjectID>
    var identity: AppIdentity?
}

/// 프로세스 목록과 출력 상태 변화를 감시한다.
@MainActor
final class AudioProcessMonitor {
    private(set) var processes: [AudioProcessSnapshot] = []
    var onChange: (() -> Void)?

    private var systemListener: AudioPropertyListener?
    private var processListeners: [AudioObjectID: [AudioPropertyListener]] = [:]
    private var identities: [AudioObjectID: CachedIdentity] = [:]

    private struct CachedIdentity {
        var identity: AppIdentity?
        var resolvedAt: Date
    }

    /// 실행 직후에는 앱 정보를 얻지 못할 수 있어, 찾지 못한 프로세스는 이 시간 뒤에 다시 찾는다.
    private static let identityRetryInterval: TimeInterval = 5

    func start() {
        systemListener = AudioPropertyListener(
            object: audioSystemObject,
            address: propertyAddress(kAudioHardwarePropertyProcessObjectList)
        ) { [weak self] in
            self?.refresh()
        }
        refresh()
    }

    func stop() {
        systemListener?.invalidate()
        systemListener = nil
        processListeners.values.flatMap { $0 }.forEach { $0.invalidate() }
        processListeners.removeAll()
    }

    private func refresh() {
        let objects = AudioProperty.readArray(audioSystemObject, propertyAddress(kAudioHardwarePropertyProcessObjectList), as: AudioObjectID.self)
        let current = Set(objects)
        for (object, listeners) in processListeners where !current.contains(object) {
            listeners.forEach { $0.invalidate() }
            processListeners.removeValue(forKey: object)
            identities.removeValue(forKey: object)
        }

        let ownPID = getpid()
        let now = Date()
        var snapshots: [AudioProcessSnapshot] = []
        for object in objects {
            guard let pid = AudioProperty.read(object, propertyAddress(kAudioProcessPropertyPID), as: pid_t.self),
                  pid != ownPID else {
                continue
            }
            if processListeners[object] == nil {
                processListeners[object] = makeListeners(for: object)
            }
            let identity: AppIdentity?
            if let cached = identities[object],
               cached.identity != nil || now.timeIntervalSince(cached.resolvedAt) < Self.identityRetryInterval {
                identity = cached.identity
            } else {
                identity = ProcessIdentityResolver.resolve(pid: pid)
                identities[object] = CachedIdentity(identity: identity, resolvedAt: now)
            }
            snapshots.append(AudioProcessSnapshot(
                objectID: object,
                pid: pid,
                bundleID: AudioProperty.readString(object, propertyAddress(kAudioProcessPropertyBundleID)) ?? "",
                isRunningOutput: (AudioProperty.read(object, propertyAddress(kAudioProcessPropertyIsRunningOutput), as: UInt32.self) ?? 0) != 0,
                outputDevices: Set(AudioProperty.readArray(
                    object,
                    propertyAddress(kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput),
                    as: AudioObjectID.self
                )),
                identity: identity
            ))
        }
        if snapshots != processes {
            processes = snapshots
            onChange?()
        }
    }

    private func makeListeners(for object: AudioObjectID) -> [AudioPropertyListener] {
        let addresses = [
            propertyAddress(kAudioProcessPropertyIsRunningOutput),
            propertyAddress(kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput),
        ]
        return addresses.compactMap { address in
            AudioPropertyListener(object: object, address: address) { [weak self] in
                self?.refresh()
            }
        }
    }
}
