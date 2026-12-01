import CoreAudio
import Foundation

/// 탭이 잡을 대상.
public struct TapTarget: Hashable, Sendable {
    /// 앱 전용 번들 ID. 앱이 실행되기 전에도 탭을 걸 수 있다.
    public var bundleIDs: Set<String>
    /// 여러 앱이 같은 번들 ID를 쓰는 프로세스(WebKit 등)는 프로세스 단위로 지정한다.
    public var processObjects: Set<AudioObjectID>

    public init(bundleIDs: Set<String> = [], processObjects: Set<AudioObjectID> = []) {
        self.bundleIDs = bundleIDs
        self.processObjects = processObjects
    }
}

/// 엔진이 수행할 작업.
public enum TapAction: Equatable, Sendable {
    case start(AppID, target: TapTarget, route: OutputRoute, gain: Float)
    case stop(AppID)
    case restart(AppID, target: TapTarget, route: OutputRoute, gain: Float)
    case setGain(AppID, Float)
    case updateTarget(AppID, TapTarget)
}

/// 원하는 상태와 실제 상태를 비교해 해야 할 작업을 정한다. 오디오에 접근하지 않는 순수 로직이다.
public struct AppTapReconciler: Sendable {
    public struct Timing: Sendable {
        /// 100%로 돌아온 뒤 탭을 없앨 때까지의 시간. 드래그 중 탭이 반복 생성되는 것을 막는다.
        public var removalDelay: TimeInterval = 1.5
        /// 앱이 조용해진 뒤 출력 장치를 쉬게 하려고 세션을 다시 만들 때까지의 시간.
        public var idleRestartDelay: TimeInterval = 30
        /// 실패한 세션을 다시 시도할 때까지의 시간.
        public var retryDelay: TimeInterval = 5

        public init() {}
    }

    public struct Input: Sendable {
        public var desired: [AppID: AppVolume]
        public var targets: [AppID: TapTarget]
        public var activeApps: Set<AppID>
        public var routes: [AppID: Result<OutputRoute, AppVolumeError>]
        public var permission: AudioCapturePermission.State

        public init(
            desired: [AppID: AppVolume] = [:],
            targets: [AppID: TapTarget] = [:],
            activeApps: Set<AppID> = [],
            routes: [AppID: Result<OutputRoute, AppVolumeError>] = [:],
            permission: AudioCapturePermission.State = .authorized
        ) {
            self.desired = desired
            self.targets = targets
            self.activeApps = activeApps
            self.routes = routes
            self.permission = permission
        }
    }

    public struct Output: Equatable, Sendable {
        public var actions: [TapAction] = []
        public var statuses: [AppID: AppAudioStatus] = [:]
        /// 이 시각에 다시 호출해야 시간 규칙이 적용된다.
        public var nextDeadline: Date?
    }

    private struct Session: Sendable {
        var target: TapTarget
        var route: OutputRoute
        var gain: Float
        var isStarting: Bool
        /// 이 세션이 시작된 뒤 앱이 소리를 낸 적이 있으면 오디오 처리가 돌고 있다.
        var lastActiveAt: Date?
        var needsRestart = false
    }

    private struct Failure: Sendable {
        var error: AppVolumeError
        var target: TapTarget
        var route: OutputRoute
        var retryAt: Date
    }

    public var timing: Timing
    private var sessions: [AppID: Session] = [:]
    private var unitySince: [AppID: Date] = [:]
    private var failures: [AppID: Failure] = [:]

    public init(timing: Timing = Timing()) {
        self.timing = timing
    }

    public func hasSession(for app: AppID) -> Bool {
        sessions[app] != nil
    }

    public mutating func sessionDidStart(_ app: AppID) {
        sessions[app]?.isStarting = false
    }

    /// 잠자기에서 깨어나면 오디오 장치가 다시 초기화되므로 세션을 새로 만든다.
    public mutating func invalidateSessions() {
        for app in sessions.keys {
            sessions[app]?.needsRestart = true
        }
    }

    public mutating func sessionDidFail(_ app: AppID, error: AppVolumeError, now: Date) {
        guard let session = sessions.removeValue(forKey: app) else { return }
        failures[app] = Failure(error: error, target: session.target, route: session.route, retryAt: now.addingTimeInterval(timing.retryDelay))
    }

    public mutating func reconcile(_ input: Input, now: Date) -> Output {
        var output = Output()
        var apps = Set(sessions.keys)
        apps.formUnion(input.desired.filter { !$0.value.isUnity }.keys)

        for app in apps.sorted(by: { $0.bundleID < $1.bundleID }) {
            let desired = input.desired[app] ?? .unity
            if desired.isUnity {
                reconcileUnity(app, input: input, now: now, output: &output)
            } else {
                reconcileAdjusted(app, volume: desired, input: input, now: now, output: &output)
            }
        }

        // 더 이상 조절하지 않는 앱의 기록을 정리한다.
        for app in Array(failures.keys) where !(input.desired[app].map { !$0.isUnity } ?? false) {
            failures.removeValue(forKey: app)
        }
        return output
    }

    private mutating func reconcileUnity(_ app: AppID, input: Input, now: Date, output: inout Output) {
        guard var session = sessions[app] else {
            unitySince.removeValue(forKey: app)
            output.statuses[app] = .passthrough
            return
        }
        if session.gain != 1 {
            session.gain = 1
            sessions[app] = session
            output.actions.append(.setGain(app, 1))
        }
        let since = unitySince[app] ?? now
        unitySince[app] = since
        let removeAt = since.addingTimeInterval(timing.removalDelay)
        if now >= removeAt {
            sessions.removeValue(forKey: app)
            unitySince.removeValue(forKey: app)
            output.actions.append(.stop(app))
            output.statuses[app] = .passthrough
        } else {
            addDeadline(removeAt, to: &output)
            output.statuses[app] = status(of: session, isActive: input.activeApps.contains(app))
        }
    }

    private mutating func reconcileAdjusted(_ app: AppID, volume: AppVolume, input: Input, now: Date, output: inout Output) {
        unitySince.removeValue(forKey: app)

        guard input.permission == .authorized else {
            stopSession(app, output: &output)
            output.statuses[app] = input.permission == .denied ? .failed(.permissionDenied) : .starting
            return
        }

        let routeResult = input.routes[app] ?? .failure(.noOutputDevice)
        let route: OutputRoute
        switch routeResult {
        case .failure(let error):
            stopSession(app, output: &output)
            output.statuses[app] = .failed(error)
            return
        case .success(let value):
            route = value
        }

        let target = input.targets[app] ?? TapTarget(bundleIDs: [app.bundleID])
        let gain = volume.gain
        let isActive = input.activeApps.contains(app)

        guard var session = sessions[app] else {
            if let failure = failures[app], failure.target == target, failure.route == route, now < failure.retryAt {
                addDeadline(failure.retryAt, to: &output)
                output.statuses[app] = .failed(failure.error)
                return
            }
            failures.removeValue(forKey: app)
            sessions[app] = Session(target: target, route: route, gain: gain, isStarting: true, lastActiveAt: isActive ? now : nil)
            output.actions.append(.start(app, target: target, route: route, gain: gain))
            output.statuses[app] = .starting
            return
        }

        if session.route != route || session.needsRestart {
            session = Session(target: target, route: route, gain: gain, isStarting: true, lastActiveAt: isActive ? now : nil)
            sessions[app] = session
            output.actions.append(.restart(app, target: target, route: route, gain: gain))
            output.statuses[app] = .starting
            return
        }

        if session.target != target {
            session.target = target
            output.actions.append(.updateTarget(app, target))
        }
        if session.gain != gain {
            session.gain = gain
            output.actions.append(.setGain(app, gain))
        }

        if isActive {
            session.lastActiveAt = now
        } else if let lastActive = session.lastActiveAt {
            let restartAt = lastActive.addingTimeInterval(timing.idleRestartDelay)
            if now >= restartAt {
                // 조용한 동안 출력 장치가 깨어 있지 않게 한다. 다음 소리가 날 때 다시 처리가 시작된다.
                session.lastActiveAt = nil
                session.isStarting = true
                output.actions.append(.restart(app, target: session.target, route: session.route, gain: session.gain))
            } else {
                addDeadline(restartAt, to: &output)
            }
        }
        sessions[app] = session
        output.statuses[app] = status(of: session, isActive: isActive)
    }

    private mutating func stopSession(_ app: AppID, output: inout Output) {
        if sessions.removeValue(forKey: app) != nil {
            output.actions.append(.stop(app))
        }
    }

    private func status(of session: Session, isActive: Bool) -> AppAudioStatus {
        if session.isStarting {
            return .starting
        }
        return isActive ? .active : .waitingForApp
    }

    private func addDeadline(_ date: Date, to output: inout Output) {
        if let current = output.nextDeadline, current <= date {
            return
        }
        output.nextDeadline = date
    }
}
