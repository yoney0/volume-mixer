import Foundation
import Testing
@testable import VolumeMixerCore

/// 디스크에 파일을 남기지 않는 저장소.
private final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private var values: [String: Any] = [:]

    override func set(_ value: Any?, forKey key: String) {
        values[key] = value
    }

    override func object(forKey key: String) -> Any? {
        values[key]
    }

    override func string(forKey key: String) -> String? {
        values[key] as? String
    }
}

@MainActor
@Suite("패널 유리 종류")
struct PanelGlassSettingsTests {
    @Test("저장된 값이 없으면 클리어 글라스를 쓴다")
    func usesClearWhenNothingStored() {
        #expect(PanelGlassSettings(defaults: MemoryDefaults()).style == .clear)
    }

    @Test("고른 유리를 다시 실행해도 기억한다")
    func remembersChosenStyle() {
        let defaults = MemoryDefaults()
        for style in PanelGlassStyle.allCases {
            PanelGlassSettings(defaults: defaults).style = style
            #expect(PanelGlassSettings(defaults: defaults).style == style)
        }
    }

    @Test("알 수 없는 저장값이면 클리어 글라스로 돌아간다")
    func fallsBackFromUnknownValue() {
        let defaults = MemoryDefaults()
        defaults.set("없어진 유리", forKey: "panelGlassStyle")
        #expect(PanelGlassSettings(defaults: defaults).style == .standard)
    }

    @Test("메뉴는 기본, 자동, 틴트, 검정, 흰색 순서로 보인다")
    func listsStylesInOrder() {
        #expect(PanelGlassStyle.allCases.map(\.title) == ["기본", "자동", "틴트", "검정", "흰색"])
        #expect(PanelGlassStyle.allCases == [.clear, .regularAuto, .regular, .regularBlack, .regularWhite])
    }
}
