import AppKit
import Foundation
import VolumeMixerCore

/// 자동 검증용 URL 명령. `--debug-control` 인자로 실행했을 때만 동작한다.
///
/// 예: `volumemixer://debug/set?bundle=com.spotify.client&level=0.5`
@MainActor
enum DebugControl {
    private static let isEnabled = CommandLine.arguments.contains("--debug-control")

    /// 처리한 명령이면 true를 반환한다.
    static func handle(_ url: URL, devices: AudioDeviceController, mixer: AppVolumeController, router: VirtualOutputRouter?, statusItem: NSStatusItem?) -> Bool {
        guard isEnabled, url.host == "debug",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else {
            return false
        }
        func value(_ name: String) -> String? {
            items.first { $0.name == name }?.value
        }
        let app = value("bundle").map(AppID.init(bundleID:))

        switch url.lastPathComponent {
        case "set":
            if let app, let level = value("level").flatMap(Float.init) {
                mixer.setVolume(level, for: app)
            }
        case "mute":
            if let app {
                mixer.setMuted(value("muted") == "1", for: app)
            }
        case "reset":
            if let app {
                mixer.reset(app)
            }
        case "dump":
            if let path = value("path") {
                dump(to: path, devices: devices, mixer: mixer, router: router, statusItem: statusItem)
            }
        default:
            break
        }
        return true
    }

    private static func dump(to path: String, devices: AudioDeviceController, mixer: AppVolumeController, router: VirtualOutputRouter?, statusItem: NSStatusItem?) {
        var lines = ["permission=\(mixer.permission)"]
        for app in mixer.apps {
            lines.append("app \(app.id.bundleID) name=\(app.name) playing=\(app.isPlaying) level=\(app.volume.level) muted=\(app.volume.isMuted) status=\(app.status)")
        }
        for device in devices.devices {
            let isDefaultOutput = device.id == devices.defaultOutputID
            let isDefaultInput = device.id == devices.defaultInputID
            lines.append("device \(device.name) uid=\(device.uid) defaultOut=\(isDefaultOutput) defaultIn=\(isDefaultInput) aggregate=\(device.isAggregate) out=\(String(describing: device.output)) in=\(String(describing: device.input))")
        }
        lines.append(router?.statusDescription ?? "router none")
        lines.append("statusItem frame=\(statusItem?.button?.window.map { NSStringFromRect($0.frame) } ?? "-")")
        try? lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
    }
}
