import AppKit
import SwiftUI
import os

private let logger = Logger(subsystem: "com.yun.VolumeMixer", category: "panel")

/// 키 입력을 받을 수 있는 테두리 없는 패널. Esc를 누르면 닫는다.
private final class GlassPanelWindow: NSPanel {
    private static let escapeKeyCode: UInt16 = 53

    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// 창 위쪽을 상단 바 뒤에 두므로, 시스템이 창을 상단 바 아래로 밀어 내리지 않게 한다.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == Self.escapeKeyCode {
            onCancel?()
        } else {
            super.keyDown(with: event)
        }
    }
}

/// 패널이 열리고 닫히는 동안의 화면 상태. 컨트롤러가 바꾸고 패널 내용이 따른다.
@MainActor
@Observable
final class PanelPresentation {
    /// 블러와 타일을 함께 덮는 불투명도. 위치와 크기는 움직이지 않는다.
    var opacity = 0.0
    /// 창 위쪽이 상단 바 뒤로 들어간 높이. 패널을 여는 화면의 상단 바 높이다.
    var menuBarHeight: CGFloat = 0
    /// 패널을 여는 화면에서 상단 바와 Dock을 뺀 높이.
    var availableHeight: CGFloat = .infinity
}

/// 패널이 열리고 닫히는 움직임. 실제 제어 센터 타일의 녹화를 프레임별로 재서 맞춘 값이고, 블러도 같은 곡선을 따른다.
private enum PanelMotion {
    /// 열릴 때는 진동 없는 스프링으로 나타난다.
    static let appear = Animation.spring(duration: 0.25, bounce: 0)
    static let disappear = Animation(PanelFadeOut())
    /// 닫기 시작한 첫 프레임에 줄어드는 불투명도.
    static let initialDrop = 0.27
    /// 첫 프레임 이후 완전히 사라질 때까지의 시간. 불투명도는 일정한 속도로 줄어든다.
    static let disappearDuration: TimeInterval = 0.18
    /// 창을 내리는 시점. 화면 갱신이 한두 프레임 늦어도 끝까지 사라진 뒤에 내리도록 여유를 둔다.
    static let orderOutDelay: TimeInterval = disappearDuration + 0.034
}

private struct PanelFadeOut: CustomAnimation {
    func animate<V: VectorArithmetic>(value: V, time: TimeInterval, context: inout AnimationContext<V>) -> V? {
        guard time < PanelMotion.disappearDuration else { return nil }
        let drop = PanelMotion.initialDrop
        return value.scaled(by: drop + (1 - drop) * time / PanelMotion.disappearDuration)
    }
}

/// 상단 바 바로 아래, 화면 오른쪽 끝에 뜨는 테두리 없는 패널.
///
/// 제어 센터처럼 다른 앱의 포커스를 빼앗지 않는다. 바깥을 누르거나 다른 앱으로 전환하면 닫힌다.
@MainActor
final class GlassPanelController {
    /// 패널이 닫혔음을 알린다. 마우스를 올린 채 닫히면 벗어났다는 이벤트가 오지 않아 안쪽 컨트롤이 상태를 정리한다.
    static let didCloseNotification = Notification.Name("com.yun.VolumeMixer.panelDidClose")

    /// 앱을 직접 켜면 그 프로세스가 끝나면서 이전 앱이 다시 활성화된다. 이 전환으로 열자마자 닫히지 않게 한다.
    private static let activationGracePeriod: TimeInterval = 1.5

    private let panel: GlassPanelWindow
    private let hosting: NSHostingController<AnyView>
    private let presentation: PanelPresentation
    private var sizeObservation: NSKeyValueObservation?
    private var outsideClickMonitor: Any?
    private var blurAreaClickMonitor: Any?
    private var appActivationObserver: NSObjectProtocol?
    private weak var anchorWindow: NSWindow?
    private var shownAt = Date.distantPast
    /// 사라지는 움직임이 끝나면 창을 내린다. 값이 있으면 닫히는 중이다.
    private var closingTask: Task<Void, Never>?
    /// 창 안에서 타일이 놓인 영역 바깥의 여백. 블러만 보이는 자리라 누르면 닫는다.
    private let contentInsets: NSEdgeInsets

    /// 닫히는 중이면 열려 있지 않은 것으로 본다. 그 사이 아이콘을 누르면 다시 연다.
    var isShown: Bool {
        panel.isVisible && closingTask == nil
    }

    init(rootView: some View, contentInsets: NSEdgeInsets, presentation: PanelPresentation) {
        self.contentInsets = contentInsets
        self.presentation = presentation
        hosting = NSHostingController(rootView: AnyView(rootView))
        hosting.sizingOptions = .preferredContentSize

        panel = GlassPanelWindow(
            contentRect: NSRect(x: 0, y: 0, width: 340, height: 300),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // 그림자를 켜면 블러 가장자리를 따라 윤곽이 생긴다.
        panel.hasShadow = false
        // isFloatingPanel을 켜면 창 높이가 바뀌므로 먼저 켠다.
        panel.isFloatingPanel = true
        // 상단 바보다 한 층 아래에 둔다. 창이 상단 바 뒤까지 올라가도 상단 바와 그 아이콘은 위에 그려져 흐려지지 않는다.
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue - 1)
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isMovable = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle, .transient]
        panel.contentViewController = hosting
        panel.setAccessibilityLabel("볼륨 믹서")
        panel.onCancel = { [weak self] in
            self?.close(reason: "escape")
        }

        // 드롭다운 목록을 열면 내용이 길어진다. 패널의 위쪽을 고정한 채 크기를 맞춘다.
        sizeObservation = hosting.observe(\.preferredContentSize, options: [.new]) { [weak self] _, change in
            guard let size = change.newValue else { return }
            MainActor.assumeIsolated {
                self?.resize(to: size)
            }
        }
    }

    func show(below button: NSStatusBarButton) {
        guard let buttonWindow = button.window else { return }
        if let closingTask {
            closingTask.cancel()
            self.closingTask = nil
            // 사라지는 동안에는 마우스 이벤트를 받지 않아 포인터가 벗어난 것을 놓쳤을 수 있다.
            NotificationCenter.default.post(name: Self.didCloseNotification, object: nil)
        }
        anchorWindow = buttonWindow
        shownAt = Date()
        presentation.menuBarHeight = Self.menuBarHeight(of: buttonWindow)
        presentation.availableHeight = (buttonWindow.screen ?? NSScreen.main)?.visibleFrame.height ?? .infinity
        hosting.view.layoutSubtreeIfNeeded()
        panel.setFrame(frame(size: currentSize, below: buttonWindow), display: true)

        panel.ignoresMouseEvents = false
        panel.makeKeyAndOrderFront(nil)
        withAnimation(PanelMotion.appear) {
            presentation.opacity = 1
        }
        addCloseTriggers()
    }

    func close(reason: String = "request") {
        guard isShown else { return }
        logger.notice("closed: \(reason, privacy: .public)")
        removeCloseTriggers()
        // 사라지는 동안의 클릭은 뒤에 있는 앱으로 넘긴다.
        panel.ignoresMouseEvents = true
        withAnimation(PanelMotion.disappear) {
            presentation.opacity = 0
        }
        closingTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(PanelMotion.orderOutDelay))
            guard !Task.isCancelled else { return }
            self?.finishClosing()
        }
    }

    private func finishClosing() {
        closingTask = nil
        panel.orderOut(nil)
        NotificationCenter.default.post(name: Self.didCloseNotification, object: nil)
    }

    // MARK: - 위치와 크기

    private var currentSize: NSSize {
        let preferred = hosting.preferredContentSize
        return preferred.width > 0 && preferred.height > 0 ? preferred : hosting.view.fittingSize
    }

    /// 창을 아이콘이 있는 화면의 오른쪽 끝에 붙이고, 위쪽은 상단 바 뒤로 화면 위 끝까지 올린다. Dock이 오른쪽에 있으면 그 왼쪽에 붙인다.
    /// 타일은 창 안의 여백만큼 상단 바 아래에 놓이고, 블러는 상단 바 뒤까지 이어진다.
    private func frame(size: NSSize, below buttonWindow: NSWindow) -> NSRect {
        let anchor = buttonWindow.frame
        let screen = buttonWindow.screen ?? NSScreen.main
        let right = screen?.visibleFrame.maxX ?? anchor.maxX
        let top = screen?.frame.maxY ?? anchor.maxY
        return NSRect(x: right - size.width, y: top - size.height, width: size.width, height: size.height)
    }

    /// 화면 위 끝과 앱이 쓸 수 있는 영역 위 끝 사이의 높이. 상단 바가 숨겨져 있으면 0이다.
    private static func menuBarHeight(of buttonWindow: NSWindow) -> CGFloat {
        guard let screen = buttonWindow.screen ?? NSScreen.main else { return 0 }
        return max(screen.frame.maxY - screen.visibleFrame.maxY, 0)
    }

    private func resize(to size: NSSize) {
        guard size.width > 0, size.height > 0, size != panel.frame.size else { return }
        let top = panel.frame.maxY
        panel.setFrame(NSRect(x: panel.frame.minX, y: top - size.height, width: size.width, height: size.height), display: true)
    }

    // MARK: - 닫는 조건

    private func addCloseTriggers() {
        guard outsideClickMonitor == nil else { return }
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleOutsideClick()
            }
        }
        blurAreaClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            let location = event.locationInWindow
            let windowNumber = event.windowNumber
            let closed = MainActor.assumeIsolated {
                self?.closeIfBlurAreaClicked(at: location, windowNumber: windowNumber) ?? false
            }
            return closed ? nil : event
        }
        appActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let activated = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated {
                self?.handleActivation(of: activated)
            }
        }
    }

    private func removeCloseTriggers() {
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
        }
        outsideClickMonitor = nil
        if let blurAreaClickMonitor {
            NSEvent.removeMonitor(blurAreaClickMonitor)
        }
        blurAreaClickMonitor = nil
        if let appActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(appActivationObserver)
        }
        appActivationObserver = nil
    }

    /// 상단 바 항목은 다른 프로세스가 그릴 수 있어 아이콘을 눌러도 이 경로로 올 수 있다.
    /// 여기서 닫으면 뒤이어 오는 아이콘 동작이 패널을 다시 여니, 아이콘을 누른 경우는 아이콘 동작에 맡긴다.
    private func handleOutsideClick() {
        if let anchorWindow, anchorWindow.frame.contains(NSEvent.mouseLocation) {
            return
        }
        close(reason: "outside click")
    }

    /// 블러만 보이는 여백은 사용자에게 패널 바깥으로 보이므로 누르면 닫는다.
    private func closeIfBlurAreaClicked(at location: NSPoint, windowNumber: Int) -> Bool {
        guard windowNumber == panel.windowNumber else { return false }
        let size = panel.frame.size
        let top = contentInsets.top + presentation.menuBarHeight
        let content = NSRect(
            x: contentInsets.left,
            y: contentInsets.bottom,
            width: size.width - contentInsets.left - contentInsets.right,
            height: size.height - top - contentInsets.bottom
        )
        guard !content.contains(location) else { return false }
        close(reason: "blur area click")
        return true
    }

    private func handleActivation(of processIdentifier: pid_t?) {
        guard processIdentifier != ProcessInfo.processInfo.processIdentifier,
              Date().timeIntervalSince(shownAt) > Self.activationGracePeriod else {
            return
        }
        close(reason: "app switch")
    }
}
