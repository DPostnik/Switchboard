import AppKit
import Foundation
import Testing
@testable import AppCore
@testable import AppTranscript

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
        #expect(AppTheme.allCases == [.swissZinc, .nordicMist, .duskPaper, .midnightSlate, .forestDusk, .oneDarkPro])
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
        #expect(themes.theme == .duskPaper && !themes.theme.isDark)
        for dark in [AppTheme.midnightSlate, .forestDusk, .oneDarkPro] {
            themes.cycle()
            #expect(themes.theme == dark && dark.isDark)
        }
        themes.cycle()
        #expect(themes.theme == .swissZinc && !themes.theme.isDark)
        #expect(changes == [.nordicMist, .duskPaper, .midnightSlate, .forestDusk, .oneDarkPro, .swissZinc])
    }

    @Test func paletteTokensKeepIdentityAndContrastPerTheme() throws {
        for theme in AppTheme.allCases {
            let p1 = AppThemeNS.palette(for: theme)
            let p2 = AppThemeNS.palette(for: theme)
            #expect(p1.muted === p2.muted)
            #expect(p1.accent === p2.accent)
            let bgLum = try luminance(p1.canvas)
            let inkLum = try luminance(p1.ink)
            if theme.isDark {
                #expect(bgLum < 0.25)
                #expect(inkLum > 0.75)
            } else {
                #expect(bgLum > (theme == .duskPaper ? 0.7 : 0.9))
                #expect(inkLum < 0.15)
            }
            #expect(theme.previewSwatches.count == 3)
        }
        #expect(AppThemeNS.palette(for: .swissZinc).outgoingBubble !== AppThemeNS.palette(for: .nordicMist).outgoingBubble)
        #expect(AppThemeNS.palette(for: .nordicMist).canvas !== AppThemeNS.palette(for: .midnightSlate).canvas)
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
        #expect(zincLinkColor == AppThemeNS.palette(for: .swissZinc).accentDeep)

        // Switching between two light themes does not change NSAppearance, so theme tracking must still invalidate and re-render.
        AppThemeStore.shared.set(.nordicMist)
        view.theme = .nordicMist
        #expect(view.renderCache.styleGeneration == initialGeneration + 1)
        view.update(items: items, conversationID: "theme-test", followOutput: false)
        #expect(view.renderCount > initialRenders)
        let mistStorage = try #require(view.transcript.textStorage)
        let mistLinkIndex = (mistStorage.string as NSString).range(of: "ссылку").location
        let mistLinkColor = mistStorage.attribute(.foregroundColor, at: mistLinkIndex, effectiveRange: nil) as? NSColor
        #expect(mistLinkColor == AppThemeNS.palette(for: .nordicMist).accentDeep)

        // Switching from light to dark theme updates colours again.
        AppThemeStore.shared.set(.midnightSlate)
        view.theme = .midnightSlate
        #expect(view.renderCache.styleGeneration == initialGeneration + 2)
        view.update(items: items, conversationID: "theme-test", followOutput: false)
        let darkStorage = try #require(view.transcript.textStorage)
        let darkLinkIndex = (darkStorage.string as NSString).range(of: "ссылку").location
        let darkLinkColor = darkStorage.attribute(.foregroundColor, at: darkLinkIndex, effectiveRange: nil) as? NSColor
        #expect(darkLinkColor == AppThemeNS.palette(for: .midnightSlate).accentDeep)
        let darkBodyIndex = (darkStorage.string as NSString).range(of: "Проверь").location
        #expect(darkBodyIndex != NSNotFound)
        let darkBodyColor = darkStorage.attribute(.foregroundColor, at: darkBodyIndex, effectiveRange: nil) as? NSColor
        #expect(darkBodyColor == AppThemeNS.palette(for: .midnightSlate).ink)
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

    private func sRGBComponents(_ color: NSColor) throws -> (r: Double, g: Double, b: Double, a: Double) {
        let rgb = try #require(color.usingColorSpace(.sRGB))
        return (Double(rgb.redComponent), Double(rgb.greenComponent), Double(rgb.blueComponent), Double(rgb.alphaComponent))
    }

    private func composite(_ fg: NSColor, over bg: NSColor) throws -> (r: Double, g: Double, b: Double) {
        let f = try sRGBComponents(fg)
        let b = try sRGBComponents(bg)
        let a = f.a
        return (f.r * a + b.r * (1 - a), f.g * a + b.g * (1 - a), f.b * a + b.b * (1 - a))
    }

    private func linearize(_ channel: Double) -> Double {
        channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
    }

    private func delinearize(_ linear: Double) -> Double {
        let clamped = max(0, min(1, linear))
        return clamped <= 0.0031308 ? 12.92 * clamped : 1.055 * pow(clamped, 1 / 2.4) - 0.055
    }

    private func relativeLuminance(_ rgb: (r: Double, g: Double, b: Double)) -> Double {
        0.2126 * linearize(rgb.r) + 0.7152 * linearize(rgb.g) + 0.0722 * linearize(rgb.b)
    }

    private func contrastRatio(_ fg: (r: Double, g: Double, b: Double), _ bg: (r: Double, g: Double, b: Double)) -> Double {
        let l1 = relativeLuminance(fg), l2 = relativeLuminance(bg)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    private func contrastRatio(_ fg: NSColor, on bg: NSColor) throws -> Double {
        let bgRGB = try composite(bg, over: .black)
        let fgRGB = try composite(fg, over: bg)
        return contrastRatio(fgRGB, bgRGB)
    }

    private enum ColorVisionDeficiency: CaseIterable {
        case protanopia, deuteranopia, tritanopia

        /// Machado (2009) severity-1.0 linear RGB simulation matrices.
        var matrix: ((Double, Double, Double), (Double, Double, Double), (Double, Double, Double)) {
            switch self {
            case .protanopia:
                ((0.152286, 1.052583, -0.204868), (0.114503, 0.786281, 0.099216), (-0.003882, -0.048116, 1.051998))
            case .deuteranopia:
                ((0.367322, 0.860646, -0.227968), (0.280085, 0.672501, 0.047413), (-0.011820, 0.042940, 0.968881))
            case .tritanopia:
                ((1.255528, -0.076749, -0.178779), (-0.078411, 0.930809, 0.147602), (0.004733, 0.691367, 0.303900))
            }
        }
    }

    private func simulate(_ rgb: (r: Double, g: Double, b: Double), cvd: ColorVisionDeficiency) -> (r: Double, g: Double, b: Double) {
        let r = linearize(rgb.r), g = linearize(rgb.g), b = linearize(rgb.b)
        let (m0, m1, m2) = cvd.matrix
        return (
            delinearize(m0.0 * r + m0.1 * g + m0.2 * b),
            delinearize(m1.0 * r + m1.1 * g + m1.2 * b),
            delinearize(m2.0 * r + m2.1 * g + m2.2 * b)
        )
    }

    @Test func paletteMeetsWCAGContrastAcrossAllThemesAndModes() throws {
        for theme in AppTheme.allCases {
            for highContrast in [false, true] {
                let p = AppThemeNS.palette(for: theme, increasedContrast: highContrast)
                let label = "\(theme.rawValue)(hc=\(highContrast))"

                // Text contrast: WCAG AA >= 4.5:1
                let textPairs: [(String, NSColor, NSColor)] = [
                    ("ink/canvas", p.ink, p.canvas),
                    ("ink/surface", p.ink, p.surface),
                    ("ink/sidebar", p.ink, p.sidebar),
                    ("ink/selection", p.ink, p.selection),
                    ("ink/subtle", p.ink, p.subtle),
                    ("ink/outgoingBubble", p.ink, p.outgoingBubble),
                    ("inkSoft/canvas", p.inkSoft, p.canvas),
                    ("inkSoft/surface", p.inkSoft, p.surface),
                    ("inkSoft/sidebar", p.inkSoft, p.sidebar),
                    ("inkSoft/selection", p.inkSoft, p.selection),
                    ("muted/canvas", p.muted, p.canvas),
                    ("muted/surface", p.muted, p.surface),
                    ("muted/sidebar", p.muted, p.sidebar),
                    ("muted/subtle", p.muted, p.subtle),
                    ("muted/selection", p.muted, p.selection),
                    ("accentDeep/canvas", p.accentDeep, p.canvas),
                    ("accentDeep/surface", p.accentDeep, p.surface),
                    ("accentDeep/sidebar", p.accentDeep, p.sidebar),
                    ("accentDeep/selection", p.accentDeep, p.selection),
                    ("primaryActionForeground/primaryAction", p.primaryActionForeground, p.primaryAction),
                    ("attentionBadgeText/attention", p.attentionBadgeText, p.attention),
                    ("problem/canvas", p.problem, p.canvas),
                    ("problem/surface", p.problem, p.surface),
                    ("problem/sidebar", p.problem, p.sidebar),
                    ("diffAddText/canvas", p.diffAddText, p.canvas),
                    ("diffDelText/canvas", p.diffDelText, p.canvas),
                    ("syntaxKeyword/code", p.syntaxKeyword, p.code),
                    ("syntaxType/code", p.syntaxType, p.code),
                    ("syntaxComment/code", p.syntaxComment, p.code),
                    ("syntaxString/code", p.syntaxString, p.code),
                    ("syntaxNumber/code", p.syntaxNumber, p.code),
                    ("syntaxVariable/code", p.syntaxVariable, p.code),
                    ("syntaxAttribute/code", p.syntaxAttribute, p.code),
                ]
                for (name, fg, bg) in textPairs {
                    let ratio = try contrastRatio(fg, on: bg)
                    #expect(ratio >= 4.5, "\(label) \(name) contrast \(ratio) < 4.5")
                }

                // Composited wash surfaces: >= 4.5:1
                let accentWashBG = try composite(p.accentWash, over: p.canvas)
                #expect(contrastRatio(try composite(p.accentDeep, over: p.canvas), accentWashBG) >= 4.5, "\(label) accentDeep/accentWash")
                let attentionWashBG = try composite(p.attentionWash, over: p.canvas)
                #expect(contrastRatio(try composite(p.attentionInk, over: p.canvas), attentionWashBG) >= 4.5, "\(label) attentionInk/attentionWash")
                let problemWashBG = try composite(p.problemWash, over: p.canvas)
                #expect(contrastRatio(try composite(p.problemInk, over: p.canvas), problemWashBG) >= 4.5, "\(label) problemInk/problemWash")

                // UI indicators & icons: WCAG >= 3.0:1
                let uiPairs: [(String, NSColor, NSColor)] = [
                    ("positive/sidebar", p.positive, p.sidebar),
                    ("positive/selection", p.positive, p.selection),
                    ("unread/sidebar", p.unread, p.sidebar),
                    ("unread/selection", p.unread, p.selection),
                    ("attention/sidebar", p.attention, p.sidebar),
                    ("attention/selection", p.attention, p.selection),
                    ("problem/selection", p.problem, p.selection),
                    ("browser/sidebar", p.browser, p.sidebar),
                    ("browser/selection", p.browser, p.selection),
                    ("merged/sidebar", p.merged, p.sidebar),
                ]
                for (name, fg, bg) in uiPairs {
                    let ratio = try contrastRatio(fg, on: bg)
                    #expect(ratio >= 3.0, "\(label) \(name) contrast \(ratio) < 3.0")
                }

                // Activity spinner must stay crisp and clearly visible on sidebar and selection in every theme.
                for (surfaceName, bg) in [("canvas", p.canvas), ("sidebar", p.sidebar), ("selection", p.selection)] {
                    let ratio = try contrastRatio(p.spinner, on: bg)
                    #expect(ratio >= 6.0, "\(label) spinner/\(surfaceName) contrast \(ratio) < 6.0")
                }
            }
        }
    }

    @Test func increasedContrastBoostsTextAndBordersAndAppearance() throws {
        for theme in AppTheme.allCases {
            let normal = AppThemeNS.palette(for: theme, increasedContrast: false)
            let hc = AppThemeNS.palette(for: theme, increasedContrast: true)
            #expect(try contrastRatio(hc.muted, on: hc.canvas) >= 7.0)
            #expect(try contrastRatio(hc.muted, on: hc.canvas) > contrastRatio(normal.muted, on: normal.canvas))
            #expect(try contrastRatio(hc.borderStrong, on: hc.canvas) > contrastRatio(normal.borderStrong, on: normal.canvas))
            let appearance = try #require(theme.nsAppearance(increasedContrast: true))
            let expectedBase: NSAppearance.Name = theme.isDark ? .darkAqua : .aqua
            #expect(appearance.bestMatch(from: [.darkAqua, .aqua]) == expectedBase)
        }
    }

    @Test func statusIndicatorsAndSpinnerRemainLegibleUnderColorVisionDeficiency() throws {
        for theme in AppTheme.allCases {
            let p = AppThemeNS.palette(for: theme)
            let sidebar = try composite(p.sidebar, over: .black)
            let selection = try composite(p.selection, over: .black)
            let tokens: [(String, NSColor)] = [
                ("spinner", p.spinner),
                ("attention", p.attention),
                ("unread", p.unread),
                ("problem", p.problem),
                ("browser", p.browser),
            ]
            for cvd in ColorVisionDeficiency.allCases {
                let simSidebar = simulate(sidebar, cvd: cvd)
                let simSelection = simulate(selection, cvd: cvd)
                for (name, color) in tokens {
                    let simFG = simulate(try composite(color, over: p.sidebar), cvd: cvd)
                    let sidebarRatio = contrastRatio(simFG, simSidebar)
                    let selectionRatio = contrastRatio(simFG, simSelection)
                    #expect(sidebarRatio >= 2.8, "\(theme.rawValue) \(cvd) \(name)/sidebar \(sidebarRatio)")
                    #expect(selectionRatio >= 2.4, "\(theme.rawValue) \(cvd) \(name)/selection \(selectionRatio)")
                }
            }
        }
    }

    @Test func appSpinnerTracksThemeAndIncreasedContrast() {
        let originalTheme = AppThemeStore.shared.theme
        let originalHC = AppThemeStore.shared.increasedContrast
        defer {
            AppThemeStore.shared.set(originalTheme)
            AppThemeStore.shared.setIncreasedContrast(originalHC)
        }

        AppThemeStore.shared.setIncreasedContrast(false)
        AppThemeStore.shared.set(.swissZinc)
        let spinner = AppSpinnerView(diameter: 14)
        #expect(spinner.tickColor == AppThemeNS.palette(for: .swissZinc).spinner.cgColor)

        AppThemeStore.shared.set(.midnightSlate)
        #expect(spinner.tickColor == AppThemeNS.palette(for: .midnightSlate).spinner.cgColor)

        AppThemeStore.shared.setIncreasedContrast(true)
        #expect(spinner.tickColor == AppThemeNS.palette(for: .midnightSlate, increasedContrast: true).spinner.cgColor)
    }

    @Test func appSpinnerResumesAnimationWhenScrolledIntoViewAndPausesOffscreen() {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 120, height: 100),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 120, height: 100))
        let document = NSView(frame: NSRect(x: 0, y: 0, width: 120, height: 400))
        let spinner = AppSpinnerView(diameter: 14)
        spinner.frame = NSRect(x: 10, y: 320, width: 14, height: 14)
        document.addSubview(spinner)
        scrollView.documentView = document
        window.contentView = scrollView
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))

        // Offscreen initially: animation must stay paused.
        #expect(spinner.visibleRect.intersection(spinner.bounds).isEmpty)
        #expect(!spinner.isAnimating)

        // Scroll into view: boundsDidChangeNotification must start animation automatically.
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 280))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        #expect(!spinner.visibleRect.intersection(spinner.bounds).isEmpty)
        if window.occlusionState.contains(.visible) && !spinner.reduceMotion && !NSApp.isHidden {
            #expect(spinner.isAnimating)
        }

        // Scroll back offscreen: animation must pause again.
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 0))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        #expect(spinner.visibleRect.intersection(spinner.bounds).isEmpty)
        #expect(!spinner.isAnimating)
    }

    @Test func appSpinnerStartsAnimatingAfterZeroFrameLayout() {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 100, height: 100),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        let spinner = AppSpinnerView(diameter: 14)
        spinner.frame = .zero
        container.addSubview(spinner)
        window.contentView = container
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))

        #expect(!spinner.isAnimating)

        spinner.frame = NSRect(x: 10, y: 10, width: 14, height: 14)
        spinner.layoutSubtreeIfNeeded()
        if window.occlusionState.contains(.visible) && !spinner.reduceMotion && !NSApp.isHidden {
            #expect(spinner.isAnimating)
        }
    }

    /// The sidebar comes back from Overview by a change of an outer view's frame; the spinner's own frame stays the same.
    @Test func appSpinnerFollowsTheFramesOfItsOuterViews() {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 200, height: 100),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        content.clipsToBounds = true
        let column = NSView(frame: NSRect(x: -100, y: 0, width: 100, height: 100))
        let scrollView = NSScrollView(frame: column.bounds)
        let document = NSView(frame: column.bounds)
        let spinner = AppSpinnerView(diameter: 14)
        spinner.frame = NSRect(x: 10, y: 10, width: 14, height: 14)
        document.addSubview(spinner)
        scrollView.documentView = document
        column.addSubview(scrollView)
        content.addSubview(column)
        window.contentView = content
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        #expect(!spinner.isAnimating)
        // A window the system reports as covered never animates, so the observer is also checked by itself.
        var seen: [Bool] = []
        let observer = ScrollVisibilityObserver { seen.append(!spinner.visibleRect.intersection(spinner.bounds).isEmpty) }
        observer.attach(to: spinner)

        column.setFrameOrigin(.zero)
        #expect(seen.last == true)
        #expect(!spinner.visibleRect.intersection(spinner.bounds).isEmpty)
        if window.occlusionState.contains(.visible) && !spinner.reduceMotion && !NSApp.isHidden {
            #expect(spinner.isAnimating)
        }
        column.setFrameOrigin(NSPoint(x: -100, y: 0))
        #expect(seen.last == false)
        #expect(!spinner.isAnimating)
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
