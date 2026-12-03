import CoreAudio
import Foundation
import MixerControl
import Testing
@testable import VolumeMixerCore

/// 장치 흉내. 바꾼 기본 장치를 기록하고, 기본 장치가 늦게 바뀌는 상황도 흉내 낸다.
@MainActor
private final class FakeDevices: AudioDeviceControlling {
    var devices: [AudioDevice]
    var defaultOutputID: AudioObjectID
    var defaultInputID: AudioObjectID
    var systemOutput: AudioDevice.Controls?
    /// nil이면 기본 장치를 바꾸라는 요청을 받아도 바뀌지 않는다.
    var defaultChangeDelay: Duration? = .zero
    private(set) var defaultChanges: [(uid: String, scope: AudioScope)] = []
    private(set) var systemVolumeWrites: [Float] = []

    init(devices: [AudioDevice], defaultOutputID: AudioObjectID, defaultInputID: AudioObjectID, systemOutput: AudioDevice.Controls?) {
        self.devices = devices
        self.defaultOutputID = defaultOutputID
        self.defaultInputID = defaultInputID
        self.systemOutput = systemOutput
    }

    func setDefaultDevice(_ device: AudioDevice, scope: AudioScope) {
        defaultChanges.append((device.uid, scope))
        guard let defaultChangeDelay else { return }
        guard defaultChangeDelay != .zero else {
            applyDefault(device.id, scope: scope)
            return
        }
        let id = device.id
        Task {
            try? await Task.sleep(for: defaultChangeDelay)
            applyDefault(id, scope: scope)
        }
    }

    private func applyDefault(_ id: AudioObjectID, scope: AudioScope) {
        if scope == .output {
            defaultOutputID = id
        } else {
            defaultInputID = id
        }
    }

    func setVolume(_ volume: Float, device: AudioDevice, scope: AudioScope) {
        guard let index = devices.firstIndex(where: { $0.id == device.id }) else { return }
        if scope == .output {
            devices[index].output?.volume = volume
        } else {
            devices[index].input?.volume = volume
        }
    }

    func setMuted(_ muted: Bool, device: AudioDevice, scope: AudioScope) {
        guard let index = devices.firstIndex(where: { $0.id == device.id }) else { return }
        if scope == .output {
            devices[index].output?.isMuted = muted
        } else {
            devices[index].input?.isMuted = muted
        }
    }

    func setSystemVolume(_ volume: Float) {
        systemVolumeWrites.append(volume)
        systemOutput?.volume = volume
    }

    func setSystemMuted(_ muted: Bool) {
        systemOutput?.isMuted = muted
    }
}

/// 앱 음량 흉내. 패널에 보이지 않는 앱의 값도 기억한다.
@MainActor
private final class FakeMixer: AppVolumeControlling {
    var apps: [AudioApp]
    private(set) var volumes: [AppID: AppVolume] = [:]

    init(apps: [AudioApp]) {
        self.apps = apps
        for app in apps {
            volumes[app.id] = app.volume
        }
    }

    func volume(of app: AppID) -> AppVolume {
        volumes[app] ?? .unity
    }

    func status(of app: AppID) -> AppAudioStatus {
        apps.first { $0.id == app }?.status ?? .passthrough
    }

    func setVolume(_ level: Float, for app: AppID) {
        change(app) { $0.level = level }
    }

    func setMuted(_ muted: Bool, for app: AppID) {
        change(app) { $0.isMuted = muted }
    }

    func reset(_ app: AppID) {
        change(app) { $0 = .unity }
    }

    private func change(_ app: AppID, _ body: (inout AppVolume) -> Void) {
        var volume = volumes[app] ?? .unity
        body(&volume)
        volumes[app] = volume
        if let index = apps.firstIndex(where: { $0.id == app }) {
            apps[index].volume = volume
        }
    }
}

@MainActor
private final class FakeGlass: PanelGlassChoosing {
    var style = PanelGlassStyle.standard
}

private struct FakeDirectory: AppDirectory {
    var running: [InstalledApp] = []
    var installed: [InstalledApp] = []

    func runningApps() -> [InstalledApp] {
        running
    }

    func installedApp(bundleID: String) -> InstalledApp? {
        installed.first { $0.bundleID == bundleID }
    }
}

private let spotify = AppID(bundleID: "com.spotify.client")
private let chrome = AppID(bundleID: "com.google.Chrome")
private let music = AppID(bundleID: "com.apple.Music")
private let slack = AppID(bundleID: "com.tinyspeck.slackmacgap")

/// 볼륨이 있는 내장 스피커, 볼륨이 없는 HDMI, 입출력이 모두 있는 이어폰, 내장 마이크.
@MainActor
private struct Fixture {
    static let speakers = AudioDevice(id: 10, uid: "BuiltInSpeakerDevice", name: "MacBook Pro 스피커", transportType: 0,
                                      output: .init(volume: 0.5, canSetVolume: true, isMuted: false, canSetMute: true), input: nil)
    static let hdmi = AudioDevice(id: 12, uid: "hdmi-uid", name: "LG HDMI", transportType: 0,
                                  output: .init(volume: nil, canSetVolume: false, isMuted: nil, canSetMute: false), input: nil)
    static let earphones = AudioDevice(id: 11, uid: "earphones-uid", name: "AirPods Pro", transportType: 0,
                                       output: .init(volume: 0.25, canSetVolume: true, isMuted: false, canSetMute: true),
                                       input: .init(volume: 0.8, canSetVolume: true, isMuted: false, canSetMute: true))
    static let microphone = AudioDevice(id: 20, uid: "BuiltInMicrophoneDevice", name: "MacBook Pro 마이크", transportType: 0,
                                        output: nil, input: .init(volume: 0.6, canSetVolume: true, isMuted: false, canSetMute: true))

    let devices: FakeDevices
    let mixer: FakeMixer
    let glass = FakeGlass()
    let executor: MixerCommandExecutor

    init(
        defaultOutput: AudioObjectID = 10,
        hasSystemVolume: Bool = true,
        directory: FakeDirectory = FakeDirectory(),
        deviceChangeTimeout: Duration = .seconds(1)
    ) {
        devices = FakeDevices(
            devices: [Self.speakers, Self.hdmi, Self.earphones, Self.microphone],
            defaultOutputID: defaultOutput,
            defaultInputID: 20,
            systemOutput: hasSystemVolume ? .init(volume: 0.4, canSetVolume: true, isMuted: false, canSetMute: true) : nil
        )
        mixer = FakeMixer(apps: [
            AudioApp(id: spotify, name: "Spotify", bundleURL: nil, isPlaying: true, volume: AppVolume(level: 0.3), status: .active),
            AudioApp(id: chrome, name: "Google Chrome", bundleURL: nil, isPlaying: true, volume: .unity, status: .passthrough),
            AudioApp(id: AppID(bundleID: "com.google.Chrome.canary"), name: "Google Chrome Canary", bundleURL: nil,
                     isPlaying: false, volume: .unity, status: .passthrough),
        ])
        executor = MixerCommandExecutor(
            devices: devices,
            mixer: mixer,
            glass: glass,
            directory: directory,
            timing: ExecutorTiming(appStatusDelay: .zero, deviceChangeTimeout: deviceChangeTimeout, pollInterval: .milliseconds(10))
        )
    }

    func call(_ tool: MixerTool, _ arguments: [String: JSONValue] = [:]) async -> ControlResponse {
        await executor.execute(ControlRequest(tool: tool.rawValue, arguments: arguments))
    }

    func result(_ tool: MixerTool, _ arguments: [String: JSONValue] = [:]) async throws -> JSONValue {
        let response = await call(tool, arguments)
        #expect(!response.isError, "\(response.text)")
        return try JSONValue.decode(Data(response.text.utf8))
    }
}

@MainActor
@Suite("MCP 도구 실행")
struct MixerCommandExecutorTests {
    @Test("상태에는 패널과 같은 퍼센트 값과 선택된 장치, 앱 목록이 들어 있다")
    func reportsState() async throws {
        let state = try await Fixture().result(.getMixerState)
        #expect(state["systemVolume"] == ["volume": 40, "muted": false])
        #expect(state["output"] == ["name": "MacBook Pro 스피커", "uid": "BuiltInSpeakerDevice", "volume": 50, "muted": false])
        #expect(state["input"]?["name"] == "MacBook Pro 마이크")
        #expect(state["outputDevices"] == [
            ["name": "MacBook Pro 스피커", "uid": "BuiltInSpeakerDevice"],
            ["name": "LG HDMI", "uid": "hdmi-uid"],
            ["name": "AirPods Pro", "uid": "earphones-uid"],
        ])
        #expect(state["inputDevices"] == [
            ["name": "AirPods Pro", "uid": "earphones-uid"],
            ["name": "MacBook Pro 마이크", "uid": "BuiltInMicrophoneDevice"],
        ])
        #expect(state["apps"]?.items?.count == 3)
        #expect(state["apps"]?.items?.first == [
            "name": "Spotify", "bundleID": "com.spotify.client", "volume": 30, "muted": false, "playing": true, "status": "적용 중",
        ])
        #expect(state["panelGlass"] == "기본")
    }

    @Test("볼륨이 없는 출력 장치는 시스템 볼륨으로 조절한다고 알려 준다")
    func explainsMissingDeviceVolume() async throws {
        let state = try await Fixture(defaultOutput: 12).result(.getMixerState)
        #expect(state["output"]?["volume"] == .null)
        #expect(state["output"]?["note"]?.stringValue?.contains("set_system_volume") == true)

        let response = await Fixture(defaultOutput: 12).call(.setDeviceVolume, ["kind": "output", "volume": 50])
        #expect(response.isError)
        #expect(response.text.contains("시스템 볼륨"))
    }

    @Test("앱은 이름의 대소문자와 관계없이, 또는 번들 ID로 찾는다")
    func findsAppsByNameOrBundleID() async throws {
        let fixture = Fixture()
        let changed = try await fixture.result(.setAppVolume, ["app": "spotify", "volume": 55])
        #expect(fixture.mixer.volumes[spotify]?.level == 0.55)
        #expect(changed["volume"] == 55)

        _ = try await fixture.result(.setAppVolume, ["app": "com.spotify.client", "muted": true])
        #expect(fixture.mixer.volumes[spotify] == AppVolume(level: 0.55, isMuted: true))

        // 이름이 정확히 같은 앱은 이름이 비슷한 앱보다 먼저 고른다.
        _ = try await fixture.result(.setAppVolume, ["app": "google chrome", "volume": 10])
        #expect(fixture.mixer.volumes[chrome]?.level == 0.1)
    }

    @Test("이름 일부가 여러 앱에 맞으면 바꾸지 않고 후보를 알려 준다")
    func rejectsAmbiguousApps() async {
        let fixture = Fixture()
        let response = await fixture.call(.setAppVolume, ["app": "chrome", "volume": 10])
        #expect(response.isError)
        #expect(response.text.contains("Google Chrome(com.google.Chrome)"))
        #expect(response.text.contains("Google Chrome Canary"))
        #expect(fixture.mixer.volumes[chrome] == .unity)
    }

    @Test("패널에 없는 실행 중인 앱과, 설치된 앱의 번들 ID도 미리 정할 수 있다")
    func setsAppsOutsideThePanel() async throws {
        let fixture = Fixture(directory: FakeDirectory(
            running: [InstalledApp(bundleID: music.bundleID, name: "음악")],
            installed: [InstalledApp(bundleID: slack.bundleID, name: "Slack")]
        ))
        let changed = try await fixture.result(.setAppVolume, ["app": "음악", "volume": 20])
        #expect(fixture.mixer.volumes[music]?.level == 0.2)
        #expect(changed["name"] == "음악")
        #expect(changed["playing"] == false)

        let muted = try await fixture.result(.setAppVolume, ["app": .string(slack.bundleID), "muted": true])
        #expect(fixture.mixer.volumes[slack]?.isMuted == true)
        #expect(muted["name"] == "Slack")
    }

    @Test("찾지 못한 앱이나 잘못된 값은 바꾸지 않고 이유를 알려 준다")
    func rejectsInvalidAppRequests() async {
        let fixture = Fixture()
        let before = fixture.mixer.volumes
        let requests: [(arguments: [String: JSONValue], reason: String)] = [
            (["app": "없는 앱", "volume": 10], "찾지 못했습니다"),
            (["app": "Spotify", "volume": 150], "0에서 100"),
            (["app": "Spotify", "volume": -1], "0에서 100"),
            (["app": "Spotify", "volume": "30"], "0에서 100"),
            (["app": "Spotify", "muted": "yes"], "true나 false"),
            (["app": "Spotify"], "하나 이상"),
            (["volume": 10], "app"),
        ]
        for request in requests {
            let response = await fixture.call(.setAppVolume, request.arguments)
            #expect(response.isError)
            #expect(response.text.contains(request.reason), "\(response.text)")
        }
        #expect(fixture.mixer.volumes == before)
    }

    @Test("시스템 볼륨은 가상 드라이버가 있을 때만 바꾼다")
    func setsSystemVolume() async throws {
        let fixture = Fixture()
        let changed = try await fixture.result(.setSystemVolume, ["volume": 70, "muted": true])
        #expect(fixture.devices.systemVolumeWrites == [0.7])
        #expect(changed["systemVolume"] == ["volume": 70, "muted": true])

        let withoutDriver = await Fixture(hasSystemVolume: false).call(.setSystemVolume, ["volume": 70])
        #expect(withoutDriver.isError)
        #expect(withoutDriver.text.contains("set_device_volume"))
    }

    @Test("선택된 장치의 볼륨과 음소거를 바꾼다")
    func setsDeviceVolume() async throws {
        let fixture = Fixture()
        let output = try await fixture.result(.setDeviceVolume, ["kind": "output", "volume": 80])
        #expect(output["output"]?["volume"] == 80)
        #expect(fixture.devices.devices.first { $0.id == 10 }?.output?.volume == 0.8)

        let input = try await fixture.result(.setDeviceVolume, ["kind": "input", "muted": true])
        #expect(input["input"]?["muted"] == true)

        let badKind = await fixture.call(.setDeviceVolume, ["kind": "speaker", "volume": 10])
        #expect(badKind.isError)
        #expect(badKind.text.contains("output이나 input"))
    }

    @Test("장치를 이름 일부로 고르고, 이미 선택된 장치는 다시 고르지 않는다")
    func selectsDevices() async throws {
        let fixture = Fixture()
        let selected = try await fixture.result(.selectDevice, ["kind": "output", "device": "airpods"])
        #expect(selected["output"]?["name"] == "AirPods Pro")
        #expect(selected["note"] == nil)
        #expect(fixture.devices.defaultChanges.map(\.uid) == ["earphones-uid"])

        _ = try await fixture.result(.selectDevice, ["kind": "output", "device": "earphones-uid"])
        #expect(fixture.devices.defaultChanges.count == 1)

        let input = try await fixture.result(.selectDevice, ["kind": "input", "device": "AirPods Pro"])
        #expect(input["input"]?["name"] == "AirPods Pro")
        #expect(fixture.devices.defaultChanges.last?.scope == .input)

        let missing = await fixture.call(.selectDevice, ["kind": "output", "device": "없는 장치"])
        #expect(missing.isError)
        #expect(missing.text.contains("LG HDMI"))
        // 이름이 둘 다 'MacBook Pro'로 시작해도 출력 장치 중에서만 찾는다.
        _ = try await fixture.result(.selectDevice, ["kind": "output", "device": "MacBook"])
        #expect(fixture.devices.defaultOutputID == 10)
    }

    @Test("장치가 늦게 바뀌면 기다렸다가 바뀐 결과를 알려 준다")
    func waitsForDeviceChange() async throws {
        let fixture = Fixture()
        fixture.devices.defaultChangeDelay = .milliseconds(50)
        let selected = try await fixture.result(.selectDevice, ["kind": "output", "device": "LG HDMI"])
        #expect(selected["output"]?["name"] == "LG HDMI")
        #expect(selected["note"] == nil)
    }

    @Test("장치가 끝내 바뀌지 않으면 그렇다고 알려 준다")
    func reportsDeviceChangeTimeout() async throws {
        let fixture = Fixture(deviceChangeTimeout: .milliseconds(100))
        fixture.devices.defaultChangeDelay = nil
        let selected = try await fixture.result(.selectDevice, ["kind": "output", "device": "LG HDMI"])
        #expect(selected["output"]?["name"] == "MacBook Pro 스피커")
        #expect(selected["note"]?.stringValue?.contains("아직 반영되지 않았습니다") == true)
    }

    @Test("유리 종류는 메뉴 이름이나 저장 이름으로 바꾼다")
    func setsPanelGlass() async throws {
        let fixture = Fixture()
        let changed = try await fixture.result(.setPanelGlass, ["style": "흰색"])
        #expect(fixture.glass.style == .regularWhite)
        #expect(changed == ["panelGlass": "흰색"])

        _ = try await fixture.result(.setPanelGlass, ["style": "regular"])
        #expect(fixture.glass.style == .regular)

        let invalid = await fixture.call(.setPanelGlass, ["style": "보라"])
        #expect(invalid.isError)
        #expect(invalid.text.contains("기본, 자동, 틴트, 검정, 흰색"))
        #expect(fixture.glass.style == .regular)
    }

    @Test("소켓으로 받은 요청을 읽어 답하고, 읽을 수 없는 요청은 오류로 답한다")
    func handlesSocketMessages() async throws {
        let fixture = Fixture()
        let stateData = await fixture.executor.handle(ControlRequest(tool: "get_mixer_state").encoded())
        let reply = try ControlResponse(data: stateData)
        #expect(!reply.isError)
        #expect(try JSONValue.decode(Data(reply.text.utf8))["panelGlass"] == "기본")

        let garbageData = await fixture.executor.handle(Data("garbage".utf8))
        #expect(try ControlResponse(data: garbageData).isError)

        let unknownData = await fixture.executor.handle(ControlRequest(tool: "format_disk").encoded())
        let unknown = try ControlResponse(data: unknownData)
        #expect(unknown.isError)
        #expect(unknown.text.contains("알 수 없는 도구"))
    }
}

private extension JSONValue {
    var items: [JSONValue]? {
        if case .array(let items) = self {
            return items
        }
        return nil
    }
}
