import AppKit
import QuartzCore
import SwiftUI

/// 색을 더하지 않고 창 뒤만 흐린다. 왼쪽과 아래쪽 가장자리는 서서히 사라지고, 위쪽과 오른쪽은 창 끝까지 흐린다.
struct BackdropBlur: NSViewRepresentable {
    let radius: CGFloat
    let fade: TileFade

    func makeNSView(context: Context) -> BackdropBlurNSView {
        BackdropBlurNSView(radius: radius)
    }

    func updateNSView(_ view: BackdropBlurNSView, context: Context) {
        view.fade = fade
    }
}

/// 타일 밖에서 블러와 블러 색이 사라지는 모양. 타일의 둥근 가장자리에서 곧바로 줄기 시작해 범위 끝에서 0이 된다.
struct TileFade: Equatable {
    /// 창 크기.
    let size: CGSize
    /// 타일이 모인 영역. 창 왼쪽 위가 원점이다.
    let tileRegion: CGRect
    let cornerRadius: CGFloat
    /// 왼쪽과 아래쪽에서 0이 되기까지의 거리.
    let range: CGFloat

    /// 블러의 마스크. 위쪽은 상단 바 뒤까지, 오른쪽은 화면 끝까지 이어지도록 줄이지 않는다.
    func blurMask() -> CGImage? {
        let left = tileRegion.minX + cornerRadius
        let bottom = tileRegion.maxY - cornerRadius
        return makeImage { x, y in
            falling(distanceFromTile(dx: left - x, dy: y - bottom))
        }
    }

    /// 블러 색의 마스크. 여백이 좁은 위쪽과 오른쪽도 창 끝에서 색이 잘려 보이지 않도록 0까지 줄인다.
    /// 위쪽은 블러처럼 상단 바 뒤까지 이어지고 화면 위 끝에서 0이 된다.
    func tintMask() -> CGImage? {
        let left = tileRegion.minX + cornerRadius
        let right = tileRegion.maxX - cornerRadius
        let top = tileRegion.minY + cornerRadius
        let bottom = tileRegion.maxY - cornerRadius
        let topMargin = tileRegion.minY
        let rightMargin = size.width - tileRegion.maxX
        return makeImage { x, y in
            falling(distanceFromTile(dx: max(left - x, x - right), dy: max(top - y, y - bottom)))
                * towardWindowEdge(y / topMargin)
                * towardWindowEdge((size.width - x) / rightMargin)
        }
    }

    /// 모서리 곡선의 중심에서 잰 거리로 타일 가장자리까지의 거리를 구한다. 등고선이 타일의 모서리를 따라 둥글게 퍼진다.
    private func distanceFromTile(dx: CGFloat, dy: CGFloat) -> CGFloat {
        let dx = max(dx, 0)
        let dy = max(dy, 0)
        return (dx * dx + dy * dy).squareRoot() - cornerRadius
    }

    /// 타일 가장자리에서 곧바로 줄어들고, 범위 끝에서는 기울기까지 0이 되어 경계가 보이지 않는다.
    private func falling(_ distance: CGFloat) -> CGFloat {
        let rest = 1 - min(1, max(0, distance / range))
        return rest * rest.squareRoot()
    }

    /// 창 끝에서 0이고 여백 안쪽에서 1인 값. 타일 밖에서 만나는 곳에 경계가 보이지 않도록 양쪽 끝의 기울기가 0이다.
    private func towardWindowEdge(_ progress: CGFloat) -> CGFloat {
        let progress = min(1, max(0, progress))
        return progress * progress * (3 - 2 * progress)
    }

    /// 값을 투명도로 담은 검은 이미지. 값이 완만하게 변하므로 1포인트에 1픽셀이면 충분하다.
    private func makeImage(value: (_ x: CGFloat, _ y: CGFloat) -> CGFloat) -> CGImage? {
        let width = Int(size.width.rounded(.up))
        let height = Int(size.height.rounded(.up))
        guard width > 0, height > 0, let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        for row in 0..<height {
            let y = (CGFloat(row) + 0.5) * size.height / CGFloat(height)
            for column in 0..<width {
                let x = (CGFloat(column) + 0.5) * size.width / CGFloat(width)
                pixels[row * context.bytesPerRow + column * 4 + 3] = UInt8(value(x, y) * 255 + 0.5)
            }
        }
        return context.makeImage()
    }
}

/// 블러 색을 깔지 않을 자리를 위로 전달한다.
struct BlurTintHoleKey: PreferenceKey {
    static var defaultValue: [Anchor<CGRect>] { [] }

    static func reduce(value: inout [Anchor<CGRect>], nextValue: () -> [Anchor<CGRect>]) {
        value.append(contentsOf: nextValue())
    }
}

extension View {
    /// 이 뷰가 놓인 자리에는 블러 색을 깔지 않는다. 유리 타일의 색과 투명도가 그대로 보이게 한다.
    func blurTintHole() -> some View {
        anchorPreference(key: BlurTintHoleKey.self, value: .bounds) { [$0] }
    }

    /// 창 뒤를 흐리고, 그 위에 타일 가장자리에서 가장 진하고 멀어질수록 투명해지는 색을 얹는다. 블러와 색은 같은 구간에서 사라진다.
    /// `contentInsets`는 창 끝에서 잰 타일 영역의 여백이다. 창이 상단 바 뒤까지 올라가 있으면 위쪽 여백에 상단 바가 들어 있다.
    func tintedBlurBackground(
        radius: CGFloat,
        range: CGFloat,
        tint: Double,
        tileCornerRadius: CGFloat,
        contentInsets: NSEdgeInsets
    ) -> some View {
        backgroundPreferenceValue(BlurTintHoleKey.self) { anchors in
            GeometryReader { proxy in
                let holes = anchors.map { proxy[$0] }
                let visible = CGRect(
                    x: contentInsets.left,
                    y: contentInsets.top,
                    width: proxy.size.width - contentInsets.left - contentInsets.right,
                    height: proxy.size.height - contentInsets.top - contentInsets.bottom
                )
                // 드롭다운으로 내용이 늘어나면 타일 아래가 비므로, 내용 전체가 아니라 실제 타일을 기준으로 삼는다.
                let tiles = holes.reduce(CGRect.null) { $0.union($1) }.intersection(visible)
                let fade = TileFade(
                    size: proxy.size,
                    tileRegion: tiles.isEmpty ? visible : tiles,
                    cornerRadius: tileCornerRadius,
                    range: range
                )
                ZStack {
                    BackdropBlur(radius: radius, fade: fade)
                    BlurTint(fade: fade, opacity: tint, holes: holes, visible: visible)
                }
            }
        }
    }
}

private struct BlurTint: View {
    let fade: TileFade
    let opacity: Double
    let holes: [CGRect]
    /// 스크롤 뷰가 보여 주는 영역.
    let visible: CGRect

    var body: some View {
        BlurTintImage(fade: fade)
            .opacity(opacity)
            .mask {
                BlurTintRegion(holes: holes, cornerRadius: fade.cornerRadius, visible: visible)
                    .fill(style: FillStyle(eoFill: true))
            }
            .allowsHitTesting(false)
    }
}

/// 사라지는 모양이 바뀔 때만 다시 그린다. 스크롤로 타일 자리만 움직일 때는 그대로 쓴다.
private struct BlurTintImage: View {
    let fade: TileFade

    var body: some View {
        if let mask = fade.tintMask() {
            Image(decorative: mask, scale: 1)
                .resizable()
                .interpolation(.low)
        }
    }
}

/// 창 전체에서 타일 자리를 뺀 영역. 스크롤로 가려진 부분은 빼지 않는다.
private struct BlurTintRegion: Shape {
    let holes: [CGRect]
    let cornerRadius: CGFloat
    let visible: CGRect

    func path(in rect: CGRect) -> Path {
        let visible = Path(visible)
        var path = Path(rect)
        for hole in holes {
            path.addPath(Path(roundedRect: hole, cornerRadius: cornerRadius, style: .continuous).intersection(visible))
        }
        return path
    }
}

/// 공개 재질은 색이 끼므로 시스템 내부 레이어(CABackdropLayer)로 흐린다.
/// 이후 macOS에서 이 레이어를 쓸 수 없으면 일반 재질로 대체한다.
final class BackdropBlurNSView: NSView {
    private let maskLayer = CALayer()
    private var backdrop: CALayer?
    private var fallback: NSVisualEffectView?

    /// 바뀔 때만 마스크를 다시 그린다.
    var fade: TileFade? {
        didSet {
            guard fade != oldValue else { return }
            updateMask()
        }
    }

    init(radius: CGFloat) {
        super.init(frame: .zero)
        wantsLayer = true
        if let backdrop = Self.makeBackdrop(radius: radius) {
            backdrop.mask = maskLayer
            layer?.addSublayer(backdrop)
            self.backdrop = backdrop
        } else {
            let fallback = NSVisualEffectView()
            fallback.material = .hudWindow
            fallback.blendingMode = .behindWindow
            fallback.state = .active
            addSubview(fallback)
            self.fallback = fallback
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("not used")
    }

    private static func makeBackdrop(radius: CGFloat) -> CALayer? {
        guard let backdropClass = NSClassFromString("CABackdropLayer") as? CALayer.Type,
              let filterClass = NSClassFromString("CAFilter") as? NSObject.Type,
              let filter = filterClass.perform(NSSelectorFromString("filterWithType:"), with: "gaussianBlur")?.takeUnretainedValue() as? NSObject else {
            return nil
        }
        filter.setValue(radius, forKey: "inputRadius")
        filter.setValue(true, forKey: "inputNormalizeEdges")
        let backdrop = backdropClass.init()
        backdrop.setValue(true, forKey: "windowServerAware")
        backdrop.filters = [filter]
        return backdrop
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdrop?.frame = bounds
        maskLayer.frame = bounds
        fallback?.frame = bounds
        CATransaction.commit()
    }

    private func updateMask() {
        guard let fade, let mask = fade.blurMask() else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        maskLayer.contents = mask
        fallback?.maskImage = NSImage(cgImage: mask, size: fade.size)
        CATransaction.commit()
    }
}
