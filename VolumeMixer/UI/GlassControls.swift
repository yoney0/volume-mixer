import AppKit
import SwiftUI
import VolumeMixerCore

private extension Animation {
    /// 유리가 부풀어 오르는 듯한 움직임.
    static var liquidGlass: Animation {
        .spring(duration: 0.38, bounce: 0.32)
    }
}

/// 슬라이더와 드롭다운이 함께 쓰는 리퀴드 글라스 강조 표현.
private struct LiquidGlassHighlight<S: InsettableShape>: ViewModifier {
    let isActive: Bool
    let glass: Glass
    let shape: S

    func body(content: Content) -> some View {
        content
            .glassEffect(isActive ? glass : .identity, in: shape)
            .overlay {
                shape
                    .strokeBorder(
                        LinearGradient(
                            colors: [.white.opacity(0.75), .white.opacity(0.12)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.75
                    )
                    .opacity(isActive ? 1 : 0)
            }
            .shadow(color: .black.opacity(isActive ? 0.28 : 0), radius: isActive ? 6 : 0, y: isActive ? 2 : 0)
    }
}

// MARK: - 슬라이더

/// 제어 센터처럼 두꺼운 볼륨 막대. 마우스를 올리면 손잡이가 유리 렌즈로 바뀌고, 드래그와 마우스 휠, 트랙패드로 조절한다.
struct GlassSlider: View {
    @Binding var value: Float
    let label: String
    var isEnabled = true

    @State private var isHovered = false
    @State private var isDragging = false

    /// 손잡이 중심이 움직이는 범위의 여백. 손잡이가 커져도 값과 위치의 관계가 변하지 않게 고정한다.
    private static let thumbInset: CGFloat = 13
    private static let restingTrackHeight: CGFloat = 22
    private static let highlightedTrackHeight: CGFloat = 26

    private var isHighlighted: Bool {
        isEnabled && (isHovered || isDragging)
    }

    private var trackHeight: CGFloat {
        isHighlighted ? Self.highlightedTrackHeight : Self.restingTrackHeight
    }

    private var thumbSize: CGSize {
        if isEnabled && isDragging {
            return CGSize(width: 44, height: 34)
        }
        return isHighlighted ? CGSize(width: 38, height: 30) : CGSize(width: 22, height: 22)
    }

    var body: some View {
        GeometryReader { geometry in
            let travel = max(geometry.size.width - Self.thumbInset * 2, 0)
            let center = Self.thumbInset + travel * CGFloat(min(max(value, 0), 1))
            ZStack(alignment: .leading) {
                // 기본 색(Color.primary)은 유리 밖에서 85%로 흐려지므로 패널 글자색을 쓴다.
                Capsule()
                    .fill(HierarchicalShapeStyle.primary.opacity(0.16))
                    .overlay {
                        Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.5)
                    }
                    .frame(height: trackHeight)
                // 밝은 배경에서도 타일과 구분되도록 윤곽을 둔다.
                Capsule()
                    .fill(Color.white.opacity(0.96))
                    .overlay {
                        Capsule().strokeBorder(Color.black.opacity(0.1), lineWidth: 0.5)
                    }
                    .frame(width: max(center + Self.restingTrackHeight / 2, trackHeight), height: trackHeight)
                    .shadow(color: .black.opacity(0.18), radius: 2.5, y: 0.5)
                Capsule()
                    .fill(.white.opacity(isHighlighted ? 0.3 : 1))
                    .frame(width: thumbSize.width, height: thumbSize.height)
                    .modifier(LiquidGlassHighlight(isActive: isHighlighted, glass: .clear.tint(.white.opacity(0.35)), shape: Capsule()))
                    .shadow(color: .black.opacity(isHighlighted ? 0 : 0.22), radius: 2, y: 0.5)
                    .offset(x: center - thumbSize.width / 2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(height: Self.highlightedTrackHeight + 4)
        .opacity(isEnabled ? 1 : 0.45)
        .overlay {
            SliderInput(
                value: value,
                thumbInset: Self.thumbInset,
                isEnabled: isEnabled,
                onHover: { hovering in
                    withAnimation(.liquidGlass) { isHovered = hovering }
                },
                onDragChange: { dragging in
                    withAnimation(.liquidGlass) { isDragging = dragging }
                },
                onChange: { value = $0 }
            )
        }
        .accessibilityRepresentation {
            Slider(value: $value, in: 0...1) {
                Text(label)
            }
            .disabled(!isEnabled)
        }
    }
}

private struct SliderInput: NSViewRepresentable {
    let value: Float
    let thumbInset: CGFloat
    let isEnabled: Bool
    let onHover: (Bool) -> Void
    let onDragChange: (Bool) -> Void
    let onChange: (Float) -> Void

    func makeNSView(context: Context) -> SliderInputView {
        let view = SliderInputView()
        // 마우스를 올린 채 패널이 닫히면 벗어났다는 이벤트가 오지 않아 강조가 남는다.
        NotificationCenter.default.addObserver(
            view,
            selector: #selector(SliderInputView.resetPointerState),
            name: GlassPanelController.didCloseNotification,
            object: nil
        )
        return view
    }

    func updateNSView(_ view: SliderInputView, context: Context) {
        view.value = value
        view.thumbInset = thumbInset
        view.isEnabled = isEnabled
        view.onHover = onHover
        view.onDragChange = onDragChange
        view.onChange = onChange
    }
}

/// 슬라이더 위의 마우스 입력을 받는다. 그림은 SwiftUI가 맡는다.
final class SliderInputView: NSView {
    /// 손잡이 중심에서 이 거리 안을 누르면 값을 바꾸지 않고 잡는다.
    private static let thumbGrabRadius: CGFloat = 15

    var value: Float = 0
    var thumbInset: CGFloat = 0
    var isEnabled = true
    var onHover: ((Bool) -> Void)?
    var onDragChange: ((Bool) -> Void)?
    var onChange: ((Float) -> Void)?

    private var trackingArea: NSTrackingArea?
    private var grabOffset: CGFloat = 0
    private var scrollAccumulator = VolumeScrollAccumulator()
    private var wheelAcceleration = WheelAcceleration()

    private var travel: CGFloat {
        max(bounds.width - thumbInset * 2, 1)
    }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    // 패널이 비활성 상태여도 첫 클릭부터 동작하게 한다.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    @objc func resetPointerState() {
        onHover?(false)
        onDragChange?(false)
    }

    override func mouseEntered(with event: NSEvent) {
        // 추적 영역은 다른 뷰에 가려져도 동작하므로, 드롭다운 목록 아래에서는 강조하지 않는다.
        guard !DropdownInputView.hasOpenList else { return }
        onHover?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHover?(false)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        let x = convert(event.locationInWindow, from: nil).x
        let center = thumbInset + travel * CGFloat(value)
        grabOffset = abs(x - center) <= Self.thumbGrabRadius ? x - center : 0
        onDragChange?(true)
        applyPointer(x)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isEnabled else { return }
        applyPointer(convert(event.locationInWindow, from: nil).x)
    }

    override func mouseUp(with event: NSEvent) {
        guard isEnabled else { return }
        onDragChange?(false)
    }

    override func scrollWheel(with event: NSEvent) {
        guard isEnabled else {
            // 조절할 수 없는 막대 위에서는 패널이 스크롤되게 한다.
            super.scrollWheel(with: event)
            return
        }
        let amount = VolumeScroll.amount(
            deltaX: event.scrollingDeltaX,
            deltaY: event.scrollingDeltaY,
            isDirectionInverted: event.isDirectionInvertedFromDevice,
            isMomentum: !event.momentumPhase.isEmpty
        )
        guard amount != 0 else { return }
        let next: Float
        if event.hasPreciseScrollingDeltas {
            let change = VolumeScroll.change(forPreciseAmount: amount)
            next = scrollAccumulator.apply(change: change, current: value, at: event.timestamp)
        } else {
            // 마우스 휠은 천천히 돌리면 1%씩, 빠르게 돌릴수록 한 칸에 더 많이 움직인다.
            let direction = amount > 0 ? 1 : -1
            let percent = wheelAcceleration.percent(direction: direction, at: event.timestamp)
            next = scrollAccumulator.apply(percentSteps: direction * percent, current: value, at: event.timestamp)
        }
        onChange?(next)
    }

    private func applyPointer(_ x: CGFloat) {
        let next = Float(min(max((x - grabOffset - thumbInset) / travel, 0), 1))
        if abs(next - value) > 0.0001 {
            onChange?(next)
        }
    }
}

// MARK: - 원형 버튼

/// 음소거 버튼. 음소거 중에는 강조색으로 채운다.
struct RoundMuteButton: View {
    let name: String
    let isMuted: Bool
    var isEnabled = true
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isMuted ? AnyShapeStyle(Color.white) : AnyShapeStyle(HierarchicalShapeStyle.primary))
                .frame(width: 30, height: 30)
                .background {
                    Circle().fill(isMuted ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(HierarchicalShapeStyle.primary.opacity(isHovered ? 0.2 : 0.12)))
                }
                .overlay {
                    Circle().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5)
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.45)
        .scaleEffect(isEnabled && isHovered ? 1.08 : 1)
        .onHover { hovering in
            withAnimation(.liquidGlass) { isHovered = hovering }
        }
        .help(isMuted ? "음소거 해제" : "음소거")
        .accessibilityLabel(isMuted ? "\(name) 음소거 해제" : "\(name) 음소거")
    }
}

// MARK: - 드롭다운

private enum DropdownMetrics {
    static let barHeight: CGFloat = 32
    static let rowHeight: CGFloat = 30
    static let listPadding: CGFloat = 5
    static let cornerRadius: CGFloat = 16
    /// 목록 아래에 남길 패널 여백.
    static let bottomMargin: CGFloat = 14
    static let coordinateSpace = "GlassDropdownHost"
}

/// 드롭다운 목록이 잘리지 않으려면 패널 내용이 얼마나 높아야 하는지 위로 전달한다.
private struct GlassDropdownHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// 드롭다운이 들어 있는 스크롤 영역.
///
/// 평소에는 `maximumHeight`까지만 커진다. 목록이 열려 있는 동안에는 목록이 잘리지 않도록 `maximumOpenHeight`까지 커진다.
struct GlassDropdownScrollView<Content: View>: View {
    let maximumHeight: CGFloat
    let maximumOpenHeight: CGFloat
    @ViewBuilder let content: Content

    @State private var contentHeight: CGFloat = 0
    @State private var requiredHeight: CGFloat = 0
    @State private var scrollOffset: CGFloat = 0
    @State private var scrollPosition = ScrollPosition()

    private var height: CGFloat {
        let resting = min(contentHeight, maximumHeight)
        let open = min(requiredHeight - scrollOffset, maximumOpenHeight)
        return max(resting, open, 1)
    }

    var body: some View {
        ScrollView {
            content
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                .coordinateSpace(.named(DropdownMetrics.coordinateSpace))
                .frame(minHeight: requiredHeight, alignment: .top)
        }
        .scrollPosition($scrollPosition)
        .scrollBounceBehavior(.basedOnSize)
        .onScrollGeometryChange(for: CGFloat.self) { max($0.contentOffset.y + $0.contentInsets.top, 0) } action: { _, offset in
            scrollOffset = offset
        }
        .onPreferenceChange(GlassDropdownHeightKey.self) { [$requiredHeight] height in
            $requiredHeight.wrappedValue = height
        }
        .onChange(of: requiredHeight) { _, required in
            // 화면이 낮아 더 커질 수 없으면 목록 끝이 보이도록 스크롤한다.
            if required - scrollOffset > maximumOpenHeight {
                scrollPosition.scrollTo(y: required - maximumOpenHeight)
            }
        }
        .frame(height: height)
    }
}

/// 현재 선택된 항목만 보여 주는 막대.
///
/// 누르면 막대 자리에 같은 폭의 유리 목록이 겹쳐 열린다. 목록에서는 휠이나 포인터로 강조를 옮기고 눌러 고른다.
struct GlassDropdown<ID: Hashable>: View {
    struct Option: Identifiable {
        let id: ID
        let title: String
    }

    let label: String
    let placeholder: String
    let options: [Option]
    @Binding var selection: ID

    @State private var isOpen = false
    /// 목록이 놓일 자리를 확보할지. 닫히는 움직임이 끝날 때까지 유지해 목록이 도중에 잘리지 않게 한다.
    @State private var reservesSpace = false
    @State private var highlightedIndex = 0
    /// 막대에 실제 선택 대신 보여 줄 항목. 장치가 바뀌기를 기다리는 동안 쓴다.
    @State private var previewID: ID?
    /// 목록 맨 위에 둘 항목. 고른 뒤 닫히는 동안 순서가 바뀌지 않도록 열 때 정한다.
    @State private var topID: ID?
    @State private var barTop: CGFloat = 0

    /// 현재 선택된 항목을 맨 위에 둔 목록.
    private var listOptions: [Option] {
        guard let top = options.firstIndex(where: { $0.id == topID }) else { return options }
        var ordered = options
        ordered.insert(ordered.remove(at: top), at: 0)
        return ordered
    }

    private var listHeight: CGFloat {
        DropdownMetrics.rowHeight * CGFloat(options.count) + DropdownMetrics.listPadding * 2
    }

    private var barTitle: String {
        if let previewID, let option = options.first(where: { $0.id == previewID }) {
            return option.title
        }
        return options.first { $0.id == selection }?.title ?? placeholder
    }

    var body: some View {
        bar
            .overlay(alignment: .top) {
                list
            }
            .overlay(alignment: .top) {
                DropdownInput(
                    isOpen: isOpen,
                    optionCount: options.count,
                    highlightedIndex: highlightedIndex,
                    firstRowOffset: DropdownMetrics.listPadding,
                    rowHeight: DropdownMetrics.rowHeight,
                    onOpenChange: { setOpen($0) },
                    onHighlight: { index in
                        withAnimation(.snappy(duration: 0.2)) { highlightedIndex = index }
                    },
                    onChoose: { choose($0) },
                    onPreviewExpire: { previewID = nil }
                )
                .frame(height: isOpen ? listHeight : DropdownMetrics.barHeight)
            }
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.frame(in: .named(DropdownMetrics.coordinateSpace)).minY
            } action: { top in
                barTop = top
            }
            .preference(
                key: GlassDropdownHeightKey.self,
                value: reservesSpace ? barTop + listHeight + DropdownMetrics.bottomMargin : 0
            )
            .onChange(of: selection) {
                previewID = nil
            }
            .accessibilityRepresentation {
                Picker(label, selection: $selection) {
                    ForEach(options) { option in
                        Text(option.title).tag(option.id)
                    }
                }
            }
            // 목록이 아래쪽 슬라이더를 덮도록 맨 바깥에 둔다. 안쪽에 두면 바깥 뷰에 전달되지 않는다.
            .zIndex(1)
    }

    private var bar: some View {
        HStack(spacing: 6) {
            Text(barTitle)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity)
        .frame(height: DropdownMetrics.barHeight)
        .background {
            Capsule()
                .fill(HierarchicalShapeStyle.primary.opacity(0.1))
                .overlay {
                    Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                }
        }
        .opacity(isOpen ? 0 : 1)
    }

    private var list: some View {
        let shape = RoundedRectangle(cornerRadius: DropdownMetrics.cornerRadius, style: .continuous)
        return ZStack(alignment: .top) {
            Capsule()
                .fill(Color.primary.opacity(0.14))
                .overlay {
                    Capsule().strokeBorder(Color.white.opacity(0.35), lineWidth: 0.75)
                }
                .padding(.horizontal, 5)
                .frame(height: DropdownMetrics.rowHeight - 2)
                .offset(y: DropdownMetrics.listPadding + 1 + DropdownMetrics.rowHeight * CGFloat(highlightedIndex))
            VStack(spacing: 0) {
                ForEach(Array(listOptions.enumerated()), id: \.offset) { _, option in
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .bold))
                            .opacity(option.id == (previewID ?? selection) ? 1 : 0)
                            .frame(width: 12)
                        Text(option.title)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: DropdownMetrics.rowHeight)
                }
            }
            .padding(.vertical, DropdownMetrics.listPadding)
        }
        .frame(maxWidth: .infinity)
        .frame(height: isOpen ? listHeight : DropdownMetrics.barHeight, alignment: .top)
        .clipShape(shape)
        .modifier(LiquidGlassHighlight(isActive: isOpen, glass: .regular.tint(.white.opacity(0.3)), shape: shape))
        .opacity(isOpen ? 1 : 0)
        .allowsHitTesting(false)
    }

    private func setOpen(_ open: Bool) {
        if open {
            topID = previewID ?? selection
            highlightedIndex = 0
            reservesSpace = true
            withAnimation(.liquidGlass) { isOpen = true }
        } else {
            previewID = nil
            closeList()
        }
    }

    private func closeList() {
        withAnimation(.liquidGlass) {
            isOpen = false
        } completion: {
            if !isOpen { reservesSpace = false }
        }
    }

    private func choose(_ index: Int) {
        closeList()
        apply(index)
    }

    /// 장치가 실제로 바뀌는 데 시간이 걸리므로, 그동안 막대에는 고른 항목을 보여 준다.
    private func apply(_ index: Int) {
        let shown = listOptions
        guard shown.indices.contains(index) else { return }
        previewID = shown[index].id
        selection = shown[index].id
    }
}

private struct DropdownInput: NSViewRepresentable {
    let isOpen: Bool
    let optionCount: Int
    let highlightedIndex: Int
    let firstRowOffset: CGFloat
    let rowHeight: CGFloat
    let onOpenChange: (Bool) -> Void
    let onHighlight: (Int) -> Void
    let onChoose: (Int) -> Void
    let onPreviewExpire: () -> Void

    func makeNSView(context: Context) -> DropdownInputView {
        let view = DropdownInputView()
        NotificationCenter.default.addObserver(
            view,
            selector: #selector(DropdownInputView.resetPointerState),
            name: GlassPanelController.didCloseNotification,
            object: nil
        )
        return view
    }

    func updateNSView(_ view: DropdownInputView, context: Context) {
        view.isOpen = isOpen
        view.optionCount = optionCount
        view.highlightedIndex = highlightedIndex
        view.firstRowOffset = firstRowOffset
        view.rowHeight = rowHeight
        view.onOpenChange = onOpenChange
        view.onHighlight = onHighlight
        view.onChoose = onChoose
        view.onPreviewExpire = onPreviewExpire
    }
}

/// 드롭다운의 마우스, 휠, 키보드 입력을 받는다. 그림은 SwiftUI가 맡는다.
final class DropdownInputView: NSView {
    /// 장치가 실제로 바뀌기를 기다리는 동안 막대에 고른 항목을 유지하는 시간.
    private static let previewHoldDuration: TimeInterval = 1
    /// 이만큼 이상 끌어야 누른 채로 고르는 동작으로 본다.
    private static let dragThreshold: CGFloat = 4
    /// 목록을 열거나 휠을 쓴 뒤 포인터가 이만큼 움직여야 강조가 포인터를 따라간다.
    /// 클릭할 때의 작은 손 떨림으로 휠로 고른 항목이 바뀌지 않게 한다.
    private static let hoverThreshold: CGFloat = 8

    /// 패널에서 드롭다운 목록이 열려 있는지.
    private(set) static var hasOpenList = false

    var isOpen = false {
        didSet {
            guard isOpen != oldValue else { return }
            Self.hasOpenList = isOpen
            if isOpen {
                startMonitoring()
            } else {
                stopMonitoring()
            }
        }
    }
    var optionCount = 0
    var highlightedIndex = 0
    var firstRowOffset: CGFloat = 0
    var rowHeight: CGFloat = 1
    var onOpenChange: ((Bool) -> Void)?
    var onHighlight: ((Int) -> Void)?
    var onChoose: ((Int) -> Void)?
    var onPreviewExpire: (() -> Void)?

    private var pointerTrackingArea: NSTrackingArea?
    private weak var pointerTrackingHost: NSView?
    private var eventMonitor: Any?
    private var stepper = ScrollStepper()
    private var pressStart: NSPoint = .zero
    private var pressOpenedList = false
    private var hasDragged = false
    /// 값이 있으면 포인터가 이 위치에서 충분히 벗어날 때까지 강조를 옮기지 않는다.
    private var hoverAnchor: NSPoint?

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override var acceptsFirstResponder: Bool { true }

    // 패널이 비활성 상태여도 첫 클릭부터 동작하게 한다.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stopMonitoring()
            if isOpen {
                Self.hasOpenList = false
            }
        }
    }

    @objc func resetPointerState() {
        if isOpen {
            onOpenChange?(false)
        }
    }

    // MARK: 마우스

    override func mouseMoved(with event: NSEvent) {
        guard isOpen else { return }
        let point = convert(event.locationInWindow, from: nil)
        if let hoverAnchor {
            guard hypot(point.x - hoverAnchor.x, point.y - hoverAnchor.y) >= Self.hoverThreshold else { return }
            self.hoverAnchor = nil
        }
        moveHighlight(to: point)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        pressStart = convert(event.locationInWindow, from: nil)
        hasDragged = false
        pressOpenedList = !isOpen
        if pressOpenedList {
            hoverAnchor = pressStart
            NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(expirePreview), object: nil)
            onOpenChange?(true)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if hypot(point.x - pressStart.x, point.y - pressStart.y) >= Self.dragThreshold {
            hasDragged = true
        }
        if hasDragged {
            moveHighlight(to: point)
        }
    }

    override func mouseUp(with event: NSEvent) {
        // 목록을 연 클릭을 뗀 것이면 목록을 그대로 둔다.
        guard !pressOpenedList || hasDragged else { return }
        if bounds.contains(convert(event.locationInWindow, from: nil)) {
            choose(highlightedIndex)
        } else {
            onOpenChange?(false)
        }
    }

    private func moveHighlight(to point: NSPoint) {
        guard bounds.contains(point) else { return }
        let row = Int(floor((point.y - firstRowOffset) / rowHeight))
        guard (0..<optionCount).contains(row), row != highlightedIndex else { return }
        setHighlight(row)
    }

    private func setHighlight(_ index: Int) {
        highlightedIndex = index
        onHighlight?(index)
    }

    private func choose(_ index: Int) {
        onChoose?(index)
        perform(#selector(expirePreview), with: nil, afterDelay: Self.previewHoldDuration)
    }

    @objc private func expirePreview() {
        onPreviewExpire?()
    }

    // MARK: 휠과 트랙패드

    override func scrollWheel(with event: NSEvent) {
        // 닫힌 막대 위의 휠로 장치가 바뀌지 않게 하고, 패널이 스크롤되게 넘긴다.
        guard isOpen else {
            super.scrollWheel(with: event)
            return
        }
        let steps = stepper.steps(
            deltaY: event.scrollingDeltaY,
            hasPreciseDeltas: event.hasPreciseScrollingDeltas,
            isDirectionInverted: event.isDirectionInvertedFromDevice,
            isMomentum: !event.momentumPhase.isEmpty,
            at: event.timestamp
        )
        guard steps != 0, optionCount > 0 else { return }
        hoverAnchor = convert(event.locationInWindow, from: nil)
        setHighlight(min(max(highlightedIndex + steps, 0), optionCount - 1))
    }

    // MARK: 키보드

    override func keyDown(with event: NSEvent) {
        guard isOpen, optionCount > 0 else {
            super.keyDown(with: event)
            return
        }
        switch event.keyCode {
        case 125:
            setHighlight(min(highlightedIndex + 1, optionCount - 1))
        case 126:
            setHighlight(max(highlightedIndex - 1, 0))
        case 36, 76:
            choose(highlightedIndex)
        case 53:
            onOpenChange?(false)
        default:
            super.keyDown(with: event)
        }
    }

    // MARK: 목록 바깥 입력

    private func startMonitoring() {
        startTrackingPointer()
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .scrollWheel]) { [weak self] event in
            self?.handleEventWhileOpen(event) ?? event
        }
    }

    private func stopMonitoring() {
        stopTrackingPointer()
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
        }
        eventMonitor = nil
    }

    /// 목록이 열려 있는 동안 창 전체의 포인터 이동을 받는다.
    /// 이 뷰에 추적 영역을 두면 목록을 여느라 패널이 늘어나기 전의 보이는 범위에 묶여, 아래쪽 항목에서 포인터를 따라가지 못한다.
    private func startTrackingPointer() {
        guard pointerTrackingArea == nil, let host = window?.contentView else { return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self)
        host.addTrackingArea(area)
        pointerTrackingArea = area
        pointerTrackingHost = host
    }

    private func stopTrackingPointer() {
        if let pointerTrackingArea {
            pointerTrackingHost?.removeTrackingArea(pointerTrackingArea)
        }
        pointerTrackingArea = nil
        pointerTrackingHost = nil
    }

    /// 목록 밖을 누르면 목록만 닫는다. 목록 밖에서 휠을 돌려도 뒤의 슬라이더 대신 목록의 강조를 움직인다.
    private func handleEventWhileOpen(_ event: NSEvent) -> NSEvent? {
        guard event.window === window, !bounds.contains(convert(event.locationInWindow, from: nil)) else {
            return event
        }
        if event.type == .scrollWheel {
            scrollWheel(with: event)
        } else {
            onOpenChange?(false)
        }
        return nil
    }
}
