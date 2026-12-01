import Foundation

/// MCP 서버가 앱에 넘기는 도구 호출.
public struct ControlRequest: Codable, Sendable, Equatable {
    public var tool: String
    public var arguments: [String: JSONValue]

    public init(tool: String, arguments: [String: JSONValue] = [:]) {
        self.tool = tool
        self.arguments = arguments
    }

    public init(data: Data) throws {
        self = try JSONDecoder().decode(ControlRequest.self, from: data)
    }

    public func encoded() -> Data {
        ControlCoding.encode(self)
    }
}

/// 앱의 답. AI에게 보여 줄 글과 실패 여부를 담는다.
public struct ControlResponse: Codable, Sendable, Equatable {
    public var text: String
    public var isError: Bool

    public init(text: String, isError: Bool = false) {
        self.text = text
        self.isError = isError
    }

    public init(data: Data) throws {
        self = try JSONDecoder().decode(ControlResponse.self, from: data)
    }

    public static func failure(_ text: String) -> ControlResponse {
        ControlResponse(text: text, isError: true)
    }

    public func encoded() -> Data {
        ControlCoding.encode(self)
    }
}
