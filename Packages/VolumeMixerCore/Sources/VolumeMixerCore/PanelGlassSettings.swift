import Foundation
import Observation

/// 패널 타일의 유리 종류. 메뉴에는 선언한 순서대로 표시한다.
public enum PanelGlassStyle: String, CaseIterable, Sendable {
    /// 뒤가 비치는 투명한 클리어 유리.
    case clear
    /// 시스템 화면 모드를 따르는 레귤러 유리. 라이트 모드에서는 흰색, 다크 모드에서는 검정이다.
    case regularAuto
    /// 뒤 배경이 비치는, 검은 틴트를 연하게 깐 레귤러 유리. 글자는 흰색이다.
    case regular
    /// 검은색을 진하게 깐 레귤러 유리. 글자는 흰색이다.
    case regularBlack
    /// 밝은 레귤러 유리. 글자는 검은색이다.
    case regularWhite

    public static let standard = PanelGlassStyle.clear

    /// 메뉴에 표시하는 이름.
    public var title: String {
        switch self {
        case .clear: "기본"
        case .regularAuto: "자동"
        case .regular: "틴트"
        case .regularBlack: "검정"
        case .regularWhite: "흰색"
        }
    }
}

/// 고른 유리 종류를 기억한다. 저장된 값이 없거나 알 수 없는 값이면 기본 유리를 쓴다.
@MainActor
@Observable
public final class PanelGlassSettings {
    private static let storageKey = "panelGlassStyle"

    @ObservationIgnored private let defaults: UserDefaults

    public var style: PanelGlassStyle {
        didSet {
            defaults.set(style.rawValue, forKey: Self.storageKey)
        }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        style = defaults.string(forKey: Self.storageKey).flatMap(PanelGlassStyle.init(rawValue:)) ?? .standard
    }
}
