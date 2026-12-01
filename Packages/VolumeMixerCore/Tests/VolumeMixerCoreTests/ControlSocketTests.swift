import Darwin
import Foundation
import Testing
@testable import MixerControl

@Suite("제어 소켓")
struct ControlSocketTests {
    /// 테스트마다 새 폴더를 쓴다. 소켓 경로는 104바이트보다 짧아야 하므로 이름을 짧게 한다.
    private func makePath() -> (directory: String, socket: String) {
        let directory = NSTemporaryDirectory() + "vm-" + UUID().uuidString.prefix(8)
        return (directory, directory + "/c.sock")
    }

    @Test("요청 한 줄을 보내고 처리기의 답을 받는다")
    func roundTrip() throws {
        let (directory, path) = makePath()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let server = ControlSocketServer(path: path)
        try server.start { request in
            Data("답:".utf8) + request
        }
        defer { server.stop() }

        let reply = try ControlSocketClient(path: path, timeout: 2).send(Data("안녕".utf8))
        #expect(String(decoding: reply, as: UTF8.self) == "답:안녕")
    }

    @Test("한 번에 읽는 크기보다 긴 답도 그대로 받는다")
    func handlesLongReplies() throws {
        let (directory, path) = makePath()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let long = Data(String(repeating: "가", count: 20_000).utf8)
        let server = ControlSocketServer(path: path)
        try server.start { _ in long }
        defer { server.stop() }

        #expect(try ControlSocketClient(path: path, timeout: 2).send(Data("x".utf8)) == long)
    }

    @Test("소켓과 폴더는 이 사용자만 열 수 있다")
    func restrictsPermissions() throws {
        let (directory, path) = makePath()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let server = ControlSocketServer(path: path)
        try server.start { $0 }
        defer { server.stop() }

        var info = stat()
        #expect(lstat(path, &info) == 0)
        #expect(info.st_mode & S_IFMT == S_IFSOCK)
        #expect(info.st_mode & 0o777 == 0o600)
        #expect(lstat(directory, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o700)
    }

    @Test("멈추면 소켓 파일을 지우고, 이후 연결은 앱이 꺼진 것으로 본다")
    func stopRemovesSocket() throws {
        let (directory, path) = makePath()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let server = ControlSocketServer(path: path)
        try server.start { $0 }
        server.stop()

        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(throws: ControlSocketError.notRunning) {
            try ControlSocketClient(path: path, timeout: 1).send(Data("x".utf8))
        }
    }

    @Test("비정상 종료로 남은 소켓 파일은 새로 시작할 때 바꾼다")
    func replacesStaleSocket() throws {
        let (directory, path) = makePath()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        // 아무도 듣지 않는 소켓 파일을 만든다.
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let stale = socket(AF_UNIX, SOCK_STREAM, 0)
        let address = try SocketIO.makeAddress(path)
        #expect(SocketIO.withSocketAddress(address) { bind(stale, $0, $1) } == 0)
        close(stale)
        #expect(throws: ControlSocketError.notRunning) {
            try ControlSocketClient(path: path, timeout: 1).send(Data("x".utf8))
        }

        let server = ControlSocketServer(path: path)
        try server.start { _ in Data("새 앱".utf8) }
        defer { server.stop() }
        let reply = try ControlSocketClient(path: path, timeout: 2).send(Data("x".utf8))
        #expect(String(decoding: reply, as: UTF8.self) == "새 앱")
    }

    @Test("소켓 자리에 다른 파일이 있으면 지우지 않고 실패한다")
    func keepsOtherFiles() throws {
        let (directory, path) = makePath()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: path, contents: Data("기록".utf8))

        #expect(throws: ControlSocketError.pathOccupied) {
            try ControlSocketServer(path: path).start { $0 }
        }
        #expect(FileManager.default.contents(atPath: path) == Data("기록".utf8))
    }

    @Test("경로가 너무 길면 시작하지 않는다")
    func rejectsLongPath() {
        let path = NSTemporaryDirectory() + String(repeating: "a", count: 120) + "/c.sock"
        #expect(throws: ControlSocketError.pathTooLong) {
            try ControlSocketServer(path: path).start { $0 }
        }
        #expect(!FileManager.default.fileExists(atPath: (path as NSString).deletingLastPathComponent))
    }

    @Test("기본 경로는 계정의 Application Support 폴더 안에 있다")
    func defaultPathIsInApplicationSupport() throws {
        #expect(ControlSocket.defaultPath.hasSuffix("/Library/Application Support/com.yun.VolumeMixer/control.sock"))
        #expect(ControlSocket.defaultPath.hasPrefix(ControlSocket.homeDirectory))
        _ = try SocketIO.makeAddress(ControlSocket.defaultPath)
    }
}
