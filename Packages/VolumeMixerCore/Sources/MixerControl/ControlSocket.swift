import Darwin
import Foundation

/// 볼륨 믹서 앱과 MCP 서버를 잇는 로컬 소켓(Unix domain socket).
///
/// 연결마다 요청 한 줄을 보내고 응답 한 줄을 받는다. 소켓은 사용자 폴더 안에 있고 그 사용자만 열 수 있다.
public enum ControlSocket {
    public static var defaultPath: String {
        homeDirectory + "/Library/Application Support/com.yun.VolumeMixer/control.sock"
    }

    /// 실행한 프로그램이 HOME을 바꿔도 앱과 MCP 서버가 같은 경로를 찾도록 계정의 홈 폴더를 쓴다.
    static var homeDirectory: String {
        if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir {
            return String(cString: directory)
        }
        return NSHomeDirectory()
    }

    /// 메시지 하나의 최대 크기.
    static let maximumMessageSize = 1 << 20
}

public enum ControlSocketError: Error, Equatable, Sendable {
    /// 소켓 경로가 시스템 제한(104바이트)보다 길다.
    case pathTooLong
    /// 소켓 경로에 소켓이 아닌 파일이 있다.
    case pathOccupied
    /// 앱이 실행 중이 아니다.
    case notRunning
    case timedOut
    case messageTooLarge
    /// 응답 없이 연결이 끊겼다.
    case closed
    case system(operation: String, code: Int32)
}

/// 소켓 읽기, 쓰기.
enum SocketIO {
    static func makeAddress(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        // 끝을 알리는 0바이트 자리가 남아야 한다.
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw ControlSocketError.pathTooLong
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
        }
        return address
    }

    static func withSocketAddress<Result>(_ address: sockaddr_un, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Result) -> Result {
        withUnsafePointer(to: address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    /// 상대가 먼저 닫아도 SIGPIPE로 프로세스가 끝나지 않게 하고, 읽기와 쓰기에 제한 시간을 둔다.
    static func configure(_ descriptor: Int32, timeout: TimeInterval) {
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let seconds = timeout.rounded(.down)
        var interval = timeval(tv_sec: Int(seconds), tv_usec: Int32((timeout - seconds) * 1_000_000))
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &interval, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &interval, socklen_t(MemoryLayout<timeval>.size))
    }

    /// 줄바꿈이나 연결 끝까지 읽는다. 줄바꿈은 빼고 반환한다.
    static func readLine(_ descriptor: Int32) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count > 0 {
                let chunk = buffer[..<count]
                if let newline = chunk.firstIndex(of: 0x0A) {
                    data.append(contentsOf: chunk[..<newline])
                    return data
                }
                data.append(contentsOf: chunk)
                guard data.count <= ControlSocket.maximumMessageSize else {
                    throw ControlSocketError.messageTooLarge
                }
            } else if count == 0 {
                return data
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN {
                throw ControlSocketError.timedOut
            } else {
                throw ControlSocketError.system(operation: "read", code: errno)
            }
        }
    }

    static func writeAll(_ descriptor: Int32, _ data: Data) throws {
        let bytes = [UInt8](data)
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress! + offset, bytes.count - offset) }
            if written > 0 {
                offset += written
            } else if written < 0, errno == EINTR {
                continue
            } else if written < 0, errno == EAGAIN {
                throw ControlSocketError.timedOut
            } else {
                throw ControlSocketError.system(operation: "write", code: errno)
            }
        }
    }
}

/// MCP 서버 쪽. 요청 한 줄을 보내고 응답 한 줄을 받는다.
public struct ControlSocketClient: Sendable {
    public var path: String
    /// 장치를 바꾸면 앱이 결과를 기다렸다가 답하므로 넉넉히 둔다.
    public var timeout: TimeInterval

    public init(path: String = ControlSocket.defaultPath, timeout: TimeInterval = 10) {
        self.path = path
        self.timeout = timeout
    }

    public func send(_ message: Data) throws -> Data {
        let address = try SocketIO.makeAddress(path)
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            throw ControlSocketError.system(operation: "socket", code: errno)
        }
        defer { close(descriptor) }
        SocketIO.configure(descriptor, timeout: timeout)

        guard SocketIO.withSocketAddress(address, { connect(descriptor, $0, $1) }) == 0 else {
            let code = errno
            // 소켓 파일이 없거나, 앱이 비정상 종료되어 파일만 남은 경우다.
            if code == ENOENT || code == ECONNREFUSED {
                throw ControlSocketError.notRunning
            }
            throw ControlSocketError.system(operation: "connect", code: code)
        }
        try SocketIO.writeAll(descriptor, message + Data([0x0A]))
        let reply = try SocketIO.readLine(descriptor)
        guard !reply.isEmpty else {
            throw ControlSocketError.closed
        }
        return reply
    }
}

/// 앱 쪽. 연결마다 요청 한 줄을 읽어 처리기에 넘기고, 응답 한 줄을 쓴 뒤 닫는다.
public final class ControlSocketServer: @unchecked Sendable {
    public typealias Handler = @Sendable (Data) async -> Data

    /// 요청을 보내지 않는 연결이 오래 남지 않게 한다.
    private static let connectionTimeout: TimeInterval = 2

    public let path: String
    private let queue = DispatchQueue(label: "com.yun.VolumeMixer.control", attributes: .concurrent)
    private let lock = NSLock()
    private var source: DispatchSourceRead?
    /// 다른 프로세스가 새로 만든 소켓을 지우지 않도록 직접 만든 소켓의 파일 번호를 기억한다.
    private var socketInode: ino_t?

    public init(path: String = ControlSocket.defaultPath) {
        self.path = path
    }

    deinit {
        stop()
    }

    public func start(handler: @escaping Handler) throws {
        stop()
        let address = try SocketIO.makeAddress(path)
        try prepareDirectory()
        try removeStaleSocket()

        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            throw ControlSocketError.system(operation: "socket", code: errno)
        }
        guard SocketIO.withSocketAddress(address, { bind(descriptor, $0, $1) }) == 0 else {
            let code = errno
            close(descriptor)
            throw ControlSocketError.system(operation: "bind", code: code)
        }
        func failure(_ operation: String) -> ControlSocketError {
            let code = errno
            close(descriptor)
            unlink(path)
            return .system(operation: operation, code: code)
        }
        // 폴더도 이 사용자만 열 수 있지만, 소켓 파일 자체도 막아 둔다.
        guard chmod(path, 0o600) == 0 else {
            throw failure("chmod")
        }
        guard listen(descriptor, 16) == 0 else {
            throw failure("listen")
        }
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)

        var info = stat()
        let inode = lstat(path, &info) == 0 ? info.st_ino : nil
        let queue = self.queue
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler {
            Self.acceptConnections(on: descriptor, queue: queue, handler: handler)
        }
        source.setCancelHandler {
            close(descriptor)
        }
        lock.withLock {
            self.source = source
            socketInode = inode
        }
        source.resume()
    }

    public func stop() {
        let (source, inode) = lock.withLock {
            defer {
                self.source = nil
                socketInode = nil
            }
            return (self.source, socketInode)
        }
        guard let source else { return }
        source.cancel()
        var info = stat()
        if let inode, lstat(path, &info) == 0, info.st_ino == inode {
            unlink(path)
        }
    }

    private func prepareDirectory() throws {
        let directory = (path as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(
                atPath: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw ControlSocketError.system(operation: "mkdir", code: Int32((error as NSError).code))
        }
        // 이미 있던 폴더도 이 사용자만 열 수 있게 한다.
        guard chmod(directory, 0o700) == 0 else {
            throw ControlSocketError.system(operation: "chmod", code: errno)
        }
    }

    /// 앱이 비정상 종료되면 소켓 파일이 남으므로 지우고 새로 만든다. 소켓이 아닌 파일은 건드리지 않는다.
    private func removeStaleSocket() throws {
        var info = stat()
        guard lstat(path, &info) == 0 else { return }
        guard (info.st_mode & S_IFMT) == S_IFSOCK else {
            throw ControlSocketError.pathOccupied
        }
        unlink(path)
    }

    private static func acceptConnections(on listener: Int32, queue: DispatchQueue, handler: @escaping Handler) {
        while true {
            let client = accept(listener, nil, nil)
            guard client >= 0 else { return }
            // macOS에서는 받은 소켓이 듣는 소켓의 non-blocking 설정을 물려받는다.
            _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
            SocketIO.configure(client, timeout: connectionTimeout)
            guard isSameUser(client) else {
                close(client)
                continue
            }
            queue.async {
                serve(client, handler: handler)
            }
        }
    }

    private static func serve(_ client: Int32, handler: @escaping Handler) {
        guard let request = try? SocketIO.readLine(client), !request.isEmpty else {
            close(client)
            return
        }
        Task {
            let reply = await handler(request)
            try? SocketIO.writeAll(client, reply + Data([0x0A]))
            close(client)
        }
    }

    private static func isSameUser(_ descriptor: Int32) -> Bool {
        var uid = uid_t()
        var gid = gid_t()
        return getpeereid(descriptor, &uid, &gid) == 0 && uid == geteuid()
    }
}
