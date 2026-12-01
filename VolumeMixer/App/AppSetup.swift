import AppKit
import VolumeMixerCore
import os

private let logger = Logger(subsystem: "com.yun.VolumeMixer", category: "setup")

/// 디스크 이미지로 설치한 앱의 실행 전 준비.
///
/// 드라이버가 없으면 관리자 암호를 받아 설치한다. 사용자가 직접 켠 프로세스는 자동 실행을 등록한 뒤
/// launchd가 실행한 프로세스에 넘기고 끝난다. launchd 아래에서 돌아야 비정상 종료 때 다시 켜진다.
/// 앱 안에 드라이버가 없는 개발용 빌드는 스크립트로 설치하므로 이 단계를 건너뛴다.
@MainActor
enum AppSetup {
    enum Outcome {
        case ready
        case quit
    }

    private enum InstallOutcome {
        case installed
        case cancelled
        case failed(String)
    }

    private static let installedDriverPath = "/Library/Audio/Plug-Ins/HAL/VolumeMixerDriver.driver"
    private static let showPanelKey = "setup.showPanelOnLaunch"
    private static let driverWaitSeconds = 15.0
    private static let launchctl = "/bin/launchctl"

    static func prepare() -> Outcome {
        let bundle = Bundle.main
        guard let bundledDriver = bundle.builtInPlugInsURL?.appendingPathComponent("VolumeMixerDriver.driver"),
              FileManager.default.fileExists(atPath: bundledDriver.path),
              let installScript = bundle.url(forResource: "install-driver", withExtension: "sh"),
              let executablePath = bundle.executablePath else {
            return .ready
        }

        let launchedByAgent = ProcessInfo.processInfo.environment[AppSetupSupport.agentEnvironmentKey] != nil
        if !launchedByAgent,
           !AppSetupSupport.isInstalledLocation(bundlePath: bundle.bundlePath, homeDirectory: NSHomeDirectory()) {
            showAlert(
                title: "응용 프로그램 폴더로 옮긴 뒤 실행해 주세요",
                message: "볼륨 믹서를 응용 프로그램 폴더로 끌어다 놓은 다음, 그곳에서 다시 실행합니다."
            )
            return .quit
        }

        guard prepareDriver(bundledDriver: bundledDriver, installScript: installScript) else {
            return .quit
        }
        if launchedByAgent {
            return .ready
        }

        // 넘겨받은 프로세스가 패널을 열어 설치가 끝났음을 보여 준다. 넘기지 못하면 이 프로세스가 연다.
        UserDefaults.standard.set(true, forKey: showPanelKey)
        UserDefaults.standard.synchronize()
        if startAgent(executablePath: executablePath) {
            logger.notice("handed over to launch agent")
            return .quit
        }
        logger.error("could not start launch agent")
        return .ready
    }

    static func consumeShowPanelRequest() -> Bool {
        let requested = UserDefaults.standard.bool(forKey: showPanelKey)
        if requested {
            UserDefaults.standard.removeObject(forKey: showPanelKey)
        }
        return requested
    }

    // MARK: - 드라이버

    /// 계속 실행해도 되면 true를 돌려준다. 드라이버가 없는 채로 실행하면 시스템 오디오 녹음 방식으로 동작하므로 끝낸다.
    private static func prepareDriver(bundledDriver: URL, installScript: URL) -> Bool {
        let installedDriver = URL(fileURLWithPath: installedDriverPath)
        guard AppSetupSupport.driverNeedsInstall(bundledDriver: bundledDriver, installedDriver: installedDriver) else {
            return true
        }
        // 이전 드라이버가 있으면 거절해도 그대로 쓸 수 있다.
        let isUpdate = FileManager.default.fileExists(atPath: installedDriverPath)

        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = isUpdate ? "가상 오디오 드라이버를 업데이트할까요?" : "가상 오디오 드라이버를 설치할까요?"
        alert.informativeText = "앱별 음량을 조절하는 데 필요합니다. 관리자 암호를 입력하면 설치되고, 오디오 서비스가 재시작되어 소리가 잠깐 끊깁니다."
        alert.addButton(withTitle: isUpdate ? "업데이트" : "설치")
        alert.addButton(withTitle: isUpdate ? "나중에" : "종료")
        guard alert.runModal() == .alertFirstButtonReturn else {
            return isUpdate
        }

        switch runInstallScript(installScript, driver: bundledDriver) {
        case .cancelled:
            return isUpdate
        case .failed(let message):
            logger.error("driver install failed: \(message, privacy: .public)")
            showAlert(title: "드라이버를 설치하지 못했습니다", message: message)
            return isUpdate
        case .installed:
            logger.notice("driver installed")
            if waitForDriver() {
                return true
            }
            showAlert(
                title: "드라이버를 불러오지 못했습니다",
                message: "앱을 다시 실행해 주세요. 문제가 계속되면 Mac을 재시동합니다."
            )
            return false
        }
    }

    private static func runInstallScript(_ script: URL, driver: URL) -> InstallOutcome {
        // -f: 사용자의 셸 설정을 관리자 권한으로 읽지 않는다. -p: zsh가 시작할 때 관리자 권한을 버리지 않게 한다.
        let command = "/bin/zsh -fp \(AppSetupSupport.shellQuoted(script.path)) \(AppSetupSupport.shellQuoted(driver.path))"
        let prompt = "볼륨 믹서가 가상 오디오 드라이버를 설치하려면 관리자 암호가 필요합니다."
        let source = "do shell script \(AppSetupSupport.appleScriptQuoted(command)) with prompt \(AppSetupSupport.appleScriptQuoted(prompt)) with administrator privileges"
        guard let appleScript = NSAppleScript(source: source) else {
            return .failed("설치 명령을 만들지 못했습니다.")
        }
        var error: NSDictionary?
        appleScript.executeAndReturnError(&error)
        guard let error else {
            return .installed
        }
        // -128은 암호 창에서 취소한 경우다.
        if error[NSAppleScript.errorNumber] as? Int == -128 {
            return .cancelled
        }
        return .failed(error[NSAppleScript.errorMessage] as? String ?? "알 수 없는 오류가 발생했습니다.")
    }

    /// 앱은 시작할 때만 드라이버를 찾으므로 장치가 나타난 뒤에 넘어간다.
    private static func waitForDriver() -> Bool {
        let deadline = Date().addingTimeInterval(driverWaitSeconds)
        while Date() < deadline {
            if VirtualOutputDevice.find() != nil {
                return true
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return false
    }

    // MARK: - 자동 실행

    /// 자동 실행을 등록하고 launchd가 앱을 실행하게 한다.
    private static func startAgent(executablePath: String) -> Bool {
        let label = AppSetupSupport.agentLabel
        let domain = "gui/\(getuid())"
        let folder = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/LaunchAgents")
        let plist = folder.appendingPathComponent("\(label).plist")

        // 이미 등록돼 있으면 내렸다가 다시 올린다. 실행 중인 다른 위치의 앱은 정상 종료된다.
        run(launchctl, ["bootout", "\(domain)/\(label)"])
        waitForOtherInstancesToExit()
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let list = AppSetupSupport.agentPropertyList(executablePath: executablePath)
            let data = try PropertyListSerialization.data(fromPropertyList: list, format: .xml, options: 0)
            try data.write(to: plist, options: .atomic)
        } catch {
            logger.error("could not write launch agent: \(error.localizedDescription, privacy: .public)")
            return false
        }
        // 방금 내린 서비스가 정리되는 동안에는 등록이 실패할 수 있어 몇 번 더 시도한다.
        for _ in 0..<4 {
            if run(launchctl, ["bootstrap", domain, plist.path]) == 0 {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }
        return false
    }

    private static func waitForOtherInstancesToExit() {
        let current = NSRunningApplication.current.processIdentifier
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: AppSetupSupport.agentLabel)
                .filter { $0.processIdentifier != current }
            if others.isEmpty {
                return
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
    }

    @discardableResult
    private static func run(_ path: String, _ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return -1
        }
        process.waitUntilExit()
        return process.terminationStatus
    }

    private static func showAlert(title: String, message: String) {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "확인")
        alert.runModal()
    }
}
