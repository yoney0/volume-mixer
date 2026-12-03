import Foundation

/// AI가 쓰는 도구. 앱과 MCP 서버가 같은 이름과 정의를 쓴다.
public enum MixerTool: String, CaseIterable, Sendable {
    case getMixerState = "get_mixer_state"
    case setAppVolume = "set_app_volume"
    case setSystemVolume = "set_system_volume"
    case setDeviceVolume = "set_device_volume"
    case selectDevice = "select_device"
    case setPanelGlass = "set_panel_glass"

    /// 패널 메뉴의 유리 이름. VolumeMixerCore의 `PanelGlassStyle` 제목과 순서가 같아야 한다.
    public static let glassStyleTitles = ["기본", "자동", "틴트", "검정", "흰색"]

    /// MCP 클라이언트가 사람에게 보여 주는 이름.
    public var title: String {
        switch self {
        case .getMixerState: "볼륨 믹서 상태 보기"
        case .setAppVolume: "앱 음량 설정"
        case .setSystemVolume: "시스템 볼륨 설정"
        case .setDeviceVolume: "장치 볼륨 설정"
        case .selectDevice: "입출력 장치 선택"
        case .setPanelGlass: "패널 유리 종류 설정"
        }
    }

    /// AI가 읽는 설명.
    public var summary: String {
        switch self {
        case .getMixerState:
            "시스템 볼륨, 선택된 출력과 입력 장치, 고를 수 있는 장치 목록, 소리를 내는 앱과 앱별 음량, 패널 유리 종류를 알려 줍니다. "
                + "음량은 패널 슬라이더와 같은 0~100 값입니다. 앱이나 장치 이름을 정확히 모르면 먼저 호출하세요."
        case .setAppVolume:
            "앱 하나의 음량이나 음소거를 바꿉니다. 앱은 이름이나 번들 ID로 지정하고, volume과 muted 중 하나 이상을 줍니다. "
                + "실행 중이지 않은 앱도 번들 ID로 미리 정해 둘 수 있으며 다음에 소리를 낼 때 적용됩니다. "
                + "음량 100이고 음소거가 아니면 조절하지 않은 기본 상태입니다. 조절은 앱 단위라 브라우저의 탭 하나만 따로 바꿀 수는 없습니다."
        case .setSystemVolume:
            "패널 맨 위의 시스템 볼륨이나 음소거를 바꿉니다. macOS 볼륨 키와 같은 값입니다. volume과 muted 중 하나 이상을 줍니다."
        case .setDeviceVolume:
            "선택된 출력 장치나 입력 장치의 볼륨이나 음소거를 바꿉니다. volume과 muted 중 하나 이상을 줍니다. "
                + "하드웨어 볼륨이 없는 출력 장치는 set_system_volume으로 조절합니다."
        case .selectDevice:
            "기본 출력 장치나 입력 장치를 바꿉니다. 장치는 이름이나 UID로 지정하며, "
                + "고를 수 있는 장치는 get_mixer_state의 outputDevices와 inputDevices에 있습니다."
        case .setPanelGlass:
            "볼륨 믹서 패널 타일의 유리를 바꿉니다. 기본은 투명한 클리어 유리이고, 자동은 시스템 화면 모드를 따르며, "
                + "틴트는 뒤 배경이 비치는 어두운 유리이고, 검정과 흰색은 그 색의 유리입니다. 패널이 닫혀 있으면 다음에 열 때 보입니다."
        }
    }

    public var isReadOnly: Bool {
        self == .getMixerState
    }

    public var inputSchema: JSONValue {
        let volume: JSONValue = ["type": "number", "minimum": 0, "maximum": 100, "description": "패널 슬라이더와 같은 0~100 값"]
        let muted: JSONValue = ["type": "boolean", "description": "true면 음소거, false면 음소거 해제"]
        let kind: JSONValue = ["type": "string", "enum": ["output", "input"], "description": "output은 출력 장치, input은 입력 장치"]
        let properties: JSONValue
        let required: [JSONValue]
        switch self {
        case .getMixerState:
            properties = [:]
            required = []
        case .setAppVolume:
            properties = [
                "app": ["type": "string", "description": "앱 이름이나 번들 ID. 예: Spotify, com.spotify.client"],
                "volume": volume,
                "muted": muted,
            ]
            required = ["app"]
        case .setSystemVolume:
            properties = ["volume": volume, "muted": muted]
            required = []
        case .setDeviceVolume:
            properties = ["kind": kind, "volume": volume, "muted": muted]
            required = ["kind"]
        case .selectDevice:
            properties = ["kind": kind, "device": ["type": "string", "description": "장치 이름이나 UID"]]
            required = ["kind", "device"]
        case .setPanelGlass:
            properties = [
                "style": [
                    "type": "string",
                    "enum": .array(Self.glassStyleTitles.map(JSONValue.string)),
                    "description": "기본, 자동, 틴트, 검정, 흰색 중 하나",
                ],
            ]
            required = ["style"]
        }
        var schema: [String: JSONValue] = ["type": "object", "properties": properties, "additionalProperties": false]
        if !required.isEmpty {
            schema["required"] = .array(required)
        }
        return .object(schema)
    }

    /// MCP `tools/list`에 넣는 정의.
    public var definition: JSONValue {
        [
            "name": .string(rawValue),
            "title": .string(title),
            "description": .string(summary),
            "inputSchema": inputSchema,
            "annotations": [
                "readOnlyHint": .bool(isReadOnly),
                "destructiveHint": false,
                "idempotentHint": true,
                "openWorldHint": false,
            ],
        ]
    }
}
