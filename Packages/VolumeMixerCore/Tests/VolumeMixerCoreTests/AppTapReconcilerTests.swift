import CoreAudio
import Foundation
import Testing
@testable import VolumeMixerCore

private let spotify = AppID(bundleID: "com.spotify.client")
private let t0 = Date(timeIntervalSinceReferenceDate: 1_000)

private func route(_ uid: String = "speaker") -> OutputRoute {
    OutputRoute(deviceUID: uid, mainSubDeviceUID: uid, subDevices: [.init(uid: uid, usesDriftCompensation: false)], isStacked: false)
}

private func input(
    level: Float? = 0.5,
    muted: Bool = false,
    active: Bool = false,
    route routeValue: Result<OutputRoute, AppVolumeError> = .success(route()),
    bundles: Set<String> = ["com.spotify.client"],
    permission: AudioCapturePermission.State = .authorized
) -> AppTapReconciler.Input {
    var desired: [AppID: AppVolume] = [:]
    if let level {
        desired[spotify] = AppVolume(level: level, isMuted: muted)
    }
    return AppTapReconciler.Input(
        desired: desired,
        targets: [spotify: TapTarget(bundleIDs: bundles)],
        activeApps: active ? [spotify] : [],
        routes: [spotify: routeValue],
        permission: permission
    )
}

private func started(_ reconciler: inout AppTapReconciler, level: Float = 0.5, active: Bool = false) {
    _ = reconciler.reconcile(input(level: level, active: active), now: t0)
    reconciler.sessionDidStart(spotify)
}

@Suite("앱별 볼륨 재조정 규칙")
struct AppTapReconcilerTests {
    @Test("100%인 앱은 탭을 만들지 않는다")
    func unityHasNoSession() {
        var reconciler = AppTapReconciler()
        let output = reconciler.reconcile(input(level: 1), now: t0)
        #expect(output.actions.isEmpty)
        #expect(!reconciler.hasSession(for: spotify))
    }

    @Test("설정이 없는 앱은 아무 작업도 하지 않는다")
    func noRecord() {
        var reconciler = AppTapReconciler()
        let output = reconciler.reconcile(input(level: nil), now: t0)
        #expect(output.actions.isEmpty)
        #expect(output.statuses.isEmpty)
    }

    @Test("음량을 낮추면 앱이 소리를 내지 않아도 세션을 시작한다")
    func startsBeforeAppPlays() {
        var reconciler = AppTapReconciler()
        let output = reconciler.reconcile(input(level: 0.5, active: false), now: t0)
        #expect(output.actions == [.start(spotify, target: TapTarget(bundleIDs: ["com.spotify.client"]), route: route(), gain: 0.25)])
        #expect(output.statuses[spotify] == .starting)
    }

    @Test("음소거는 100%여도 세션을 만들고 배율은 0이다")
    func muteStartsSession() {
        var reconciler = AppTapReconciler()
        let output = reconciler.reconcile(input(level: 1, muted: true), now: t0)
        guard case .start(_, _, _, let gain) = output.actions.first else {
            Issue.record("세션이 시작되어야 한다")
            return
        }
        #expect(gain == 0)
    }

    @Test("세션이 시작되면 재생 여부에 따라 상태가 정해진다")
    func statusFollowsActivity() {
        var reconciler = AppTapReconciler()
        started(&reconciler)
        #expect(reconciler.reconcile(input(active: true), now: t0).statuses[spotify] == .active)
        #expect(reconciler.reconcile(input(active: false), now: t0).statuses[spotify] == .waitingForApp)
    }

    @Test("음량만 바꾸면 세션을 유지하고 배율만 변경한다")
    func gainChangeKeepsSession() {
        var reconciler = AppTapReconciler()
        started(&reconciler)
        let output = reconciler.reconcile(input(level: 0.1), now: t0)
        guard case .setGain(spotify, let gain) = output.actions.first, output.actions.count == 1 else {
            Issue.record("배율 변경만 있어야 한다: \(output.actions)")
            return
        }
        #expect(abs(gain - 0.01) < 0.0001)
    }

    @Test("같은 입력을 반복하면 작업이 없다")
    func idempotent() {
        var reconciler = AppTapReconciler()
        started(&reconciler)
        #expect(reconciler.reconcile(input(), now: t0).actions.isEmpty)
        #expect(reconciler.reconcile(input(), now: t0).actions.isEmpty)
    }

    @Test("출력 장치가 바뀌면 세션을 다시 만든다")
    func routeChangeRestarts() {
        var reconciler = AppTapReconciler()
        started(&reconciler)
        let output = reconciler.reconcile(input(route: .success(route("headphones"))), now: t0)
        #expect(output.actions == [.restart(spotify, target: TapTarget(bundleIDs: ["com.spotify.client"]), route: route("headphones"), gain: 0.25)])
        #expect(output.statuses[spotify] == .starting)
    }

    @Test("보조 프로세스가 늘면 세션을 유지하고 대상만 바꾼다")
    func targetChangeUpdatesInPlace() {
        var reconciler = AppTapReconciler()
        started(&reconciler)
        let bundles: Set<String> = ["com.spotify.client", "com.spotify.client.helper"]
        let output = reconciler.reconcile(input(bundles: bundles), now: t0)
        #expect(output.actions == [.updateTarget(spotify, TapTarget(bundleIDs: bundles))])
    }

    @Test("100%로 돌아오면 바로 없애지 않고 지연 후 제거한다")
    func unityRemovalIsDelayed() {
        var reconciler = AppTapReconciler()
        started(&reconciler)

        let first = reconciler.reconcile(input(level: 1), now: t0)
        #expect(first.actions == [.setGain(spotify, 1)])
        #expect(first.nextDeadline == t0.addingTimeInterval(1.5))

        let during = reconciler.reconcile(input(level: 1), now: t0.addingTimeInterval(1))
        #expect(during.actions.isEmpty)
        #expect(reconciler.hasSession(for: spotify))

        let after = reconciler.reconcile(input(level: 1), now: t0.addingTimeInterval(1.5))
        #expect(after.actions == [.stop(spotify)])
        #expect(after.statuses[spotify] == .passthrough)
        #expect(!reconciler.hasSession(for: spotify))
    }

    @Test("지연 시간 안에 다시 낮추면 세션을 재사용한다")
    func dragThroughUnityKeepsSession() {
        var reconciler = AppTapReconciler()
        started(&reconciler)
        _ = reconciler.reconcile(input(level: 1), now: t0)
        let output = reconciler.reconcile(input(level: 0.5), now: t0.addingTimeInterval(1))
        #expect(output.actions == [.setGain(spotify, 0.25)])
        let later = reconciler.reconcile(input(level: 0.5), now: t0.addingTimeInterval(5))
        #expect(later.actions.isEmpty)
        #expect(reconciler.hasSession(for: spotify))
    }

    @Test("앱이 오래 조용하면 출력 장치를 쉬게 하려고 세션을 다시 만든다")
    func idleRestart() {
        var reconciler = AppTapReconciler()
        started(&reconciler, active: true)

        let quiet = reconciler.reconcile(input(active: false), now: t0.addingTimeInterval(1))
        #expect(quiet.actions.isEmpty)
        #expect(quiet.nextDeadline == t0.addingTimeInterval(30))

        let idle = reconciler.reconcile(input(active: false), now: t0.addingTimeInterval(30))
        #expect(idle.actions == [.restart(spotify, target: TapTarget(bundleIDs: ["com.spotify.client"]), route: route(), gain: 0.25)])

        reconciler.sessionDidStart(spotify)
        let after = reconciler.reconcile(input(active: false), now: t0.addingTimeInterval(120))
        #expect(after.actions.isEmpty)
        #expect(after.nextDeadline == nil)
    }

    @Test("소리를 낸 적 없는 세션은 다시 만들지 않는다")
    func neverActiveNoRestart() {
        var reconciler = AppTapReconciler()
        started(&reconciler, active: false)
        let output = reconciler.reconcile(input(active: false), now: t0.addingTimeInterval(600))
        #expect(output.actions.isEmpty)
    }

    @Test("잠자기에서 깨어나면 세션을 다시 만든다")
    func wakeRestarts() {
        var reconciler = AppTapReconciler()
        started(&reconciler)
        reconciler.invalidateSessions()
        let output = reconciler.reconcile(input(), now: t0)
        #expect(output.actions == [.restart(spotify, target: TapTarget(bundleIDs: ["com.spotify.client"]), route: route(), gain: 0.25)])
        reconciler.sessionDidStart(spotify)
        #expect(reconciler.reconcile(input(), now: t0).actions.isEmpty)
    }

    @Test("권한이 거부되면 세션을 만들지 않고 실패로 표시한다")
    func permissionDenied() {
        var reconciler = AppTapReconciler()
        let output = reconciler.reconcile(input(permission: .denied), now: t0)
        #expect(output.actions.isEmpty)
        #expect(output.statuses[spotify] == .failed(.permissionDenied))
    }

    @Test("권한이 사라지면 세션을 제거한다")
    func permissionRevoked() {
        var reconciler = AppTapReconciler()
        started(&reconciler)
        let output = reconciler.reconcile(input(permission: .denied), now: t0)
        #expect(output.actions == [.stop(spotify)])
    }

    @Test("권한을 묻는 중에는 대기 상태다")
    func permissionPending() {
        var reconciler = AppTapReconciler()
        let output = reconciler.reconcile(input(permission: .notDetermined), now: t0)
        #expect(output.actions.isEmpty)
        #expect(output.statuses[spotify] == .starting)
    }

    @Test("안전한 출력 경로가 없으면 세션을 제거하고 실패로 표시한다")
    func unsupportedRoute() {
        var reconciler = AppTapReconciler()
        started(&reconciler)
        let output = reconciler.reconcile(input(route: .failure(.unsupportedOutput)), now: t0)
        #expect(output.actions == [.stop(spotify)])
        #expect(output.statuses[spotify] == .failed(.unsupportedOutput))
    }

    @Test("세션 실패 후 재시도 시간 전에는 다시 시도하지 않는다")
    func failureBackoff() {
        var reconciler = AppTapReconciler()
        _ = reconciler.reconcile(input(), now: t0)
        reconciler.sessionDidFail(spotify, error: .tapCreationFailed(-1), now: t0)

        let soon = reconciler.reconcile(input(), now: t0.addingTimeInterval(1))
        #expect(soon.actions.isEmpty)
        #expect(soon.statuses[spotify] == .failed(.tapCreationFailed(-1)))
        #expect(soon.nextDeadline == t0.addingTimeInterval(5))

        let later = reconciler.reconcile(input(), now: t0.addingTimeInterval(5))
        #expect(later.actions.count == 1)
        #expect(later.statuses[spotify] == .starting)
    }

    @Test("출력 경로가 바뀌면 재시도 시간을 기다리지 않는다")
    func failureRetriesOnRouteChange() {
        var reconciler = AppTapReconciler()
        _ = reconciler.reconcile(input(), now: t0)
        reconciler.sessionDidFail(spotify, error: .aggregateCreationFailed(-1), now: t0)
        let output = reconciler.reconcile(input(route: .success(route("headphones"))), now: t0.addingTimeInterval(1))
        #expect(output.actions.count == 1)
    }
}

@Suite("출력 경로 선택")
struct OutputRouteTests {
    @Test("아직 장치를 쓰지 않는 앱은 기본 출력으로 보낸다")
    func emptyUsesDefault() {
        #expect(OutputRouteDecision.decide(processDevices: [], defaultDevices: [1], publicOutputDevices: [1, 2]) == .defaultOutput)
    }

    @Test("다중 출력의 구성 장치를 쓰는 앱은 기본 출력으로 본다")
    func subDeviceIsDefault() {
        #expect(OutputRouteDecision.decide(processDevices: [109], defaultDevices: [53, 109], publicOutputDevices: [53, 109, 156]) == .defaultOutput)
    }

    @Test("기본 출력과 다른 장치 하나만 쓰는 앱은 그 장치로 보낸다. 가상 장치로 되돌아가는 것을 막는다")
    func otherDeviceIsKept() {
        #expect(OutputRouteDecision.decide(processDevices: [156], defaultDevices: [53, 109], publicOutputDevices: [53, 109, 156]) == .device(156))
    }

    @Test("숨겨진 장치를 쓰는 앱은 지원하지 않는다")
    func hiddenDeviceIsUnsupported() {
        #expect(OutputRouteDecision.decide(processDevices: [119], defaultDevices: [53], publicOutputDevices: [53, 156]) == .unsupported)
        #expect(OutputRouteDecision.decide(processDevices: [119, 156], defaultDevices: [53], publicOutputDevices: [53, 156]) == .unsupported)
    }

    @Test("기본 출력과 다른 장치로 함께 내보내는 앱은 지원하지 않는다. 일부 경로의 소리를 잃기 때문이다")
    func multipleDevicesAreUnsupported() {
        #expect(OutputRouteDecision.decide(processDevices: [109, 156], defaultDevices: [53, 109], publicOutputDevices: [53, 109, 156]) == .unsupported)
    }

    @Test("연결되지 않은 구성 장치는 빼고 다중 출력을 복제한다")
    func composition() throws {
        let composition: [String: Any] = [
            "master": "virtual",
            "stacked": 1,
            "subdevices": [
                ["uid": "airpods", "drift": 1],
                ["uid": "virtual", "drift": 0],
            ],
        ]
        let route = try #require(OutputRouteResolver.makeRoute(composition: composition, deviceUID: "stack", availableUIDs: ["virtual", "stack"], left: 0, right: 1))
        #expect(route.isStacked)
        #expect(route.mainSubDeviceUID == "virtual")
        #expect(route.subDevices == [.init(uid: "virtual", usesDriftCompensation: false)])
    }

    @Test("기준 장치가 없으면 남은 첫 장치를 기준으로 삼고 나머지는 드리프트를 보정한다")
    func compositionMainMissing() throws {
        let composition: [String: Any] = [
            "master": "missing",
            "stacked": 1,
            "subdevices": [
                ["uid": "missing", "drift": 0],
                ["uid": "a", "drift": 0],
                ["uid": "b", "drift": 0],
            ],
        ]
        let route = try #require(OutputRouteResolver.makeRoute(composition: composition, deviceUID: "stack", availableUIDs: ["a", "b"], left: 0, right: 1))
        #expect(route.mainSubDeviceUID == "a")
        #expect(route.subDevices == [.init(uid: "a", usesDriftCompensation: false), .init(uid: "b", usesDriftCompensation: true)])
    }

    @Test("구성 장치가 모두 없으면 경로가 없다")
    func compositionEmpty() {
        let composition: [String: Any] = ["subdevices": [["uid": "missing"]]]
        #expect(OutputRouteResolver.makeRoute(composition: composition, deviceUID: "stack", availableUIDs: [], left: 0, right: 1) == nil)
    }
}

@Suite("프로세스를 앱으로 묶기")
struct ProcessIdentityTests {
    @Test("가장 바깥쪽 앱 번들을 찾는다")
    func outermost() {
        let path = "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"
        #expect(ProcessIdentityResolver.outermostAppBundle(inPath: path) == "/Applications/Google Chrome.app")
        #expect(ProcessIdentityResolver.outermostAppBundle(inPath: "/usr/libexec/coreaudiod") == nil)
    }

    @Test("WebKit처럼 공유되는 번들 ID는 프로세스 단위로 다룬다")
    func sharedBundle() {
        let safari = AppID(bundleID: "com.apple.Safari")
        #expect(ProcessIdentityResolver.isSharedBundleID("com.apple.WebKit.GPU", for: safari))
        #expect(!ProcessIdentityResolver.isSharedBundleID("com.apple.Safari", for: safari))
        #expect(ProcessIdentityResolver.isSharedBundleID("", for: safari))
        let chrome = AppID(bundleID: "com.google.Chrome")
        #expect(!ProcessIdentityResolver.isSharedBundleID("com.google.Chrome.helper", for: chrome))
    }
}

@Suite("앱 음량 값")
struct AppVolumeTests {
    @Test("범위를 벗어난 값을 제한한다")
    func clamps() {
        #expect(AppVolume(level: 2).level == 1)
        #expect(AppVolume(level: -1).level == 0)
        #expect(AppVolume(level: .nan).level == 1)
    }

    @Test("곡선은 양 끝이 고정되고 중간은 낮다")
    func curve() {
        #expect(VolumeCurve.gain(forLevel: 0) == 0)
        #expect(VolumeCurve.gain(forLevel: 1) == 1)
        #expect(VolumeCurve.gain(forLevel: 0.5) == 0.25)
    }

    @Test("음소거하면 배율이 0이다")
    func mutedGain() {
        #expect(AppVolume(level: 0.8, isMuted: true).gain == 0)
        #expect(!AppVolume(level: 1, isMuted: true).isUnity)
        #expect(AppVolume.unity.isUnity)
    }
}

@Suite("앱 목록")
struct AppListingTests {
    @Test("소리를 내거나, 방금 냈거나, 음량을 조절한 앱만 목록에 넣는다")
    func listing() {
        let unity = AppVolume.unity
        let adjusted = AppVolume(level: 0.5)
        #expect(AppListing.isListed(isPlaying: true, lastPlayedAt: nil, volume: unity, now: t0))
        #expect(AppListing.isListed(isPlaying: false, lastPlayedAt: nil, volume: adjusted, now: t0))
        #expect(AppListing.isListed(isPlaying: false, lastPlayedAt: nil, volume: AppVolume(level: 1, isMuted: true), now: t0))
        #expect(AppListing.isListed(isPlaying: false, lastPlayedAt: t0.addingTimeInterval(-59), volume: unity, now: t0))
        #expect(!AppListing.isListed(isPlaying: false, lastPlayedAt: t0.addingTimeInterval(-60), volume: unity, now: t0))
        #expect(!AppListing.isListed(isPlaying: false, lastPlayedAt: nil, volume: unity, now: t0))
    }

    @Test("이름이 저장돼 있던 이전 설정도 읽을 수 있다")
    func oldRecordDecodes() throws {
        let data = Data(#"{"volume":{"level":0.5,"isMuted":false},"helperBundleIDs":[],"name":"Chrome"}"#.utf8)
        let record = try JSONDecoder().decode(AppVolumeRecord.self, from: data)
        #expect(record.volume.level == 0.5)
    }
}
