import AppKit
import CoreAudio
import Foundation
import Observation

/// 앱별 설정. 보조 프로세스의 번들 ID를 기억해 두면 앱을 다시 실행했을 때 첫 소리부터 음량이 적용된다.
struct AppVolumeRecord: Codable, Equatable, Sendable {
    var volume: AppVolume = .unity
    var helperBundleIDs: Set<String> = []
}

/// `AppVolumeControlling`의 구현. 원하는 상태를 저장하고 재조정 결과를 엔진에 전달한다.
@MainActor
@Observable
public final class AppVolumeController: AppVolumeControlling {
    public private(set) var apps: [AudioApp] = []
    public private(set) var permission: AudioCapturePermission.State = .notDetermined

    private static let storageKey = "appVolumes.v1"
    /// 장치 전환 중에는 상태가 여러 번 바뀌므로 잠시 모아서 처리한다.
    private static let settleDelay: TimeInterval = 0.25
    private static let quickDelay: TimeInterval = 0.05
    /// 깨어난 직후에는 장치가 준비되지 않았을 수 있어 잠시 기다린다.
    private static let wakeDelay: TimeInterval = 1

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let monitor = AudioProcessMonitor()
    @ObservationIgnored private let engine = TapEngine()
    @ObservationIgnored private var reconciler = AppTapReconciler()
    @ObservationIgnored private var records: [AppID: AppVolumeRecord] = [:]
    @ObservationIgnored private var statuses: [AppID: AppAudioStatus] = [:]
    @ObservationIgnored private var lastPlayedAt: [AppID: Date] = [:]
    @ObservationIgnored private var previouslyActiveApps: Set<AppID> = []
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    @ObservationIgnored private var systemListeners: [AudioPropertyListener] = []
    @ObservationIgnored private var reconcileTask: Task<Void, Never>?
    @ObservationIgnored private var deadlineTask: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var isRequestingPermission = false
    @ObservationIgnored private var currentGroups: [AppID: AppGroup] = [:]

    @ObservationIgnored private var lastDriverGains: [String: Float]?

    /// 가상 드라이버가 설치돼 있으면 설정한다. 이때는 프로세스 탭과 시스템 오디오 녹음 권한을 쓰지 않는다.
    @ObservationIgnored public var driverBackend: VirtualOutputRouter? {
        didSet {
            if driverBackend != nil {
                permission = .authorized
            }
        }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let stored = try? JSONDecoder().decode([String: AppVolumeRecord].self, from: data) {
            records = Dictionary(uniqueKeysWithValues: stored.map { (AppID(bundleID: $0.key), $0.value) })
        }
        permission = AudioCapturePermission.current()
    }

    public func start() {
        engine.onSessionStarted = { [weak self] app in
            guard let self else { return }
            self.reconciler.sessionDidStart(app)
            self.reconcile()
        }
        engine.onSessionFailed = { [weak self] app, error in
            guard let self else { return }
            self.reconciler.sessionDidFail(app, error: error, now: Date())
            self.reconcile()
        }
        monitor.onChange = { [weak self] in
            self?.scheduleReconcile(after: Self.settleDelay)
        }
        monitor.start()

        let selectors = [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDevices]
        systemListeners = selectors.compactMap { selector in
            AudioPropertyListener(object: audioSystemObject, address: propertyAddress(selector)) { [weak self] in
                self?.scheduleReconcile(after: Self.settleDelay)
            }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.reconciler.invalidateSessions()
                self.scheduleReconcile(after: Self.wakeDelay)
            }
        }
        reconcile()
    }

    /// 앱을 끝내기 전에 호출한다. 모든 탭을 정리하고 설정을 저장한다.
    public func stop() {
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        wakeObserver = nil
        systemListeners.forEach { $0.invalidate() }
        systemListeners.removeAll()
        monitor.stop()
        reconcileTask?.cancel()
        deadlineTask?.cancel()
        saveNow()
        engine.stopAllAndWait()
    }

    // MARK: - AppVolumeControlling

    public func volume(of app: AppID) -> AppVolume {
        records[app]?.volume ?? .unity
    }

    public func status(of app: AppID) -> AppAudioStatus {
        statuses[app] ?? .passthrough
    }

    public func setVolume(_ level: Float, for app: AppID) {
        update(app) { $0.level = AppVolume(level: level).level }
    }

    public func setMuted(_ muted: Bool, for app: AppID) {
        update(app) { $0.isMuted = muted }
    }

    public func reset(_ app: AppID) {
        update(app) { $0 = .unity }
    }

    /// 권한 상태를 다시 읽는다. 패널을 열 때 호출한다.
    public func refreshPermission() {
        guard driverBackend == nil else { return }
        let current = AudioCapturePermission.current()
        if current != permission {
            permission = current
            scheduleReconcile(after: Self.quickDelay)
        }
    }

    // MARK: - 내부

    private func update(_ app: AppID, _ change: (inout AppVolume) -> Void) {
        var record = records[app] ?? AppVolumeRecord()
        change(&record.volume)
        records[app] = record
        engine.setGainImmediately(record.volume.gain, for: app)
        pushDriverGains()
        if let index = apps.firstIndex(where: { $0.id == app }) {
            apps[index].volume = record.volume
        }
        scheduleSave()
        scheduleReconcile(after: Self.quickDelay)
    }

    private func scheduleReconcile(after delay: TimeInterval) {
        guard reconcileTask == nil else { return }
        reconcileTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            self.reconcileTask = nil
            self.reconcile()
        }
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(0.5))
            guard let self, !Task.isCancelled else { return }
            self.saveNow()
        }
    }

    private func saveNow() {
        let stored = Dictionary(uniqueKeysWithValues: records.map { ($0.key.bundleID, $0.value) })
        if let data = try? JSONEncoder().encode(stored) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    private struct AppGroup {
        var identity: AppIdentity
        var processes: [AudioProcessSnapshot] = []
        var isPlaying: Bool { processes.contains(where: \.isRunningOutput) }
        var outputDevices: Set<AudioObjectID> {
            processes.reduce(into: []) { $0.formUnion($1.outputDevices) }
        }
    }

    private func reconcile() {
        let now = Date()
        let currentPermission = driverBackend != nil ? .authorized : AudioCapturePermission.current()
        if currentPermission != permission {
            permission = currentPermission
        }

        var groups: [AppID: AppGroup] = [:]
        for process in monitor.processes {
            guard let identity = process.identity else { continue }
            groups[identity.id, default: AppGroup(identity: identity)].processes.append(process)
        }

        currentGroups = groups

        // 조절 중인 앱의 보조 프로세스 번들 ID를 기억한다.
        var didLearnHelper = false
        for (app, group) in groups where records[app] != nil {
            for process in group.processes where !process.bundleID.isEmpty
                && process.bundleID != app.bundleID
                && !ProcessIdentityResolver.isSharedBundleID(process.bundleID, for: app) {
                if records[app]?.helperBundleIDs.insert(process.bundleID).inserted == true {
                    didLearnHelper = true
                }
            }
        }
        if didLearnHelper {
            scheduleSave()
        }

        let desired = records.mapValues(\.volume)
        var targets: [AppID: TapTarget] = [:]
        var routes: [AppID: Result<OutputRoute, AppVolumeError>] = [:]
        let routeResolver = OutputRouteResolver()
        for (app, volume) in desired where driverBackend == nil && (!volume.isUnity || reconciler.hasSession(for: app)) {
            var target = TapTarget(bundleIDs: [app.bundleID])
            target.bundleIDs.formUnion(records[app]?.helperBundleIDs ?? [])
            for process in groups[app]?.processes ?? []
            where ProcessIdentityResolver.isSharedBundleID(process.bundleID, for: app) {
                target.processObjects.insert(process.objectID)
            }
            targets[app] = target
            routes[app] = routeResolver.route(forProcessDevices: groups[app]?.outputDevices ?? [])
        }

        let activeApps = Set(groups.filter { $0.value.isPlaying }.keys)
        // 소리가 멈춘 시점부터 목록 유지 시간을 센다.
        for app in activeApps.union(previouslyActiveApps) {
            lastPlayedAt[app] = now
        }
        previouslyActiveApps = activeApps

        if let driverBackend {
            pushDriverGains()
            statuses = driverStatuses(desired: desired, groups: groups, activeApps: activeApps, router: driverBackend)
            rebuildApps(groups: groups, now: now)
            scheduleDeadline(nil, now: now)
            return
        }

        let input = AppTapReconciler.Input(
            desired: desired,
            targets: targets,
            activeApps: activeApps,
            routes: routes,
            permission: currentPermission
        )
        let output = reconciler.reconcile(input, now: now)
        statuses = output.statuses
        // 음량을 바꾸기 전에도 조절할 수 없는 앱을 알 수 있게 한다.
        for (app, group) in groups where statuses[app] == nil {
            if case .failure(.unsupportedOutput) = routeResolver.route(forProcessDevices: group.outputDevices) {
                statuses[app] = .failed(.unsupportedOutput)
            }
        }
        engine.perform(output.actions)

        if currentPermission == .notDetermined, desired.values.contains(where: { !$0.isUnity }) {
            requestPermission()
        }

        rebuildApps(groups: groups, now: now)
        scheduleDeadline(output.nextDeadline, now: now)
    }

    /// 조절 중인 앱의 음량을 드라이버에 알린다. 슬라이더를 움직일 때는 재조정을 기다리지 않는다.
    private func pushDriverGains() {
        guard let driverBackend else { return }
        var gains: [String: Float] = [:]
        for (app, record) in records where !record.volume.isUnity {
            let gain = record.volume.gain
            gains[app.bundleID] = gain
            for helper in record.helperBundleIDs {
                gains[helper] = gain
            }
            // 여러 앱이 공유하는 번들 ID는 프로세스 단위로 지정한다.
            for process in currentGroups[app]?.processes ?? []
            where ProcessIdentityResolver.isSharedBundleID(process.bundleID, for: app) {
                gains["pid:\(process.pid)"] = gain
            }
        }
        guard gains != lastDriverGains else { return }
        lastDriverGains = gains
        driverBackend.setGains(gains)
    }

    /// 가상 장치를 거치지 않고 다른 장치로 직접 내보내는 앱은 조절할 수 없다.
    /// 음량을 바꾸기 전에도 알 수 있게, 음량을 바꾼 앱뿐 아니라 소리를 내는 앱을 모두 살핀다.
    private func driverStatuses(
        desired: [AppID: AppVolume],
        groups: [AppID: AppGroup],
        activeApps: Set<AppID>,
        router: VirtualOutputRouter
    ) -> [AppID: AppAudioStatus] {
        var result: [AppID: AppAudioStatus] = [:]
        for app in Set(groups.keys).union(desired.keys) {
            result[app] = Self.driverStatus(
                volume: desired[app],
                outputDevices: groups[app]?.outputDevices ?? [],
                virtualDevice: router.virtualDevice,
                isActive: activeApps.contains(app)
            )
        }
        return result
    }

    /// 드라이버를 쓸 때 앱 하나의 상태. 다른 장치로 직접 내보내는 앱은 음량과 상관없이 조절할 수 없다.
    /// 조절할 수 있고 음량을 바꾸지 않은 앱은 nil이다.
    nonisolated static func driverStatus(
        volume: AppVolume?,
        outputDevices: Set<AudioObjectID>,
        virtualDevice: AudioObjectID,
        isActive: Bool
    ) -> AppAudioStatus? {
        if !outputDevices.isEmpty, !outputDevices.contains(virtualDevice) {
            return .failed(.unsupportedOutput)
        }
        guard let volume, !volume.isUnity else { return nil }
        return isActive ? .active : .waitingForApp
    }

    private func requestPermission() {
        guard !isRequestingPermission else { return }
        isRequestingPermission = true
        Task { [weak self] in
            _ = await AudioCapturePermission.request()
            guard let self else { return }
            self.isRequestingPermission = false
            self.reconcile()
        }
    }

    private func rebuildApps(groups: [AppID: AppGroup], now: Date) {
        var visible: [AudioApp] = []
        for (app, group) in groups {
            let volume = records[app]?.volume ?? .unity
            guard AppListing.isListed(isPlaying: group.isPlaying, lastPlayedAt: lastPlayedAt[app], volume: volume, now: now) else {
                continue
            }
            visible.append(AudioApp(
                id: app,
                name: group.identity.name,
                bundleURL: group.identity.bundleURL,
                isPlaying: group.isPlaying,
                volume: volume,
                status: statuses[app] ?? .passthrough
            ))
        }
        visible.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if visible != apps {
            apps = visible
        }
    }

    private func scheduleDeadline(_ deadline: Date?, now: Date) {
        // 시간이 지나 목록에서 빠질 앱이 있으면 그때도 다시 계산한다.
        let expiries = lastPlayedAt.values
            .map { $0.addingTimeInterval(AppListing.recentlyPlayedDuration) }
            .filter { $0 > now }
        let next = (expiries + [deadline].compactMap { $0 }).min()
        deadlineTask?.cancel()
        guard let next else { return }
        deadlineTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(next.timeIntervalSinceNow, 0.01)))
            guard let self, !Task.isCancelled else { return }
            self.reconcile()
        }
    }
}
