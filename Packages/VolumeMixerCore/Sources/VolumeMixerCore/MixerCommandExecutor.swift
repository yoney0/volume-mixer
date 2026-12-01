import AppKit
import CoreAudio
import Foundation
import MixerControl

/// 장치 목록과 기본 입출력, 장치 볼륨. `AudioDeviceController`가 구현한다.
@MainActor
protocol AudioDeviceControlling: AnyObject {
    var devices: [AudioDevice] { get }
    var defaultOutputID: AudioObjectID { get }
    var defaultInputID: AudioObjectID { get }
    var systemOutput: AudioDevice.Controls? { get }
    func setDefaultDevice(_ device: AudioDevice, scope: AudioScope)
    func setVolume(_ volume: Float, device: AudioDevice, scope: AudioScope)
    func setMuted(_ muted: Bool, device: AudioDevice, scope: AudioScope)
    func setSystemVolume(_ volume: Float)
    func setSystemMuted(_ muted: Bool)
}

extension AudioDeviceController: AudioDeviceControlling {}

/// 패널 유리 종류. `PanelGlassSettings`가 구현한다.
@MainActor
protocol PanelGlassChoosing: AnyObject {
    var style: PanelGlassStyle { get set }
}

extension PanelGlassSettings: PanelGlassChoosing {}

/// 실행 중이거나 설치된 앱.
struct InstalledApp: Equatable, Sendable {
    var bundleID: String
    var name: String
}

/// 소리를 내기 전인 앱의 음량을 미리 정할 수 있도록 이름이나 번들 ID로 앱을 찾는다.
@MainActor
protocol AppDirectory {
    func runningApps() -> [InstalledApp]
    func installedApp(bundleID: String) -> InstalledApp?
}

struct WorkspaceAppDirectory: AppDirectory {
    func runningApps() -> [InstalledApp] {
        NSWorkspace.shared.runningApplications.compactMap { app in
            guard app.activationPolicy != .prohibited, let bundleID = app.bundleIdentifier else { return nil }
            return InstalledApp(bundleID: bundleID, name: app.localizedName ?? bundleID)
        }
    }

    func installedApp(bundleID: String) -> InstalledApp? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        let bundle = Bundle(url: url)
        let name = bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? url.deletingPathExtension().lastPathComponent
        return InstalledApp(bundleID: bundleID, name: name)
    }
}

/// 결과를 기다리는 시간. 테스트에서는 줄인다.
struct ExecutorTiming: Sendable {
    /// 앱 음량을 바꾼 뒤 적용 상태가 정해질 때까지 기다린다.
    var appStatusDelay: Duration
    /// 장치를 바꾼 뒤 기본 장치가 바뀐 것이 보일 때까지 기다리는 최대 시간.
    var deviceChangeTimeout: Duration
    var pollInterval: Duration

    static let standard = ExecutorTiming(appStatusDelay: .milliseconds(300), deviceChangeTimeout: .seconds(2), pollInterval: .milliseconds(50))
}

/// MCP 도구 호출을 처리한다. 패널과 같은 함수를 불러, 결과와 저장되는 설정이 패널에서 바꿨을 때와 같다.
@MainActor
final class MixerCommandExecutor {
    private let devices: any AudioDeviceControlling
    private let mixer: any AppVolumeControlling
    private let glass: any PanelGlassChoosing
    private let directory: any AppDirectory
    private let timing: ExecutorTiming

    init(
        devices: any AudioDeviceControlling,
        mixer: any AppVolumeControlling,
        glass: any PanelGlassChoosing,
        directory: any AppDirectory = WorkspaceAppDirectory(),
        timing: ExecutorTiming = .standard
    ) {
        self.devices = devices
        self.mixer = mixer
        self.glass = glass
        self.directory = directory
        self.timing = timing
    }

    /// 소켓으로 받은 요청을 처리해 응답을 만든다.
    func handle(_ data: Data) async -> Data {
        let response: ControlResponse
        if let request = try? ControlRequest(data: data) {
            response = await execute(request)
        } else {
            response = .failure("요청을 읽지 못했습니다.")
        }
        return response.encoded()
    }

    func execute(_ request: ControlRequest) async -> ControlResponse {
        guard let tool = MixerTool(rawValue: request.tool) else {
            return .failure("알 수 없는 도구입니다: \(request.tool)")
        }
        let arguments = ToolArguments(values: request.arguments)
        do {
            let result: JSONValue
            switch tool {
            case .getMixerState: result = state()
            case .setAppVolume: result = try await setAppVolume(arguments)
            case .setSystemVolume: result = try setSystemVolume(arguments)
            case .setDeviceVolume: result = try setDeviceVolume(arguments)
            case .selectDevice: result = try await selectDevice(arguments)
            case .setPanelGlass: result = try setPanelGlass(arguments)
            }
            return ControlResponse(text: result.jsonText)
        } catch let error as CommandError {
            return .failure(error.message)
        } catch {
            return .failure("\(error)")
        }
    }

    // MARK: - 상태

    private func state() -> JSONValue {
        [
            "systemVolume": Self.controlsState(devices.systemOutput),
            "output": deviceState(.output),
            "input": deviceState(.input),
            "outputDevices": .array(choices(.output).map(Self.deviceSummary)),
            "inputDevices": .array(choices(.input).map(Self.deviceSummary)),
            "apps": .array(mixer.apps.map { appState(id: $0.id, name: $0.name) }),
            "panelGlass": .string(glass.style.title),
        ]
    }

    private func appState(id: AppID, name: String) -> JSONValue {
        let listed = mixer.apps.first { $0.id == id }
        let volume = listed?.volume ?? mixer.volume(of: id)
        return [
            "name": .string(listed?.name ?? name),
            "bundleID": .string(id.bundleID),
            "volume": .int(Self.percent(volume.level)),
            "muted": .bool(volume.isMuted),
            "playing": .bool(listed?.isPlaying ?? false),
            "status": .string(Self.describe(listed?.status ?? mixer.status(of: id))),
        ]
    }

    /// 패널과 같이 선택된 장치의 이름과, 조절할 수 있으면 볼륨과 음소거를 알려 준다.
    private func deviceState(_ scope: AudioScope) -> JSONValue {
        guard let device = selectedDevice(scope) else { return .null }
        var state: [String: JSONValue] = ["name": .string(device.name), "uid": .string(device.uid)]
        if let controls = adjustableControls(device, scope: scope) {
            state["volume"] = controls.volume.map { .int(Self.percent($0)) } ?? .null
            state["muted"] = controls.isMuted.map(JSONValue.bool) ?? .null
        } else {
            state["volume"] = .null
            state["note"] = .string(noVolumeMessage(device, scope: scope))
        }
        return .object(state)
    }

    private static func controlsState(_ controls: AudioDevice.Controls?) -> JSONValue {
        guard let controls else { return .null }
        return [
            "volume": controls.volume.map { .int(percent($0)) } ?? .null,
            "muted": controls.isMuted.map(JSONValue.bool) ?? .null,
        ]
    }

    private static func deviceSummary(_ device: AudioDevice) -> JSONValue {
        ["name": .string(device.name), "uid": .string(device.uid)]
    }

    /// 패널의 퍼센트 표시와 같이 반올림한다.
    static func percent(_ level: Float) -> Int {
        Int((min(max(level, 0), 1) * 100).rounded())
    }

    static func describe(_ status: AppAudioStatus) -> String {
        switch status {
        case .passthrough: "원음 그대로 출력"
        case .starting: "준비 중"
        case .active: "적용 중"
        case .waitingForApp: "앱이 소리를 내면 적용"
        case .failed(.permissionDenied): "시스템 오디오 녹음 권한이 없어 적용하지 못함"
        case .failed(.noOutputDevice): "출력 장치가 없어 적용하지 못함"
        case .failed(.unsupportedOutput): "가상 장치를 거치지 않고 다른 장치로 직접 출력하는 앱이라 조절할 수 없음"
        case .failed: "적용하지 못함"
        }
    }

    // MARK: - 앱

    private struct AppTarget {
        var id: AppID
        var name: String
    }

    private func setAppVolume(_ arguments: ToolArguments) async throws -> JSONValue {
        let query = try arguments.requiredString("app")
        let (level, muted) = try arguments.volumeChange()
        let target = try resolveApp(query)
        if let level {
            mixer.setVolume(level, for: target.id)
        }
        if let muted {
            mixer.setMuted(muted, for: target.id)
        }
        // 적용 상태는 잠시 뒤 재조정에서 정해진다.
        try? await Task.sleep(for: timing.appStatusDelay)
        return appState(id: target.id, name: target.name)
    }

    /// 패널에 보이는 앱, 실행 중인 앱, 설치된 앱의 번들 ID 순서로 찾는다.
    private func resolveApp(_ query: String) throws -> AppTarget {
        let groups = [
            mixer.apps.map { AppTarget(id: $0.id, name: $0.name) },
            directory.runningApps().map { AppTarget(id: AppID(bundleID: $0.bundleID), name: $0.name) },
        ]
        for group in groups {
            switch NameMatch.find(query, in: group, id: { $0.id.bundleID }, name: { $0.name }) {
            case .found(let app):
                return app
            case .ambiguous(let matches):
                throw CommandError.ambiguous(query, matches.map { "\($0.name)(\($0.id.bundleID))" })
            case .notFound:
                continue
            }
        }
        if let installed = directory.installedApp(bundleID: query) {
            return AppTarget(id: AppID(bundleID: installed.bundleID), name: installed.name)
        }
        let listed = mixer.apps.map(\.name)
        let hint = listed.isEmpty ? "지금 패널에 보이는 앱이 없습니다." : "지금 패널에 보이는 앱: \(listed.joined(separator: ", "))."
        throw CommandError("'\(query)' 앱을 찾지 못했습니다. \(hint) 실행 중이지 않은 앱은 번들 ID로 지정하세요.")
    }

    // MARK: - 시스템 볼륨

    private func setSystemVolume(_ arguments: ToolArguments) throws -> JSONValue {
        let (level, muted) = try arguments.volumeChange()
        guard let controls = devices.systemOutput else {
            throw CommandError("시스템 볼륨이 없는 상태입니다. 가상 오디오 드라이버가 없으면 set_device_volume으로 출력 장치의 볼륨을 조절하세요.")
        }
        if level != nil, !controls.canSetVolume {
            throw CommandError("시스템 볼륨을 바꿀 수 없습니다.")
        }
        if muted != nil, !controls.canSetMute {
            throw CommandError("시스템 볼륨은 음소거할 수 없습니다.")
        }
        if let level {
            devices.setSystemVolume(level)
        }
        if let muted {
            devices.setSystemMuted(muted)
        }
        return ["systemVolume": Self.controlsState(devices.systemOutput)]
    }

    // MARK: - 장치

    private func choices(_ scope: AudioScope) -> [AudioDevice] {
        devices.devices.filter { $0.controls(for: scope) != nil }
    }

    private func selectedDevice(_ scope: AudioScope) -> AudioDevice? {
        let id = scope == .output ? devices.defaultOutputID : devices.defaultInputID
        return choices(scope).first { $0.id == id }
    }

    /// 패널처럼 바꿀 수 있는 볼륨이 있을 때만 장치 볼륨과 음소거를 다룬다.
    private func adjustableControls(_ device: AudioDevice, scope: AudioScope) -> AudioDevice.Controls? {
        guard let controls = device.controls(for: scope), controls.canSetVolume, controls.volume != nil else { return nil }
        return controls
    }

    private func noVolumeMessage(_ device: AudioDevice, scope: AudioScope) -> String {
        if scope == .output, devices.systemOutput != nil {
            return "이 장치의 볼륨은 시스템 볼륨으로 조절합니다. set_system_volume을 쓰세요."
        }
        return device.isAggregate ? "이 장치는 볼륨을 직접 조절할 수 없습니다." : "이 장치는 하드웨어 볼륨을 지원하지 않습니다."
    }

    private func setDeviceVolume(_ arguments: ToolArguments) throws -> JSONValue {
        let scope = try arguments.scope()
        let (level, muted) = try arguments.volumeChange()
        guard let device = selectedDevice(scope) else {
            throw CommandError("선택된 \(scope.title) 장치가 없습니다.")
        }
        guard let controls = adjustableControls(device, scope: scope) else {
            throw CommandError(noVolumeMessage(device, scope: scope))
        }
        if muted != nil, !controls.canSetMute {
            throw CommandError("이 장치는 음소거를 지원하지 않습니다.")
        }
        if let level {
            devices.setVolume(level, device: device, scope: scope)
        }
        if let muted {
            devices.setMuted(muted, device: device, scope: scope)
        }
        return [scope.rawValue: deviceState(scope)]
    }

    private func selectDevice(_ arguments: ToolArguments) async throws -> JSONValue {
        let scope = try arguments.scope()
        let query = try arguments.requiredString("device")
        let list = choices(scope)
        guard !list.isEmpty else {
            throw CommandError("\(scope.title) 장치가 없습니다.")
        }
        let device: AudioDevice
        switch NameMatch.find(query, in: list, id: { $0.uid }, name: { $0.name }) {
        case .found(let match):
            device = match
        case .ambiguous(let matches):
            throw CommandError.ambiguous(query, matches.map { "\($0.name)(UID: \($0.uid))" })
        case .notFound:
            throw CommandError("'\(query)' \(scope.title) 장치를 찾지 못했습니다. 고를 수 있는 장치: \(list.map(\.name).joined(separator: ", ")).")
        }
        // 같은 장치를 다시 고르면 기본 출력이 실제 장치로 갔다가 되돌아오며 소리가 끊길 수 있다.
        if selectedDevice(scope)?.id != device.id {
            devices.setDefaultDevice(device, scope: scope)
            let deadline = ContinuousClock.now + timing.deviceChangeTimeout
            while selectedDevice(scope)?.id != device.id, ContinuousClock.now < deadline {
                try? await Task.sleep(for: timing.pollInterval)
            }
        }
        var result: [String: JSONValue] = [scope.rawValue: deviceState(scope)]
        if selectedDevice(scope)?.id != device.id {
            result["note"] = "장치 변경을 요청했지만 아직 반영되지 않았습니다. 잠시 뒤 get_mixer_state로 확인하세요."
        }
        return .object(result)
    }

    // MARK: - 유리

    private func setPanelGlass(_ arguments: ToolArguments) throws -> JSONValue {
        let value = try arguments.requiredString("style")
        guard let style = PanelGlassStyle.allCases.first(where: { $0.title == value || $0.rawValue == value }) else {
            let names = PanelGlassStyle.allCases.map(\.title).joined(separator: ", ")
            throw CommandError("style 값은 \(names) 중 하나여야 합니다.")
        }
        glass.style = style
        return ["panelGlass": .string(style.title)]
    }
}

/// AI에게 그대로 보여 줄 실패 이유.
struct CommandError: Error {
    var message: String

    init(_ message: String) {
        self.message = message
    }

    static func ambiguous(_ query: String, _ candidates: [String]) -> CommandError {
        CommandError("'\(query)'에 맞는 후보가 여러 개입니다: \(candidates.joined(separator: ", ")). 더 정확한 이름이나 식별자를 주세요.")
    }
}

/// 도구 인자 읽기. 형식이 틀리면 AI가 고칠 수 있게 이유를 알려 준다.
struct ToolArguments {
    var values: [String: JSONValue]

    func requiredString(_ key: String) throws -> String {
        guard let value = values[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            throw CommandError("\(key) 값에 문자열을 주세요.")
        }
        return value
    }

    /// 0~100 값을 0~1 슬라이더 위치로 바꾼다.
    func level(_ key: String) throws -> Float? {
        guard let value = values[key], value != .null else { return nil }
        guard let number = value.numberValue, number.isFinite, (0...100).contains(number) else {
            throw CommandError("\(key) 값은 0에서 100 사이의 숫자여야 합니다.")
        }
        return Float(number / 100)
    }

    func bool(_ key: String) throws -> Bool? {
        guard let value = values[key], value != .null else { return nil }
        guard let flag = value.boolValue else {
            throw CommandError("\(key) 값은 true나 false여야 합니다.")
        }
        return flag
    }

    /// 음량과 음소거 중 하나 이상이 있어야 한다.
    func volumeChange() throws -> (level: Float?, muted: Bool?) {
        let level = try level("volume")
        let muted = try bool("muted")
        guard level != nil || muted != nil else {
            throw CommandError("volume과 muted 중 하나 이상을 주세요.")
        }
        return (level, muted)
    }

    func scope() throws -> AudioScope {
        switch values["kind"]?.stringValue {
        case "output": .output
        case "input": .input
        default: throw CommandError("kind 값은 output이나 input이어야 합니다.")
        }
    }
}

/// 이름이나 식별자로 하나를 고른다.
enum NameMatch<Item> {
    case found(Item)
    case ambiguous([Item])
    case notFound

    /// 식별자나 이름이 같은 것을 먼저 찾고, 없으면 이름이나 식별자에 검색어가 들어 있는 것을 찾는다.
    /// 대소문자와 전각, 반각은 구분하지 않는다.
    static func find(_ query: String, in items: [Item], id: (Item) -> String, name: (Item) -> String) -> NameMatch {
        let options: String.CompareOptions = [.caseInsensitive, .widthInsensitive]
        if let exact = items.first(where: { id($0) == query }) {
            return .found(exact)
        }
        let equal = items.filter {
            id($0).compare(query, options: options) == .orderedSame || name($0).compare(query, options: options) == .orderedSame
        }
        let matches = equal.isEmpty
            ? items.filter { name($0).range(of: query, options: options) != nil || id($0).range(of: query, options: options) != nil }
            : equal
        switch matches.count {
        case 0: return .notFound
        case 1: return .found(matches[0])
        default: return .ambiguous(matches)
        }
    }
}

private extension AudioScope {
    var title: String {
        self == .output ? "출력" : "입력"
    }
}
