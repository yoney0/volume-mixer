import AppKit
import SwiftUI
import VolumeMixerCore
import os

private let logger = Logger(subsystem: "com.yun.VolumeMixer", category: "app")

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let statusItemName = "VolumeMixer"

    private let devices = AudioDeviceController()
    private let mixer = AppVolumeController()
    private let glassSettings = PanelGlassSettings()
    private var panel: GlassPanelController?
    private var statusItem: NSStatusItem?
    /// URL로 실행되면 패널을 만들기 전에 URL을 받을 수 있어, 준비된 뒤 연다.
    private var shouldShowPanelAfterLaunch = false
    private var outputRouter: VirtualOutputRouter?
    /// MCP 서버의 도구 호출을 받는 로컬 소켓.
    private var controlHost: MixerControlHost?
    private var terminationSource: DispatchSourceSignal?
    /// 첫 실행 준비만 하고 끝나는 프로세스는 오디오를 건드리지 않는다.
    private var didStartAudio = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard AppSetup.prepare() == .ready else {
            NSApp.terminate(nil)
            return
        }
        didStartAudio = true
        if AppSetup.consumeShowPanelRequest() {
            shouldShowPanelAfterLaunch = true
        }

        // 가상 드라이버가 설치돼 있으면 시스템 오디오 녹음 권한 없이 앱별 볼륨을 처리한다.
        if let router = VirtualOutputRouter() {
            router.onTargetChanged = { [weak self] in
                self?.devices.refreshNow()
            }
            // 패널이나 MCP가 실제 출력 장치의 볼륨을 바로 바꾸면 시스템 볼륨도 함께 맞춘다.
            devices.outputWillChange = { [weak router] device, volume, muted in
                router?.targetWillChange(device: device, volume: volume, muted: muted)
            }
            router.start()
            mixer.driverBackend = router
            outputRouter = router
            logger.notice("using virtual output driver")
        }
        // 종료 신호를 받아도 기본 출력을 실제 장치로 되돌리고 끝낸다.
        signal(SIGTERM, SIG_IGN)
        let terminationSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        terminationSource.setEventHandler {
            NSApp.terminate(nil)
        }
        terminationSource.resume()
        self.terminationSource = terminationSource

        devices.start()
        mixer.start()
        startControlHost()

        placeStatusItemLeftOfControlCenter()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.autosaveName = Self.statusItemName
        item.button?.image = NSImage(systemSymbolName: "slider.vertical.3", accessibilityDescription: "볼륨 믹서")
        item.button?.target = self
        item.button?.action = #selector(statusItemClicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        statusItem = item

        let presentation = PanelPresentation()
        panel = GlassPanelController(
            rootView: MixerPanelView(devices: devices, mixer: mixer, presentation: presentation, glass: glassSettings),
            contentInsets: MixerPanelView.contentInsets,
            presentation: presentation
        )
        logger.notice("launched")

        if shouldShowPanelAfterLaunch {
            shouldShowPanelAfterLaunch = false
            showPanelWhenStatusItemSettles()
        }
    }

    /// 시작 직후에는 상단 바 항목이 자리를 잡는 중이라 패널이 열리지 않거나 다른 곳에 열린다.
    /// 항목 위치가 0.5초 동안 변하지 않으면 연다. 3초가 지나면 그대로 연다.
    private func showPanelWhenStatusItemSettles() {
        Task { [weak self] in
            var lastFrame = NSRect.zero
            var stableCount = 0
            for _ in 0..<60 {
                try? await Task.sleep(for: .milliseconds(50))
                let frame = self?.statusItem?.button?.window?.frame ?? .zero
                stableCount = frame == lastFrame && frame.height > 0 ? stableCount + 1 : 0
                lastFrame = frame
                if stableCount >= 10 {
                    break
                }
            }
            self?.showPanel()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard didStartAudio else { return }
        controlHost?.stop()
        panel?.close()
        mixer.stop()
        devices.stop()
        outputRouter?.stop()
    }

    /// AI가 MCP 서버를 거쳐 패널과 같은 조절을 하도록 로컬 소켓을 연다. 실패해도 패널은 그대로 쓸 수 있다.
    private func startControlHost() {
        let host = MixerControlHost(devices: devices, mixer: mixer, glass: glassSettings)
        do {
            try host.start()
            controlHost = host
            logger.notice("control socket ready")
        } catch {
            logger.error("control socket failed: \(String(describing: error), privacy: .public)")
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            logger.notice("open url \(url.absoluteString, privacy: .public)")
            if DebugControl.handle(url, devices: devices, mixer: mixer, router: outputRouter, statusItem: statusItem) {
                continue
            }
            showPanel()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPanel()
        return false
    }

    /// macOS는 상단 바 항목을 저장된 값 순서로 배치한다. 값이 작을수록 오른쪽이므로
    /// 제어 센터 아이콘의 값 바로 다음을 쓰면 그 왼쪽에 놓인다.
    private func placeStatusItemLeftOfControlCenter() {
        let fallbackPosition = 159.0
        let controlCenterPosition = UserDefaults(suiteName: "com.apple.controlcenter")?
            .object(forKey: "NSStatusItem Preferred Position BentoBox-0") as? Double ?? fallbackPosition
        UserDefaults.standard.set(controlCenterPosition + 1, forKey: "NSStatusItem Preferred Position \(Self.statusItemName)")
    }

    /// 왼쪽 클릭은 패널을 열고 닫고, 오른쪽 클릭이나 Control-클릭은 설정 메뉴를 연다.
    @objc private func statusItemClicked() {
        if let event = NSApp.currentEvent, event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            showSettingsMenu()
        } else {
            togglePanel()
        }
    }

    private func togglePanel() {
        if panel?.isShown == true {
            panel?.close()
        } else {
            showPanel()
        }
    }

    private func showSettingsMenu() {
        let menu = NSMenu()
        for style in PanelGlassStyle.allCases {
            let item = NSMenuItem(title: style.title, action: #selector(chooseGlassStyle(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = style
            item.state = style == glassSettings.style ? .on : .off
            menu.addItem(item)
        }
        // 메뉴를 붙여 두면 왼쪽 클릭도 메뉴를 열므로 여는 동안만 붙인다.
        statusItem?.menu = menu
        statusItem?.button?.performClick(nil)
        statusItem?.menu = nil
    }

    @objc private func chooseGlassStyle(_ item: NSMenuItem) {
        guard let style = item.representedObject as? PanelGlassStyle else { return }
        glassSettings.style = style
        // 고른 결과가 바로 보이도록 닫혀 있으면 연다.
        showPanel()
    }

    private func showPanel() {
        guard let button = statusItem?.button, let panel else {
            shouldShowPanelAfterLaunch = true
            return
        }
        guard !panel.isShown else { return }
        mixer.refreshPermission()
        panel.show(below: button)
    }
}
