import AppKit
import SwiftUI
import VolumeMixerCore

private enum PanelMetrics {
    /// 제어 센터의 긴 타일과 같은 폭. 실제 화면에서 잰 값이다.
    static let width: CGFloat = 292
    static let tileCornerRadius: CGFloat = 24
    static let tileSpacing: CGFloat = 8
    static let tilePadding: CGFloat = 12
    /// 어떤 배경에서도 글자가 읽히도록 타일에 까는 틴트의 세기. 흰 글자에는 검은 틴트, 검은 글자에는 흰 틴트를 쓴다.
    static let tileTint: Double = 0.30
    /// 검정 유리에 까는 틴트의 세기. 뒤 배경이 거의 비치지 않는다.
    static let blackTileTint: Double = 0.72
    static let secondaryTextOpacity: Double = 0.82
    /// 뒤 배경이 알아볼 수 있을 만큼만 흐리게 한다. 가장자리로 갈수록 0까지 줄어든다.
    static let blurRadius: CGFloat = 1.2
    /// 왼쪽과 아래쪽에서 블러가 타일 밖으로 번지는 범위. 타일 가장자리에서 줄기 시작해 이만큼 떨어진 곳에서 블러와 색이 모두 0이 된다.
    static let blurRange: CGFloat = 94
    /// 블러에 얹는 색의 최대 불투명도. 타일 가장자리에서 이 값으로 시작해 멀어질수록 0이 된다. 타일 틴트보다 연하게 둔다.
    static let blurTint: Double = 0.10
    static let maximumScrollHeight: CGFloat = 600
    /// 패널이 열려 있는 동안 유리 종류나 화면 모드가 바뀔 때 이전 모습에서 새 모습으로 넘어가는 시간.
    static let lookFadeDuration: TimeInterval = 0.35
}

/// 패널에 보이는 유리와 색 모드. 유리 종류가 달라도 보이는 모습이 같으면 같은 값이다.
private struct PanelLook: Equatable {
    var usesClearGlass: Bool
    /// 글자와 막대, 버튼, 타일 틴트가 따르는 색 모드.
    var colorScheme: ColorScheme
    var tint = PanelMetrics.tileTint

    var glass: Glass {
        usesClearGlass ? .clear : .regular
    }
}

private extension PanelGlassStyle {
    /// 흰 유리에서는 밝은 모드의 검은 글자를 쓰고, 자동은 시스템 화면 모드를 따른다.
    func look(system: ColorScheme) -> PanelLook {
        switch self {
        case .clear: PanelLook(usesClearGlass: true, colorScheme: .dark)
        case .regular: PanelLook(usesClearGlass: false, colorScheme: .dark)
        case .regularBlack: PanelLook(usesClearGlass: false, colorScheme: .dark, tint: PanelMetrics.blackTileTint)
        case .regularWhite: PanelLook(usesClearGlass: false, colorScheme: .light)
        case .regularAuto: (system == .dark ? PanelGlassStyle.regularBlack : .regularWhite).look(system: system)
        }
    }
}

/// 타일 뒤에 까는 유리 한 장. 번호가 바뀌면 이전 유리가 사라지는 동안 새 유리가 나타난다.
private struct TileGlass: Identifiable, Equatable {
    var id: Int
    var look: PanelLook
}

private extension EnvironmentValues {
    @Entry var tileGlass = TileGlass(id: 0, look: PanelGlassStyle.standard.look(system: .dark))
}

/// 상단 바 패널. 바깥 박스 없이 뒤 배경을 흐리고, 그 위에 시스템 볼륨, 앱, 출력, 입력 유리 타일을 놓는다.
struct MixerPanelView: View {
    /// 타일과 창 끝 사이의 여백. 위쪽은 상단 바 아래 끝과 타일 사이의 간격이고, 왼쪽과 아래쪽은 블러가 타일보다 넓게 번져 사라지는 자리다.
    static let contentInsets = NSEdgeInsets(top: 8, left: PanelMetrics.blurRange, bottom: PanelMetrics.blurRange, right: 10)

    let devices: AudioDeviceController
    let mixer: AppVolumeController
    let presentation: PanelPresentation
    let glass: PanelGlassSettings

    /// 시스템 화면 모드. 이 뷰 안쪽은 유리 종류에 맞춘 모드로 바꿔 쓴다.
    @Environment(\.colorScheme) private var systemColorScheme
    /// 화면에 보이는 모습. 패널이 열려 있는 동안 바뀌면 페이드로 넘어간다.
    @State private var shownLook: PanelLook?
    /// 타일 유리의 번호. 유리 종류와 색 모드가 함께 바뀔 때 늘려, 이전 유리와 새 유리를 겹쳐 페이드한다.
    @State private var glassID = 0

    /// 고른 유리 종류와 시스템 화면 모드에 맞는 모습.
    private var targetLook: PanelLook {
        glass.style.look(system: systemColorScheme)
    }

    private var look: PanelLook {
        shownLook ?? targetLook
    }

    private var textColor: Color {
        look.colorScheme == .dark ? .white : .black
    }

    /// 창은 상단 바 뒤까지 올라가므로 위쪽 여백에 상단 바 높이를 더한다.
    private var windowInsets: NSEdgeInsets {
        let insets = Self.contentInsets
        return NSEdgeInsets(top: insets.top + presentation.menuBarHeight, left: insets.left, bottom: insets.bottom, right: insets.right)
    }

    var body: some View {
        GlassDropdownScrollView(
            maximumHeight: PanelMetrics.maximumScrollHeight,
            maximumOpenHeight: presentation.availableHeight - Self.contentInsets.top
        ) {
            VStack(spacing: PanelMetrics.tileSpacing) {
                if mixer.permission == .denied {
                    PermissionNotice()
                }
                if let controls = devices.systemOutput {
                    SystemVolumeTile(controls: controls, devices: devices)
                }
                AppTile(mixer: mixer)
                // 위쪽 타일의 드롭다운 목록이 아래쪽 타일을 덮도록 순서를 준다.
                DeviceTile(title: "출력", symbol: "hifispeaker.fill", scope: .output, emptyMessage: "출력 장치가 없습니다", devices: devices)
                    .zIndex(2)
                DeviceTile(title: "입력", symbol: "mic.fill", scope: .input, emptyMessage: "입력 장치가 없습니다", devices: devices)
                    .zIndex(1)
            }
        }
        .frame(width: PanelMetrics.width)
        .foregroundStyle(textColor, textColor.opacity(PanelMetrics.secondaryTextOpacity))
        .padding(.top, windowInsets.top)
        .padding(.leading, windowInsets.left)
        .padding(.bottom, windowInsets.bottom)
        .padding(.trailing, windowInsets.right)
        .tintedBlurBackground(
            radius: PanelMetrics.blurRadius,
            range: PanelMetrics.blurRange,
            tint: PanelMetrics.blurTint,
            tileCornerRadius: PanelMetrics.tileCornerRadius,
            contentInsets: windowInsets
        )
        .opacity(presentation.opacity)
        .environment(\.tileGlass, TileGlass(id: glassID, look: look))
        // 글자색에 맞춰 막대와 버튼도 같은 모드의 색을 쓴다.
        .environment(\.colorScheme, look.colorScheme)
        .onChange(of: targetLook, initial: true) { _, newLook in
            fade(to: newLook)
        }
    }

    private func fade(to newLook: PanelLook) {
        // 닫혀 있을 때는 바로 바꿔, 열 때 이전 모습이 비치지 않게 한다.
        guard let current = shownLook, presentation.opacity > 0 else {
            shownLook = newLook
            return
        }
        withAnimation(.easeInOut(duration: PanelMetrics.lookFadeDuration)) {
            // 유리 종류와 색 모드가 함께 바뀌면 유리 한 장으로는 밝기가 페이드 없이 한 번에 바뀐다.
            // 이때는 새 유리를 따로 깔아 이전 유리와 겹쳐 페이드한다.
            if current.usesClearGlass != newLook.usesClearGlass, current.colorScheme != newLook.colorScheme {
                glassID += 1
            }
            shownLook = newLook
        }
    }
}

// MARK: - 타일

/// 블러 위의 유리 구역. 유리 종류는 상단 바 아이콘의 우클릭 메뉴에서 고른다.
private struct Tile<Content: View>: View {
    @ViewBuilder let content: Content

    @Environment(\.tileGlass) private var glass

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: PanelMetrics.tileCornerRadius, style: .continuous)
    }

    var body: some View {
        content
            .padding(PanelMetrics.tilePadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                ZStack {
                    // 틴트를 유리 안에 넣어 유리 가장자리의 빛이 틴트에 덮이지 않게 한다.
                    ForEach([glass]) { layer in
                        shape.fill((layer.look.colorScheme == .dark ? Color.black : Color.white).opacity(layer.look.tint))
                            .glassEffect(layer.look.glass, in: shape)
                            .environment(\.colorScheme, layer.look.colorScheme)
                            .transition(.opacity)
                    }
                }
            }
            .blurTintHole()
    }
}

private struct TileHeader: View {
    let symbol: String
    let title: String
    var level: Float?

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 16)
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            if let level {
                PercentText(level: level)
            }
        }
    }
}

private struct PercentText: View {
    let level: Float

    var body: some View {
        Text(level, format: .percent.precision(.fractionLength(0)))
            .font(.system(size: 12, weight: .medium).monospacedDigit())
            .foregroundStyle(.secondary)
    }
}

private struct PermissionNotice: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("앱별 볼륨을 조절하려면 시스템 오디오 녹음 권한이 필요합니다.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Button("시스템 설정 열기") {
                NSWorkspace.shared.open(AudioCapturePermission.settingsURL)
            }
            .controlSize(.small)
        }
        .padding(PanelMetrics.tilePadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: PanelMetrics.tileCornerRadius, style: .continuous))
        .blurTintHole()
    }
}

// MARK: - 시스템 볼륨

/// macOS 볼륨 키와 같은 값을 조절한다. 볼륨이 없는 출력 장치에서도 동작한다.
private struct SystemVolumeTile: View {
    let controls: AudioDevice.Controls
    let devices: AudioDeviceController

    var body: some View {
        Tile {
            VStack(alignment: .leading, spacing: 8) {
                TileHeader(symbol: "speaker.wave.3.fill", title: "시스템 볼륨", level: controls.volume)
                VolumeRow(
                    name: "시스템",
                    level: Binding(
                        get: { controls.volume ?? 0 },
                        set: { devices.setSystemVolume($0) }
                    ),
                    isMuted: controls.isMuted ?? false,
                    setMuted: { devices.setSystemMuted($0) },
                    canSetVolume: controls.canSetVolume,
                    canSetMute: controls.canSetMute
                )
            }
        }
    }
}

// MARK: - 앱

private struct AppTile: View {
    let mixer: AppVolumeController

    var body: some View {
        Tile {
            VStack(alignment: .leading, spacing: 10) {
                TileHeader(symbol: "app.badge.fill", title: "앱")
                if mixer.apps.isEmpty {
                    Text("소리를 내는 앱이 없습니다")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(mixer.apps) { app in
                        AppRow(app: app, mixer: mixer)
                    }
                }
            }
        }
    }
}

private struct AppRow: View {
    let app: AudioApp
    let mixer: AppVolumeController

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            AppIconView(bundleURL: app.bundleURL)
                .frame(width: 34, height: 34)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(app.name)
                        .font(.system(size: 12))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let message = app.status.displayMessage {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(app.status.isFailure ? .orange : .secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    PercentButton(level: app.volume.level, isCustom: !app.volume.isUnity) {
                        mixer.reset(app.id)
                    }
                }
                GlassSlider(
                    value: Binding(
                        get: { app.volume.level },
                        set: { mixer.setVolume($0, for: app.id) }
                    ),
                    label: "\(app.name) 음량",
                    isEnabled: app.status.canAdjustVolume
                )
            }

            RoundMuteButton(name: app.name, isMuted: app.volume.isMuted, isEnabled: app.status.canAdjustVolume) {
                mixer.setMuted(!app.volume.isMuted, for: app.id)
            }
        }
    }
}

private extension AppAudioStatus {
    var isFailure: Bool {
        if case .failed = self { return true }
        return false
    }

    /// 가상 장치를 거치지 않고 다른 장치로 직접 출력하는 앱은 음량도 음소거도 바꿀 수 없다.
    var canAdjustVolume: Bool {
        self != .failed(.unsupportedOutput)
    }

    /// 사용자에게 알릴 내용이 있을 때만 값이 있다. 조절할 수 없는 앱은 문구 없이 막대를 비활성화해 보여 준다.
    var displayMessage: String? {
        switch self {
        case .failed(.permissionDenied): "권한 필요"
        case .failed(.noOutputDevice): "출력 장치 없음"
        case .failed(.unsupportedOutput): nil
        case .failed: "적용 실패"
        case .starting: "준비 중"
        case .passthrough, .active, .waitingForApp: nil
        }
    }
}

/// 현재 음량을 표시한다. 조절한 앱은 눌러서 100%로 되돌릴 수 있다.
private struct PercentButton: View {
    let level: Float
    let isCustom: Bool
    let reset: () -> Void

    var body: some View {
        Button(action: reset) {
            PercentText(level: level)
        }
        .buttonStyle(.plain)
        .disabled(!isCustom)
        .help(isCustom ? "100%로 되돌리기" : "")
        .accessibilityLabel(isCustom ? "100%로 되돌리기" : "음량")
    }
}

private struct AppIconView: View {
    let bundleURL: URL?

    var body: some View {
        if let bundleURL {
            Image(nsImage: NSWorkspace.shared.icon(forFile: bundleURL.path))
                .resizable()
                .accessibilityHidden(true)
        } else {
            Image(systemName: "app.dashed")
                .resizable()
                .scaledToFit()
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
    }
}

// MARK: - 볼륨 조절

/// 캡슐 막대와 원형 음소거 버튼.
private struct VolumeRow: View {
    let name: String
    @Binding var level: Float
    let isMuted: Bool
    let setMuted: (Bool) -> Void
    var canSetVolume = true
    var canSetMute = true

    var body: some View {
        HStack(spacing: 8) {
            GlassSlider(value: $level, label: "\(name) 음량", isEnabled: canSetVolume)
            RoundMuteButton(name: name, isMuted: isMuted, isEnabled: canSetMute) {
                setMuted(!isMuted)
            }
        }
    }
}

// MARK: - 장치

/// 드롭다운으로 장치를 고르고, 고른 장치의 볼륨과 음소거만 보여 준다.
private struct DeviceTile: View {
    let title: String
    let symbol: String
    let scope: AudioScope
    let emptyMessage: String
    let devices: AudioDeviceController

    private var list: [AudioDevice] {
        scope == .output ? devices.outputDevices : devices.inputDevices
    }

    private var defaultID: AudioDevice.ID {
        scope == .output ? devices.defaultOutputID : devices.defaultInputID
    }

    private var selected: AudioDevice? {
        list.first { $0.id == defaultID }
    }

    private var controls: AudioDevice.Controls? {
        selected?.controls(for: scope)
    }

    /// 조절할 수 있는 볼륨이 있을 때만 값이 있다.
    private var volume: Float? {
        controls?.canSetVolume == true ? controls?.volume : nil
    }

    private var selection: Binding<AudioDevice.ID> {
        Binding(
            get: { defaultID },
            set: { id in
                // 같은 장치를 다시 고르면 기본 출력이 실제 장치로 갔다가 되돌아오며 소리가 끊길 수 있다.
                guard id != defaultID, let device = list.first(where: { $0.id == id }) else { return }
                devices.setDefaultDevice(device, scope: scope)
            }
        )
    }

    var body: some View {
        Tile {
            VStack(alignment: .leading, spacing: 8) {
                TileHeader(symbol: symbol, title: title, level: volume)
                if list.isEmpty {
                    Text(emptyMessage)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    GlassDropdown(
                        label: "\(title) 장치",
                        placeholder: "선택된 장치 없음",
                        options: list.map { .init(id: $0.id, title: $0.name) },
                        selection: selection
                    )

                    if let selected {
                        selectedDeviceControls(selected)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func selectedDeviceControls(_ device: AudioDevice) -> some View {
        if volume != nil {
            VolumeRow(
                name: device.name,
                level: Binding(
                    get: { volume ?? 0 },
                    set: { devices.setVolume($0, device: device, scope: scope) }
                ),
                isMuted: controls?.isMuted ?? false,
                setMuted: { devices.setMuted($0, device: device, scope: scope) },
                canSetMute: controls?.canSetMute ?? false
            )
        } else {
            Text(noVolumeMessage(device))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func noVolumeMessage(_ device: AudioDevice) -> String {
        if scope == .output, devices.systemOutput != nil {
            return "이 장치의 볼륨은 시스템 볼륨으로 조절합니다"
        }
        return device.isAggregate ? "이 장치는 볼륨을 직접 조절할 수 없습니다" : "하드웨어 볼륨을 지원하지 않습니다"
    }
}
