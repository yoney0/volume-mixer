import Foundation

/// MCP 메시지 처리. 초기화와 도구 목록은 직접 답하고, 도구 호출은 넘겨받은 함수로 처리한다.
///
/// 메시지는 한 줄에 하나씩 오는 JSON-RPC 2.0이다. 이 서버는 도구만 제공하고 클라이언트에 요청을 보내지 않는다.
public struct MCPSession: Sendable {
    /// 지원하는 프로토콜 버전. 첫 값이 최신이다.
    public static let supportedProtocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    public static let instructions = "macOS 상단 바 앱 '볼륨 믹서'의 앱별 음량, 시스템 볼륨, 입출력 장치, 패널 유리 종류를 조절합니다. "
        + "앱이나 장치 이름을 정확히 모르면 get_mixer_state로 먼저 확인하세요. 음량은 패널 슬라이더와 같은 0~100 값입니다. "
        + "볼륨 믹서 앱이 실행 중이어야 합니다."

    public typealias ToolCall = @Sendable (String, [String: JSONValue]) -> ControlResponse

    public var serverVersion: String
    public var callTool: ToolCall

    public init(serverVersion: String, callTool: @escaping ToolCall) {
        self.serverVersion = serverVersion
        self.callTool = callTool
    }

    /// 받은 한 줄을 처리해 보낼 한 줄을 반환한다. 알림처럼 답할 것이 없으면 nil이다.
    public func handle(line: String) -> String? {
        guard let message = try? JSONValue.decode(Data(line.utf8)) else {
            return Self.error(id: .null, code: -32700, message: "Parse error").jsonText
        }
        // 2025-03-26 버전은 여러 메시지를 배열로 묶어 보낼 수 있다.
        if case .array(let batch) = message {
            let replies = batch.compactMap(handle(message:))
            return replies.isEmpty ? nil : JSONValue.array(replies).jsonText
        }
        return handle(message: message)?.jsonText
    }

    func handle(message: JSONValue) -> JSONValue? {
        guard case .object(let object) = message else {
            return Self.error(id: .null, code: -32600, message: "Invalid Request")
        }
        // method가 없으면 클라이언트가 보낸 응답이다. 이 서버는 요청을 보내지 않으므로 무시한다.
        guard let method = object["method"]?.stringValue else { return nil }
        // id가 없으면 알림이라 답하지 않는다.
        guard let id = object["id"] else { return nil }
        guard id != .null else {
            return Self.error(id: .null, code: -32600, message: "Invalid Request")
        }
        let params = object["params"]?.objectValue ?? [:]
        switch method {
        case "initialize":
            return Self.result(id: id, initializeResult(params))
        case "ping":
            return Self.result(id: id, [:])
        case "tools/list":
            return Self.result(id: id, ["tools": .array(MixerTool.allCases.map(\.definition))])
        case "tools/call":
            return callToolResult(id: id, params: params)
        default:
            return Self.error(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    /// 클라이언트가 요청한 버전을 지원하면 그대로, 아니면 지원하는 최신 버전으로 답한다.
    private func initializeResult(_ params: [String: JSONValue]) -> JSONValue {
        let requested = params["protocolVersion"]?.stringValue
        let version = requested.flatMap { Self.supportedProtocolVersions.contains($0) ? $0 : nil }
            ?? Self.supportedProtocolVersions[0]
        return [
            "protocolVersion": .string(version),
            "capabilities": ["tools": ["listChanged": false]],
            "serverInfo": ["name": "volume-mixer", "title": "볼륨 믹서", "version": .string(serverVersion)],
            "instructions": .string(Self.instructions),
        ]
    }

    /// 도구 실행 결과와 실패는 결과 안에 담아 AI가 읽고 고칠 수 있게 한다.
    private func callToolResult(id: JSONValue, params: [String: JSONValue]) -> JSONValue {
        guard let name = params["name"]?.stringValue else {
            return Self.error(id: id, code: -32602, message: "Invalid params: name is required")
        }
        guard MixerTool(rawValue: name) != nil else {
            return Self.error(id: id, code: -32602, message: "Unknown tool: \(name)")
        }
        let arguments: [String: JSONValue]
        switch params["arguments"] {
        case nil, .some(.null):
            arguments = [:]
        case .some(.object(let value)):
            arguments = value
        default:
            return Self.error(id: id, code: -32602, message: "Invalid params: arguments must be an object")
        }
        let response = callTool(name, arguments)
        return Self.result(id: id, [
            "content": [["type": "text", "text": .string(response.text)]],
            "isError": .bool(response.isError),
        ])
    }

    static func result(id: JSONValue, _ result: JSONValue) -> JSONValue {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    static func error(id: JSONValue, code: Int, message: String) -> JSONValue {
        ["jsonrpc": "2.0", "id": id, "error": ["code": .int(code), "message": .string(message)]]
    }
}

/// 표준 입출력(stdio)으로 MCP 메시지를 주고받는다. 클라이언트가 입력을 닫으면 끝난다.
public enum MCPStdioServer {
    public static func run(client: ControlSocketClient = ControlSocketClient()) -> Never {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let session = MCPSession(serverVersion: version) { tool, arguments in
            forward(tool: tool, arguments: arguments, client: client)
        }
        while let line = readLine(strippingNewline: true) {
            guard !line.allSatisfy(\.isWhitespace), let reply = session.handle(line: line) else { continue }
            do {
                try FileHandle.standardOutput.write(contentsOf: Data((reply + "\n").utf8))
            } catch {
                exit(1)
            }
        }
        exit(0)
    }

    /// 도구 호출을 실행 중인 앱에 넘긴다.
    public static func forward(tool: String, arguments: [String: JSONValue], client: ControlSocketClient) -> ControlResponse {
        do {
            let reply = try client.send(ControlRequest(tool: tool, arguments: arguments).encoded())
            return try ControlResponse(data: reply)
        } catch ControlSocketError.notRunning {
            return .failure("볼륨 믹서 앱이 실행 중이 아닙니다. 응용 프로그램 폴더에서 볼륨 믹서를 실행한 뒤 다시 시도하세요.")
        } catch ControlSocketError.timedOut {
            return .failure("볼륨 믹서 앱이 응답하지 않습니다. 잠시 뒤 다시 시도하세요.")
        } catch {
            return .failure("볼륨 믹서 앱과 통신하지 못했습니다: \(error)")
        }
    }
}
