import Foundation
import Testing
@testable import MixerControl
@testable import VolumeMixerCore

/// 받은 도구 호출을 기록한다.
private final class CallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [(tool: String, arguments: [String: JSONValue])] = []

    func record(_ tool: String, _ arguments: [String: JSONValue]) {
        lock.withLock { calls.append((tool, arguments)) }
    }

    var all: [(tool: String, arguments: [String: JSONValue])] {
        lock.withLock { calls }
    }
}

@Suite("MCP 메시지 처리")
struct MCPSessionTests {
    private func session(reply: ControlResponse = ControlResponse(text: "ok"), log: CallLog = CallLog()) -> MCPSession {
        MCPSession(serverVersion: "1.0") { tool, arguments in
            log.record(tool, arguments)
            return reply
        }
    }

    private func respond(_ session: MCPSession, _ message: JSONValue) throws -> JSONValue {
        let line = try #require(session.handle(line: message.jsonText))
        return try JSONValue.decode(Data(line.utf8))
    }

    @Test("지원하는 버전을 요청하면 같은 버전으로 답한다")
    func echoesSupportedVersion() throws {
        let reply = try respond(session(), [
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "test", "version": "1"]],
        ])
        #expect(reply["id"] == 1)
        #expect(reply["result"]?["protocolVersion"] == "2025-06-18")
        #expect(reply["result"]?["capabilities"]?["tools"] != nil)
        #expect(reply["result"]?["serverInfo"]?["name"] == "volume-mixer")
        #expect(reply["result"]?["instructions"]?.stringValue?.isEmpty == false)
    }

    @Test("모르는 버전을 요청하면 지원하는 최신 버전으로 답한다")
    func answersLatestForUnknownVersion() throws {
        let reply = try respond(session(), ["jsonrpc": "2.0", "id": "a", "method": "initialize", "params": ["protocolVersion": "2099-01-01"]])
        #expect(reply["id"] == "a")
        #expect(reply["result"]?["protocolVersion"] == .string(MCPSession.supportedProtocolVersions[0]))
    }

    @Test("알림과 클라이언트의 응답에는 답하지 않는다")
    func ignoresNotifications() {
        #expect(session().handle(line: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#) == nil)
        #expect(session().handle(line: #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":3}}"#) == nil)
        #expect(session().handle(line: #"{"jsonrpc":"2.0","id":9,"result":{}}"#) == nil)
    }

    @Test("도구 목록에 모든 도구의 정의가 들어 있다")
    func listsTools() throws {
        let reply = try respond(session(), ["jsonrpc": "2.0", "id": 2, "method": "tools/list"])
        guard case .array(let tools)? = reply["result"]?["tools"] else {
            Issue.record("도구 목록이 없다")
            return
        }
        #expect(tools.compactMap { $0["name"]?.stringValue } == MixerTool.allCases.map(\.rawValue))
        for tool in tools {
            #expect(tool["inputSchema"]?["type"] == "object")
            #expect(tool["description"]?.stringValue?.isEmpty == false)
            #expect(tool["title"]?.stringValue?.isEmpty == false)
        }
        #expect(tools.first?["annotations"]?["readOnlyHint"] == true)
        #expect(tools.last?["annotations"]?["readOnlyHint"] == false)
    }

    @Test("도구 호출은 이름과 인자를 넘기고 결과를 그대로 담는다")
    func forwardsToolCalls() throws {
        let log = CallLog()
        let reply = try respond(session(reply: .failure("앱이 없습니다"), log: log), [
            "jsonrpc": "2.0", "id": 3, "method": "tools/call",
            "params": ["name": "set_app_volume", "arguments": ["app": "Music", "volume": 30]],
        ])
        #expect(log.all.count == 1)
        #expect(log.all.first?.tool == "set_app_volume")
        #expect(log.all.first?.arguments == ["app": "Music", "volume": 30])
        #expect(reply["result"]?["isError"] == true)
        #expect(reply["result"]?["content"] == [["type": "text", "text": "앱이 없습니다"]])
    }

    @Test("인자가 없는 도구 호출은 빈 인자로 넘긴다")
    func passesEmptyArguments() throws {
        let log = CallLog()
        _ = try respond(session(log: log), ["jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": ["name": "get_mixer_state"]])
        #expect(log.all.first?.arguments == [:])
    }

    @Test("모르는 도구와 메서드, 잘못된 JSON은 오류로 답한다")
    func reportsProtocolErrors() throws {
        let log = CallLog()
        let unknownTool = try respond(session(log: log), ["jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": ["name": "delete_everything"]])
        #expect(unknownTool["error"]?["code"] == -32602)
        let badArguments = try respond(session(log: log), [
            "jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": ["name": "get_mixer_state", "arguments": "all"],
        ])
        #expect(badArguments["error"]?["code"] == -32602)
        #expect(log.all.isEmpty)

        let unknownMethod = try respond(session(), ["jsonrpc": "2.0", "id": 7, "method": "resources/list"])
        #expect(unknownMethod["error"]?["code"] == -32601)
        #expect(unknownMethod["id"] == 7)

        let parseError = try JSONValue.decode(Data(try #require(session().handle(line: "{not json")).utf8))
        #expect(parseError["error"]?["code"] == -32700)
        #expect(parseError["id"] == .null)
    }

    @Test("ping에는 빈 결과로 답하고, 묶음 요청에는 묶음으로 답한다")
    func answersPingAndBatch() throws {
        let ping = try respond(session(), ["jsonrpc": "2.0", "id": 8, "method": "ping"])
        #expect(ping["result"] == [:])

        let batch = try respond(session(), [
            ["jsonrpc": "2.0", "id": 9, "method": "ping"],
            ["jsonrpc": "2.0", "method": "notifications/initialized"],
        ])
        guard case .array(let replies) = batch else {
            Issue.record("묶음으로 답하지 않았다")
            return
        }
        #expect(replies.count == 1)
        #expect(replies.first?["id"] == 9)
    }

    @Test("답은 줄바꿈이 없는 한 줄이다")
    func repliesOnOneLine() throws {
        let line = try #require(session(reply: ControlResponse(text: "첫 줄\n둘째 줄")).handle(
            line: #"{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"get_mixer_state"}}"#
        ))
        #expect(!line.contains("\n"))
        #expect(try JSONValue.decode(Data(line.utf8))["result"]?["content"] == [["type": "text", "text": "첫 줄\n둘째 줄"]])
    }

    @Test("유리 이름이 패널 메뉴와 같다")
    func glassTitlesMatchMenu() {
        #expect(MixerTool.glassStyleTitles == PanelGlassStyle.allCases.map(\.title))
    }

    @Test("JSON의 정수와 실수, 참거짓을 구분해 읽는다")
    func decodesJSONTypes() throws {
        let value = try JSONValue.decode(Data(#"{"a":1,"b":1.5,"c":true,"d":null,"e":"글","f":[1,"x"]}"#.utf8))
        #expect(value == ["a": 1, "b": 1.5, "c": true, "d": .null, "e": "글", "f": [1, "x"]])
        #expect(value["a"]?.numberValue == 1)
        #expect(value["c"]?.numberValue == nil)
    }
}
