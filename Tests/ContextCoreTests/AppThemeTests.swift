import AppKit
import Foundation
import Testing
@testable import ContextCore
@testable import ContextTranscript

@MainActor struct AppThemeTests {
    private func defaults() -> UserDefaults {
        let name = "AppThemeTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private func luminance(_ color: NSColor) throws -> Double {
        let rgb = try #require(color.usingColorSpace(.sRGB))
        return 0.2126 * Double(rgb.redComponent) + 0.7152 * Double(rgb.greenComponent) + 0.0722 * Double(rgb.blueComponent)
    }

    @Test func missingOrInvalidPreferenceDefaultsToSwissZinc() {
        let store = defaults()
        #expect(AppTheme.allCases == [.swissZinc, .nordicMist, .midnightSlate])
        #expect(AppThemeStore(defaults: store).theme == .swissZinc)
        store.set("unknown-theme", forKey: AppThemeStore.preferenceKey)
        #expect(AppThemeStore(defaults: store).theme == .swissZinc)
    }

    @Test func setAndCyclePersistWithoutMutatingSharedSnapshot() {
        let store = defaults()
        let before = AppThemeStore.current
        let themes = AppThemeStore(defaults: store)
        var changes: [AppTheme] = []
        themes.onThemeChange = { changes.append($0) }

        themes.set(.nordicMist)
        #expect(themes.theme == .nordicMist)
        #expect(AppThemeStore(defaults: store).theme == .nordicMist)
        #expect(AppThemeStore.current == before)

        themes.cycle()
        #expect(themes.theme == .midnightSlate && themes.theme.isDark)
        themes.cycle()
        #expect(themes.theme == .swissZinc && !themes.theme.isDark)
        #expect(changes == [.nordicMist, .midnightSlate, .swissZinc])
    }

    @Test func paletteTokensKeepIdentityAndContrastPerTheme() throws {
        for theme in AppTheme.allCases {
            let p1 = DeskThemeNS.palette(for: theme)
            let p2 = DeskThemeNS.palette(for: theme)
            #expect(p1.muted === p2.muted)
            #expect(p1.accent === p2.accent)
            let bgLum = try luminance(p1.canvas)
            let inkLum = try luminance(p1.ink)
            if theme.isDark {
                #expect(bgLum < 0.1)
                #expect(inkLum > 0.85)
            } else {
                #expect(bgLum > 0.9)
                #expect(inkLum < 0.15)
            }
            #expect(theme.previewSwatches.count == 3)
        }
        #expect(DeskThemeNS.palette(for: .swissZinc).outgoingBubble !== DeskThemeNS.palette(for: .nordicMist).outgoingBubble)
        #expect(DeskThemeNS.palette(for: .nordicMist).canvas !== DeskThemeNS.palette(for: .midnightSlate).canvas)
    }

    @Test func transcriptScrollViewInvalidatesAndRerendersOnThemeSwitch() throws {
        let original = AppThemeStore.shared.theme
        defer { AppThemeStore.shared.set(original) }

        AppThemeStore.shared.set(.swissZinc)
        let view = TranscriptScrollView()
        view.frame = NSRect(x: 0, y: 0, width: 760, height: 600)
        let items = [
            TranscriptItem(id: "u1", kind: "user", text: "Привет"),
            TranscriptItem(id: "a1", kind: "assistant", text: "Проверь [ссылку](https://example.com) и `код`"),
        ]
        view.update(items: items, conversationID: "theme-test", followOutput: false)
        let initialGeneration = view.renderCache.styleGeneration
        let initialRenders = view.renderCount
        let initialStorage = try #require(view.transcript.textStorage)
        let initialLinkIndex = (initialStorage.string as NSString).range(of: "ссылку").location
        #expect(initialLinkIndex != NSNotFound)
        let zincLinkColor = initialStorage.attribute(.foregroundColor, at: initialLinkIndex, effectiveRange: nil) as? NSColor
        #expect(zincLinkColor == DeskThemeNS.palette(for: .swissZinc).accentDeep)

        // Switching between two light themes does not change NSAppearance, so theme tracking must still invalidate and re-render.
        AppThemeStore.shared.set(.nordicMist)
        view.theme = .nordicMist
        #expect(view.renderCache.styleGeneration == initialGeneration + 1)
        view.update(items: items, conversationID: "theme-test", followOutput: false)
        #expect(view.renderCount > initialRenders)
        let mistStorage = try #require(view.transcript.textStorage)
        let mistLinkIndex = (mistStorage.string as NSString).range(of: "ссылку").location
        let mistLinkColor = mistStorage.attribute(.foregroundColor, at: mistLinkIndex, effectiveRange: nil) as? NSColor
        #expect(mistLinkColor == DeskThemeNS.palette(for: .nordicMist).accentDeep)

        // Switching from light to dark theme updates colours again.
        AppThemeStore.shared.set(.midnightSlate)
        view.theme = .midnightSlate
        #expect(view.renderCache.styleGeneration == initialGeneration + 2)
        view.update(items: items, conversationID: "theme-test", followOutput: false)
        let darkStorage = try #require(view.transcript.textStorage)
        let darkLinkIndex = (darkStorage.string as NSString).range(of: "ссылку").location
        let darkLinkColor = darkStorage.attribute(.foregroundColor, at: darkLinkIndex, effectiveRange: nil) as? NSColor
        #expect(darkLinkColor == DeskThemeNS.palette(for: .midnightSlate).accentDeep)
        let darkBodyIndex = (darkStorage.string as NSString).range(of: "Проверь").location
        #expect(darkBodyIndex != NSNotFound)
        let darkBodyColor = darkStorage.attribute(.foregroundColor, at: darkBodyIndex, effectiveRange: nil) as? NSColor
        #expect(darkBodyColor == DeskThemeNS.palette(for: .midnightSlate).ink)
    }

    @Test func sharedThemeSwitchPostsNotificationOnlyOnChange() {
        let original = AppThemeStore.shared.theme
        defer { AppThemeStore.shared.set(original) }

        AppThemeStore.shared.set(.swissZinc)
        var count = 0
        let token = NotificationCenter.default.addObserver(forName: AppThemeStore.didChangeNotification, object: AppThemeStore.shared, queue: nil) { _ in
            count += 1
        }
        defer { NotificationCenter.default.removeObserver(token) }

        AppThemeStore.shared.set(.swissZinc)
        #expect(count == 0)
        AppThemeStore.shared.set(.nordicMist)
        #expect(count == 1)
        AppThemeStore.shared.set(.midnightSlate)
        #expect(count == 2)
    }

    @Test func bundleAccentAssetProvidesCurrentLightAndDarkColors() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let url = root.appendingPathComponent("Assets/Accent.xcassets/AccentColor.colorset/Contents.json")
        let data = try Data(contentsOf: url)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let colors = try #require(json["colors"] as? [[String: Any]])
        #expect(colors.count >= 2)
        for entry in colors {
            let color = try #require(entry["color"] as? [String: Any])
            let components = try #require(color["components"] as? [String: String])
            // Must not regress to the legacy Sage moss green (#5C7A4F).
            let hex = "\(components["red"] ?? ""):\(components["green"] ?? ""):\(components["blue"] ?? "")".uppercased()
            #expect(hex != "0X5C:0X7A:0X4F")
        }
    }
}
