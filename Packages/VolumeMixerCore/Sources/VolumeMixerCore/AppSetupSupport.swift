import Foundation

/// 디스크 이미지로 설치한 앱의 첫 실행 준비에 쓰는 값과 판단.
public enum AppSetupSupport {
    public static let agentLabel = "com.yun.VolumeMixer"
    /// launchd가 실행한 프로세스임을 알리는 환경 변수. 사용자가 직접 켠 프로세스와 구분한다.
    public static let agentEnvironmentKey = "VOLUME_MIXER_AGENT"

    private static let driverExecutable = "Contents/MacOS/VolumeMixerDriver"

    /// 자동 실행이 가리켜도 되는 위치인지 판단한다. 디스크 이미지나 임시 격리 경로에서 실행하면 꺼내면 사라진다.
    public static func isInstalledLocation(bundlePath: String, homeDirectory: String) -> Bool {
        let path = (bundlePath as NSString).standardizingPath
        let home = (homeDirectory as NSString).standardizingPath
        return path.hasPrefix("/Applications/") || path.hasPrefix(home + "/Applications/")
    }

    /// 자동 실행 설정. 비정상 종료되면 다시 켜고, 정상 종료하면 다음 로그인까지 켜지 않는다.
    public static func agentPropertyList(executablePath: String) -> [String: Any] {
        [
            "Label": agentLabel,
            "ProgramArguments": [executablePath],
            "AssociatedBundleIdentifiers": [agentLabel],
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false],
            "LimitLoadToSessionType": "Aqua",
            "ProcessType": "Interactive",
            "EnvironmentVariables": [agentEnvironmentKey: "1"],
        ]
    }

    /// 앱에 든 드라이버와 설치된 드라이버의 실행 파일이 다르면 설치가 필요하다.
    public static func driverNeedsInstall(bundledDriver: URL, installedDriver: URL) -> Bool {
        guard let bundled = try? Data(contentsOf: bundledDriver.appendingPathComponent(driverExecutable)) else {
            return false
        }
        guard let installed = try? Data(contentsOf: installedDriver.appendingPathComponent(driverExecutable)) else {
            return true
        }
        return bundled != installed
    }

    /// 셸 명령의 인자 하나로 쓸 수 있게 감싼다.
    public static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// AppleScript 문자열로 쓸 수 있게 감싼다.
    public static func appleScriptQuoted(_ text: String) -> String {
        let escaped = text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"" + escaped + "\""
    }
}
