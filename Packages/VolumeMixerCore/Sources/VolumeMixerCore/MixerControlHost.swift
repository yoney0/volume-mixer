import Foundation
import MixerControl

/// 앱 쪽 제어 소켓. MCP 서버가 넘긴 도구 호출을 받아 패널과 같은 함수로 처리한다.
@MainActor
public final class MixerControlHost {
    private let executor: MixerCommandExecutor
    private let server: ControlSocketServer

    public init(devices: AudioDeviceController, mixer: AppVolumeController, glass: PanelGlassSettings) {
        executor = MixerCommandExecutor(devices: devices, mixer: mixer, glass: glass)
        server = ControlSocketServer()
    }

    public var socketPath: String {
        server.path
    }

    public func start() throws {
        let executor = executor
        try server.start { request in
            await executor.handle(request)
        }
    }

    public func stop() {
        server.stop()
    }
}
