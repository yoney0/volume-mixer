import Foundation
import Testing
import VolumeMixerCore

@Suite("첫 실행 준비")
struct AppSetupSupportTests {
    private let home = "/Users/tester"

    @Test("응용 프로그램 폴더는 설치 위치로 인정한다", arguments: [
        "/Applications/VolumeMixer.app",
        "/Applications/Utilities/VolumeMixer.app",
        "/Users/tester/Applications/VolumeMixer.app",
    ])
    func installedLocations(path: String) {
        #expect(AppSetupSupport.isInstalledLocation(bundlePath: path, homeDirectory: home))
    }

    @Test("꺼내면 사라지거나 임시인 위치는 인정하지 않는다", arguments: [
        "/Volumes/볼륨 믹서/VolumeMixer.app",
        "/private/var/folders/ab/cd/T/AppTranslocation/1234/d/VolumeMixer.app",
        "/Users/tester/Downloads/VolumeMixer.app",
        "/ApplicationsOther/VolumeMixer.app",
        "/Users/other/Applications/VolumeMixer.app",
    ])
    func otherLocations(path: String) {
        #expect(!AppSetupSupport.isInstalledLocation(bundlePath: path, homeDirectory: home))
    }

    @Test("자동 실행 설정은 launchd가 읽을 수 있고 실행한 쪽을 알린다")
    func agentPropertyList() throws {
        let executable = "/Applications/VolumeMixer.app/Contents/MacOS/VolumeMixer"
        let list = AppSetupSupport.agentPropertyList(executablePath: executable)
        let data = try PropertyListSerialization.data(fromPropertyList: list, format: .xml, options: 0)
        let decoded = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])

        #expect(decoded["Label"] as? String == AppSetupSupport.agentLabel)
        #expect(decoded["ProgramArguments"] as? [String] == [executable])
        #expect(decoded["RunAtLoad"] as? Bool == true)
        #expect((decoded["KeepAlive"] as? [String: Bool])?["SuccessfulExit"] == false)
        #expect((decoded["EnvironmentVariables"] as? [String: String])?[AppSetupSupport.agentEnvironmentKey] == "1")
    }

    @Test("문자열을 감싸도 셸에서 원래 값으로 읽힌다", arguments: [
        "/Applications/VolumeMixer.app",
        "/Volumes/볼륨 믹서/VolumeMixer.app",
        "it's $HOME `date` \"quoted\" \\ end",
    ])
    func shellQuoting(text: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "printf %s " + AppSetupSupport.shellQuoted(text)]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(String(data: data, encoding: .utf8) == text)
    }

    @Test("문자열을 감싸도 AppleScript에서 원래 값으로 읽힌다", arguments: [
        "볼륨 믹서가 드라이버를 설치합니다.",
        "/bin/zsh -fp '/Volumes/볼륨 믹서/install.sh'",
        "back\\slash and \"quote\"",
    ])
    @MainActor // NSAppleScript는 메인 스레드에서만 쓸 수 있다.
    func appleScriptQuoting(text: String) throws {
        let script = try #require(NSAppleScript(source: "return " + AppSetupSupport.appleScriptQuoted(text)))
        var error: NSDictionary?
        let result = script.executeAndReturnError(&error)
        #expect(error == nil)
        #expect(result.stringValue == text)
    }
}

@Suite("드라이버 설치 판단")
struct DriverInstallCheckTests {
    private func makeDriver(in folder: URL, name: String, contents: String) throws -> URL {
        let driver = folder.appendingPathComponent(name)
        let executable = driver.appendingPathComponent("Contents/MacOS/VolumeMixerDriver")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: executable)
        return driver
    }

    private func withFolder(_ body: (URL) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try body(folder)
    }

    @Test("설치된 드라이버가 없으면 설치한다")
    func missing() throws {
        try withFolder { folder in
            let bundled = try makeDriver(in: folder, name: "bundled", contents: "a")
            let installed = folder.appendingPathComponent("installed")
            #expect(AppSetupSupport.driverNeedsInstall(bundledDriver: bundled, installedDriver: installed))
        }
    }

    @Test("같은 드라이버면 설치하지 않는다")
    func same() throws {
        try withFolder { folder in
            let bundled = try makeDriver(in: folder, name: "bundled", contents: "a")
            let installed = try makeDriver(in: folder, name: "installed", contents: "a")
            #expect(!AppSetupSupport.driverNeedsInstall(bundledDriver: bundled, installedDriver: installed))
        }
    }

    @Test("다른 드라이버면 설치한다")
    func different() throws {
        try withFolder { folder in
            let bundled = try makeDriver(in: folder, name: "bundled", contents: "new")
            let installed = try makeDriver(in: folder, name: "installed", contents: "old")
            #expect(AppSetupSupport.driverNeedsInstall(bundledDriver: bundled, installedDriver: installed))
        }
    }

    @Test("앱에 드라이버가 없으면 설치하지 않는다")
    func nothingBundled() throws {
        try withFolder { folder in
            let bundled = folder.appendingPathComponent("bundled")
            let installed = try makeDriver(in: folder, name: "installed", contents: "a")
            #expect(!AppSetupSupport.driverNeedsInstall(bundledDriver: bundled, installedDriver: installed))
        }
    }
}
