import AppKit
import AppCore
import SwiftUI

/// Immutable AppKit colour set for one `AppTheme`. Pre-allocated once per theme so repeated reads return the same
/// `NSColor` object identity (preserving symbol-image cache hits) and switch cleanly when the active theme changes.
public final class AppThemeNS: @unchecked Sendable {
    public let isDark: Bool
    public let canvas: NSColor
    public let surface: NSColor
    public let sidebar: NSColor
    public let subtle: NSColor
    public let selection: NSColor
    public let rowHover: NSColor
    public let border: NSColor
    public let borderStrong: NSColor
    public let stepRule: NSColor
    public let ink: NSColor
    public let muted: NSColor
    public let inkSoft: NSColor
    public let quoteBar: NSColor
    public let outgoingBubble: NSColor
    public let bubbleBorder: NSColor
    public let code: NSColor
    public let accent: NSColor
    public let accentDeep: NSColor
    public let accentWash: NSColor
    public let accentRing: NSColor
    public let primaryAction: NSColor
    public let primaryActionHover: NSColor
    public let primaryActionForeground: NSColor
    public let positive: NSColor
    public let unread: NSColor
    public let diffAdd: NSColor
    public let diffAddText: NSColor
    public let diffAddWash: NSColor
    public let diffDel: NSColor
    public let diffDelText: NSColor
    public let diffDelWash: NSColor
    public let attention: NSColor
    public let attentionWash: NSColor
    public let attentionBorder: NSColor
    public let attentionInk: NSColor
    public let attentionBadgeText: NSColor
    public let problem: NSColor
    public let problemWash: NSColor
    public let problemInk: NSColor
    public let browser: NSColor
    public let merged: NSColor
    public let shadow: NSColor
    public let syntaxKeyword: NSColor
    public let syntaxType: NSColor
    public let syntaxComment: NSColor
    public let syntaxString: NSColor
    public let syntaxNumber: NSColor
    public let syntaxVariable: NSColor
    public let syntaxAttribute: NSColor
    public let spinner: NSColor

    init(isDark: Bool, canvas: NSColor, surface: NSColor, sidebar: NSColor, subtle: NSColor, selection: NSColor,
         rowHover: NSColor, border: NSColor, borderStrong: NSColor, stepRule: NSColor, ink: NSColor, muted: NSColor,
         inkSoft: NSColor, quoteBar: NSColor, outgoingBubble: NSColor, bubbleBorder: NSColor, code: NSColor,
         accent: NSColor, accentDeep: NSColor, accentWash: NSColor, accentRing: NSColor, primaryAction: NSColor,
         primaryActionHover: NSColor, primaryActionForeground: NSColor, positive: NSColor, unread: NSColor,
         diffAdd: NSColor, diffAddText: NSColor, diffAddWash: NSColor, diffDel: NSColor, diffDelText: NSColor,
         diffDelWash: NSColor, attention: NSColor, attentionWash: NSColor, attentionBorder: NSColor,
         attentionInk: NSColor, attentionBadgeText: NSColor, problem: NSColor, problemWash: NSColor,
         problemInk: NSColor, browser: NSColor, merged: NSColor, shadow: NSColor, syntaxKeyword: NSColor,
         syntaxType: NSColor, syntaxComment: NSColor, syntaxString: NSColor, syntaxNumber: NSColor,
         syntaxVariable: NSColor, syntaxAttribute: NSColor, spinner: NSColor? = nil) {
        self.isDark = isDark; self.canvas = canvas; self.surface = surface; self.sidebar = sidebar
        self.subtle = subtle; self.selection = selection; self.rowHover = rowHover; self.border = border
        self.borderStrong = borderStrong; self.stepRule = stepRule; self.ink = ink; self.muted = muted
        self.inkSoft = inkSoft; self.quoteBar = quoteBar; self.outgoingBubble = outgoingBubble
        self.bubbleBorder = bubbleBorder; self.code = code; self.accent = accent; self.accentDeep = accentDeep
        self.accentWash = accentWash; self.accentRing = accentRing; self.primaryAction = primaryAction
        self.primaryActionHover = primaryActionHover; self.primaryActionForeground = primaryActionForeground
        self.positive = positive; self.unread = unread; self.diffAdd = diffAdd; self.diffAddText = diffAddText
        self.diffAddWash = diffAddWash; self.diffDel = diffDel; self.diffDelText = diffDelText
        self.diffDelWash = diffDelWash; self.attention = attention; self.attentionWash = attentionWash
        self.attentionBorder = attentionBorder; self.attentionInk = attentionInk
        self.attentionBadgeText = attentionBadgeText; self.problem = problem; self.problemWash = problemWash
        self.problemInk = problemInk; self.browser = browser; self.merged = merged; self.shadow = shadow
        self.syntaxKeyword = syntaxKeyword; self.syntaxType = syntaxType; self.syntaxComment = syntaxComment
        self.syntaxString = syntaxString; self.syntaxNumber = syntaxNumber; self.syntaxVariable = syntaxVariable
        self.syntaxAttribute = syntaxAttribute; self.spinner = spinner ?? inkSoft
    }

    static func rgb(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    static let swissZinc = AppThemeNS(
        isDark: false,
        canvas: rgb(0xFCFCFD),
        surface: rgb(0xFFFFFF),
        sidebar: rgb(0xF4F4F6),
        subtle: rgb(0xEAEAEF),
        selection: rgb(0xE2E2E8),
        rowHover: rgb(0xEAEAEF),
        border: rgb(0xE4E4E8),
        borderStrong: rgb(0xD4D4DC),
        stepRule: rgb(0xDCDCE3),
        ink: rgb(0x18181B),
        muted: rgb(0x5B5B64),
        inkSoft: rgb(0x46464F),
        quoteBar: rgb(0xC7C7D1),
        outgoingBubble: rgb(0xEFEFF3),
        bubbleBorder: rgb(0x18181B, alpha: 0.05),
        code: rgb(0xF3F3F6),
        accent: rgb(0x27272A),
        accentDeep: rgb(0x1D4ED8),
        accentWash: rgb(0xEEF3FE),
        accentRing: rgb(0x18181B, alpha: 0.28),
        primaryAction: rgb(0x18181B),
        primaryActionHover: rgb(0x323238),
        primaryActionForeground: rgb(0xFFFFFF),
        positive: rgb(0x15803D),
        unread: rgb(0x15803D),
        diffAdd: rgb(0x15803D),
        diffAddText: rgb(0x166534),
        diffAddWash: rgb(0x15803D, alpha: 0.12),
        diffDel: rgb(0xC81E1E),
        diffDelText: rgb(0x991B1B),
        diffDelWash: rgb(0xC81E1E, alpha: 0.11),
        attention: rgb(0xB45309),
        attentionWash: rgb(0xB45309, alpha: 0.10),
        attentionBorder: rgb(0xB45309, alpha: 0.24),
        attentionInk: rgb(0x78350F),
        attentionBadgeText: rgb(0xFFFFFF),
        problem: rgb(0xC81E1E),
        problemWash: rgb(0xFEECEB),
        problemInk: rgb(0x991B1B),
        browser: rgb(0x0E7490),
        merged: rgb(0x7A5C99),
        shadow: rgb(0x18181B, alpha: 0.07),
        syntaxKeyword: rgb(0x6D28D9),
        syntaxType: rgb(0x0369A1),
        syntaxComment: rgb(0x5B5B64),
        syntaxString: rgb(0x15803D),
        syntaxNumber: rgb(0xC2410C),
        syntaxVariable: rgb(0x0F766E),
        syntaxAttribute: rgb(0xB45309)
    )

    static let nordicMist = AppThemeNS(
        isDark: false,
        canvas: rgb(0xFCFDFF),
        surface: rgb(0xFFFFFF),
        sidebar: rgb(0xF1F4F9),
        subtle: rgb(0xE7ECF4),
        selection: rgb(0xDCE4F2),
        rowHover: rgb(0xE6ECF5),
        border: rgb(0xDFE5F0),
        borderStrong: rgb(0xCFD8E8),
        stepRule: rgb(0xD6DFEE),
        ink: rgb(0x141926),
        muted: rgb(0x525D73),
        inkSoft: rgb(0x3F4A61),
        quoteBar: rgb(0xBCC8DF),
        outgoingBubble: rgb(0xECF1FA),
        bubbleBorder: rgb(0x4358D6, alpha: 0.08),
        code: rgb(0xF1F4FA),
        accent: rgb(0x4358D6),
        accentDeep: rgb(0x3547B5),
        accentWash: rgb(0xEEF1FC),
        accentRing: rgb(0x4358D6, alpha: 0.36),
        primaryAction: rgb(0x4358D6),
        primaryActionHover: rgb(0x3547B5),
        primaryActionForeground: rgb(0xFFFFFF),
        positive: rgb(0x15803D),
        unread: rgb(0x3B4FCC),
        diffAdd: rgb(0x15803D),
        diffAddText: rgb(0x166534),
        diffAddWash: rgb(0x15803D, alpha: 0.12),
        diffDel: rgb(0xC81E1E),
        diffDelText: rgb(0x991B1B),
        diffDelWash: rgb(0xC81E1E, alpha: 0.11),
        attention: rgb(0xA16207),
        attentionWash: rgb(0xA16207, alpha: 0.10),
        attentionBorder: rgb(0xA16207, alpha: 0.24),
        attentionInk: rgb(0x713F12),
        attentionBadgeText: rgb(0xFFFFFF),
        problem: rgb(0xC81E1E),
        problemWash: rgb(0xFEECEB),
        problemInk: rgb(0x991B1B),
        browser: rgb(0x0E7490),
        merged: rgb(0x6D4FA1),
        shadow: rgb(0x141926, alpha: 0.07),
        syntaxKeyword: rgb(0x6D48A8),
        syntaxType: rgb(0x2563A6),
        syntaxComment: rgb(0x525D73),
        syntaxString: rgb(0x15803D),
        syntaxNumber: rgb(0xC2410C),
        syntaxVariable: rgb(0x0F766E),
        syntaxAttribute: rgb(0x92400E)
    )

    static let midnightSlate = AppThemeNS(
        isDark: true,
        canvas: rgb(0x0D0F14),
        surface: rgb(0x161B26),
        sidebar: rgb(0x12151D),
        subtle: rgb(0x181D29),
        selection: rgb(0x222A3D),
        rowHover: rgb(0x1A202E),
        border: rgb(0xB8C7FF, alpha: 0.10),
        borderStrong: rgb(0xB8C7FF, alpha: 0.16),
        stepRule: rgb(0xB8C7FF, alpha: 0.08),
        ink: rgb(0xEDF0F7),
        muted: rgb(0x939EB8),
        inkSoft: rgb(0xB7C0D6),
        quoteBar: rgb(0x465475),
        outgoingBubble: rgb(0x1A202E),
        bubbleBorder: rgb(0xB8C7FF, alpha: 0.11),
        code: rgb(0x141822),
        accent: rgb(0x828EF8),
        accentDeep: rgb(0xB4BEFF),
        accentWash: rgb(0x5E6AD2, alpha: 0.18),
        accentRing: rgb(0x828EF8, alpha: 0.48),
        primaryAction: rgb(0x5865CC),
        primaryActionHover: rgb(0x6B77DE),
        primaryActionForeground: rgb(0xFFFFFF),
        positive: rgb(0x4ADE80),
        unread: rgb(0x828EF8),
        diffAdd: rgb(0x4ADE80),
        diffAddText: rgb(0x86EFAC),
        diffAddWash: rgb(0x4ADE80, alpha: 0.14),
        diffDel: rgb(0xF87171),
        diffDelText: rgb(0xFCA5A5),
        diffDelWash: rgb(0xF87171, alpha: 0.14),
        attention: rgb(0xEAB308),
        attentionWash: rgb(0xEAB308, alpha: 0.10),
        attentionBorder: rgb(0xEAB308, alpha: 0.22),
        attentionInk: rgb(0xFDE047),
        attentionBadgeText: rgb(0x12151D),
        problem: rgb(0xF87171),
        problemWash: rgb(0xF87171, alpha: 0.14),
        problemInk: rgb(0xFCA5A5),
        browser: rgb(0x38BDF8),
        merged: rgb(0xC084FC),
        shadow: rgb(0x000000, alpha: 0.42),
        syntaxKeyword: rgb(0xC4B5FD),
        syntaxType: rgb(0x7DD3FC),
        syntaxComment: rgb(0x8A95B0),
        syntaxString: rgb(0x86EFAC),
        syntaxNumber: rgb(0xFCA5A5),
        syntaxVariable: rgb(0x5EEAD4),
        syntaxAttribute: rgb(0xFDE047)
    )

    /// Evening light theme: the canvas reflects about half the light of white.
    static let duskPaper = AppThemeNS(
        isDark: false,
        canvas: rgb(0xC9BEA9),
        surface: rgb(0xD3C9B6),
        sidebar: rgb(0xBEB29C),
        subtle: rgb(0xB7AB94),
        selection: rgb(0xB0A38B),
        rowHover: rgb(0xB7AB94),
        border: rgb(0xB3A78F),
        borderStrong: rgb(0x978A71),
        stepRule: rgb(0xAB9F87),
        ink: rgb(0x221E18),
        muted: rgb(0x3F382D),
        inkSoft: rgb(0x352F26),
        quoteBar: rgb(0x8F8269),
        outgoingBubble: rgb(0xBDB19B),
        bubbleBorder: rgb(0x978A71, alpha: 0.50),
        code: rgb(0xBFB39D),
        accent: rgb(0x3B3226),
        accentDeep: rgb(0x183A52),
        accentWash: rgb(0xBFB9A8),
        accentRing: rgb(0x3B3226, alpha: 0.45),
        primaryAction: rgb(0x3B3226),
        primaryActionHover: rgb(0x4C4132),
        primaryActionForeground: rgb(0xEFE6D5),
        positive: rgb(0x1F4726),
        unread: rgb(0x1F4726),
        diffAdd: rgb(0x1F4726),
        diffAddText: rgb(0x1F4726),
        diffAddWash: rgb(0x1F4726, alpha: 0.14),
        diffDel: rgb(0x7D1A14),
        diffDelText: rgb(0x641410),
        diffDelWash: rgb(0x7D1A14, alpha: 0.14),
        attention: rgb(0x6B3003),
        attentionWash: rgb(0xCDB58C),
        attentionBorder: rgb(0x6B3003, alpha: 0.30),
        attentionInk: rgb(0x4C2504),
        attentionBadgeText: rgb(0xF3EADA),
        problem: rgb(0x7D1A14),
        problemWash: rgb(0xD0AC9C),
        problemInk: rgb(0x641410),
        browser: rgb(0x0F4350),
        merged: rgb(0x4A2F68),
        shadow: rgb(0x221E18, alpha: 0.12),
        syntaxKeyword: rgb(0x4A2A7A),
        syntaxType: rgb(0x183A52),
        syntaxComment: rgb(0x4A4235),
        syntaxString: rgb(0x1F4726),
        syntaxNumber: rgb(0x742B06),
        syntaxVariable: rgb(0x0F4743),
        syntaxAttribute: rgb(0x5E3A05),
        spinner: rgb(0x221E18)
    )

    /// Based on Everforest Dark Soft (github.com/sainnhe/everforest); text greys are lifted to WCAG AA.
    static let forestDusk = AppThemeNS(
        isDark: true,
        canvas: rgb(0x333C43),
        surface: rgb(0x3C474D),
        sidebar: rgb(0x2C343A),
        subtle: rgb(0x3C474D),
        selection: rgb(0x434E55),
        rowHover: rgb(0x3A444A),
        border: rgb(0x465158),
        borderStrong: rgb(0x5B686E),
        stepRule: rgb(0x4A565C),
        ink: rgb(0xD8CCB2),
        muted: rgb(0xBBC0B1),
        inkSoft: rgb(0xCDC4AD),
        quoteBar: rgb(0x71807A),
        outgoingBubble: rgb(0x3E494F),
        bubbleBorder: rgb(0x5B686E, alpha: 0.50),
        code: rgb(0x2B3338),
        accent: rgb(0xA7C080),
        accentDeep: rgb(0xB6CB95),
        accentWash: rgb(0x414D47),
        accentRing: rgb(0xA7C080, alpha: 0.45),
        primaryAction: rgb(0xA7C080),
        primaryActionHover: rgb(0xB6CB95),
        primaryActionForeground: rgb(0x232A2E),
        positive: rgb(0xA7C080),
        unread: rgb(0xA7C080),
        diffAdd: rgb(0xA7C080),
        diffAddText: rgb(0xB6CB95),
        diffAddWash: rgb(0xA7C080, alpha: 0.14),
        diffDel: rgb(0xE67E80),
        diffDelText: rgb(0xF0A39D),
        diffDelWash: rgb(0xE67E80, alpha: 0.14),
        attention: rgb(0xDBBC7F),
        attentionWash: rgb(0x4A4A40),
        attentionBorder: rgb(0xDBBC7F, alpha: 0.30),
        attentionInk: rgb(0xE4CB98),
        attentionBadgeText: rgb(0x232A2E),
        problem: rgb(0xF0A39D),
        problemWash: rgb(0x514045),
        problemInk: rgb(0xF3B8B3),
        browser: rgb(0x7FBBB3),
        merged: rgb(0xD699B6),
        shadow: rgb(0x000000, alpha: 0.30),
        syntaxKeyword: rgb(0xE99A9B),
        syntaxType: rgb(0xDBBC7F),
        syntaxComment: rgb(0x9DA9A0),
        syntaxString: rgb(0xA7C080),
        syntaxNumber: rgb(0xD699B6),
        syntaxVariable: rgb(0x7FBBB3),
        syntaxAttribute: rgb(0xE69875),
        spinner: rgb(0xE6DCC4)
    )

    /// Based on One Dark Pro (github.com/Binaryify/OneDark-Pro); comment, error and text greys are lifted to WCAG AA.
    static let oneDarkPro = AppThemeNS(
        isDark: true,
        canvas: rgb(0x282C34),
        surface: rgb(0x2C313A),
        sidebar: rgb(0x21252B),
        subtle: rgb(0x2F343E),
        selection: rgb(0x353B45),
        rowHover: rgb(0x2C313A),
        border: rgb(0x3E4452),
        borderStrong: rgb(0x4F5666),
        stepRule: rgb(0x3E4452),
        ink: rgb(0xC8CDD6),
        muted: rgb(0xA0A7B4),
        inkSoft: rgb(0xABB2BF),
        quoteBar: rgb(0x5C6370),
        outgoingBubble: rgb(0x323842),
        bubbleBorder: rgb(0x4F5666, alpha: 0.50),
        code: rgb(0x21252B),
        accent: rgb(0x61AFEF),
        accentDeep: rgb(0x6DB6F2),
        accentWash: rgb(0x2D3F50),
        accentRing: rgb(0x61AFEF, alpha: 0.45),
        primaryAction: rgb(0x61AFEF),
        primaryActionHover: rgb(0x7CBDF2),
        primaryActionForeground: rgb(0x21252B),
        positive: rgb(0x98C379),
        unread: rgb(0x61AFEF),
        diffAdd: rgb(0x98C379),
        diffAddText: rgb(0xA9CF8D),
        diffAddWash: rgb(0x98C379, alpha: 0.14),
        diffDel: rgb(0xE06C75),
        diffDelText: rgb(0xEC8F96),
        diffDelWash: rgb(0xE06C75, alpha: 0.14),
        attention: rgb(0xE5C07B),
        attentionWash: rgb(0x43403A),
        attentionBorder: rgb(0xE5C07B, alpha: 0.30),
        attentionInk: rgb(0xEBCB8F),
        attentionBadgeText: rgb(0x21252B),
        problem: rgb(0xEA858D),
        problemWash: rgb(0x46343C),
        problemInk: rgb(0xF0A3A9),
        browser: rgb(0x56B6C2),
        merged: rgb(0xC678DD),
        shadow: rgb(0x000000, alpha: 0.30),
        syntaxKeyword: rgb(0xC678DD),
        syntaxType: rgb(0xE5C07B),
        syntaxComment: rgb(0x8B919C),
        syntaxString: rgb(0x98C379),
        syntaxNumber: rgb(0xD19A66),
        syntaxVariable: rgb(0xE06C75),
        syntaxAttribute: rgb(0xD19A66),
        spinner: rgb(0xD7DAE0)
    )

    private func highContrast(border: NSColor, borderStrong: NSColor, stepRule: NSColor, ink: NSColor,
                              muted: NSColor, inkSoft: NSColor, accentRing: NSColor) -> AppThemeNS {
        AppThemeNS(
            isDark: isDark, canvas: canvas, surface: surface, sidebar: sidebar, subtle: subtle,
            selection: selection, rowHover: rowHover, border: border, borderStrong: borderStrong,
            stepRule: stepRule, ink: ink, muted: muted, inkSoft: inkSoft, quoteBar: borderStrong,
            outgoingBubble: outgoingBubble, bubbleBorder: borderStrong, code: code, accent: accent,
            accentDeep: accentDeep, accentWash: accentWash, accentRing: accentRing,
            primaryAction: primaryAction, primaryActionHover: primaryActionHover,
            primaryActionForeground: primaryActionForeground, positive: positive, unread: unread,
            diffAdd: diffAdd, diffAddText: diffAddText, diffAddWash: diffAddWash,
            diffDel: diffDel, diffDelText: diffDelText, diffDelWash: diffDelWash,
            attention: attention, attentionWash: attentionWash, attentionBorder: attention,
            attentionInk: attentionInk, attentionBadgeText: attentionBadgeText,
            problem: problem, problemWash: problemWash, problemInk: problemInk,
            browser: browser, merged: merged, shadow: shadow,
            syntaxKeyword: syntaxKeyword, syntaxType: syntaxType, syntaxComment: muted,
            syntaxString: syntaxString, syntaxNumber: syntaxNumber, syntaxVariable: syntaxVariable,
            syntaxAttribute: syntaxAttribute, spinner: ink
        )
    }

    static let swissZincHighContrast = swissZinc.highContrast(
        border: rgb(0x8E8E98), borderStrong: rgb(0x52525B), stepRule: rgb(0x8E8E98),
        ink: rgb(0x09090B), muted: rgb(0x3F3F46), inkSoft: rgb(0x27272A),
        accentRing: rgb(0x09090B, alpha: 0.65)
    )

    static let nordicMistHighContrast = nordicMist.highContrast(
        border: rgb(0x7C8BA6), borderStrong: rgb(0x475569), stepRule: rgb(0x7C8BA6),
        ink: rgb(0x0B0F1A), muted: rgb(0x364156), inkSoft: rgb(0x1E293B),
        accentRing: rgb(0x3547B5, alpha: 0.72)
    )

    static let midnightSlateHighContrast = midnightSlate.highContrast(
        border: rgb(0xB8C7FF, alpha: 0.34), borderStrong: rgb(0xB8C7FF, alpha: 0.52),
        stepRule: rgb(0xB8C7FF, alpha: 0.28),
        ink: rgb(0xFFFFFF), muted: rgb(0xB8C2DA), inkSoft: rgb(0xDCE2F2),
        accentRing: rgb(0xB4BEFF, alpha: 0.85)
    )

    static let duskPaperHighContrast = duskPaper.highContrast(
        border: rgb(0x75694F), borderStrong: rgb(0x4A4130), stepRule: rgb(0x75694F),
        ink: rgb(0x100D09), muted: rgb(0x2A241B), inkSoft: rgb(0x1C1812),
        accentRing: rgb(0x183A52, alpha: 0.80)
    )

    static let forestDuskHighContrast = forestDusk.highContrast(
        border: rgb(0x87958F), borderStrong: rgb(0xB3BEB6), stepRule: rgb(0x87958F),
        ink: rgb(0xFBF3DF), muted: rgb(0xDADFD0), inkSoft: rgb(0xEBE3CD),
        accentRing: rgb(0xB6CB95, alpha: 0.80)
    )

    static let oneDarkProHighContrast = oneDarkPro.highContrast(
        border: rgb(0x7F8899), borderStrong: rgb(0xABB2BF), stepRule: rgb(0x7F8899),
        ink: rgb(0xFFFFFF), muted: rgb(0xCDD2DB), inkSoft: rgb(0xE2E5EA),
        accentRing: rgb(0x6DB6F2, alpha: 0.80)
    )

    public static func palette(for theme: AppTheme, increasedContrast: Bool = false) -> AppThemeNS {
        switch (theme, increasedContrast) {
        case (.swissZinc, false): swissZinc
        case (.swissZinc, true): swissZincHighContrast
        case (.nordicMist, false): nordicMist
        case (.nordicMist, true): nordicMistHighContrast
        case (.midnightSlate, false): midnightSlate
        case (.midnightSlate, true): midnightSlateHighContrast
        case (.duskPaper, false): duskPaper
        case (.duskPaper, true): duskPaperHighContrast
        case (.forestDusk, false): forestDusk
        case (.forestDusk, true): forestDuskHighContrast
        case (.oneDarkPro, false): oneDarkPro
        case (.oneDarkPro, true): oneDarkProHighContrast
        }
    }
}

/// Shared semantic colour tokens for the SwiftUI shell and native AppKit transcript.
/// SwiftUI tokens read `AppThemeStore.shared.theme`, so Observation redraws views automatically when the theme changes.
/// AppKit code uses the `ns` variants, which read the synchronized theme snapshot without requiring MainActor isolation.
public enum AppPalette {
    @MainActor private static var current: AppThemeNS {
        AppThemeNS.palette(for: AppThemeStore.shared.theme, increasedContrast: AppThemeStore.shared.increasedContrast)
    }

    @MainActor public static var isDark: Bool { current.isDark }

    // Surfaces
    @MainActor public static var canvas: Color { Color(nsColor: current.canvas) }
    /// Elevated card surface (composer, popovers, changes cards, detail insets).
    @MainActor public static var surface: Color { Color(nsColor: current.surface) }
    @MainActor public static var sidebar: Color { Color(nsColor: current.sidebar) }
    @MainActor public static var subtle: Color { Color(nsColor: current.subtle) }
    @MainActor public static var selection: Color { Color(nsColor: current.selection) }
    /// Sidebar row under the pointer or with its context menu open: visible on `sidebar`, lighter than `selection`.
    @MainActor public static var rowHover: Color { Color(nsColor: current.rowHover) }
    @MainActor public static var border: Color { Color(nsColor: current.border) }
    /// Stronger hairline for raised interactive cards such as the composer.
    @MainActor public static var borderStrong: Color { Color(nsColor: current.borderStrong) }
    /// Focus ring of text fields and the composer.
    @MainActor public static var focusBorder: Color { Color(nsColor: current.accentRing) }
    @MainActor public static var ink: Color { Color(nsColor: current.ink) }
    /// Secondary text: captions, metadata, disclosure labels.
    @MainActor public static var muted: Color { Color(nsColor: current.muted) }
    /// Quieter body text: tool output, quotes.
    @MainActor public static var inkSoft: Color { Color(nsColor: current.inkSoft) }
    @MainActor public static var outgoingBubble: NSColor { current.outgoingBubble }

    // Roles
    @MainActor public static var accent: Color { Color(nsColor: current.accent) }
    /// High-contrast accent text and icons on `canvas` or `accentWash`.
    @MainActor public static var accentDeep: Color { Color(nsColor: current.accentDeep) }
    @MainActor public static var accentWash: Color { Color(nsColor: current.accentWash) }
    /// Primary filled buttons and composer send control.
    @MainActor public static var primaryAction: Color { Color(nsColor: current.primaryAction) }
    @MainActor public static var primaryActionHover: Color { Color(nsColor: current.primaryActionHover) }
    @MainActor public static var primaryActionForeground: Color { Color(nsColor: current.primaryActionForeground) }
    /// Online status, passing checks, positive indicators.
    @MainActor public static var positive: Color { Color(nsColor: current.positive) }
    /// Unread response indicator in the sidebar and command palette.
    @MainActor public static var unread: Color { Color(nsColor: current.unread) }
    @MainActor public static var diffAdd: Color { Color(nsColor: current.diffAdd) }
    @MainActor public static var diffAddText: Color { Color(nsColor: current.diffAddText) }
    @MainActor public static var diffAddWash: Color { Color(nsColor: current.diffAddWash) }
    @MainActor public static var diffDel: Color { Color(nsColor: current.diffDel) }
    @MainActor public static var diffDelText: Color { Color(nsColor: current.diffDelText) }
    @MainActor public static var diffDelWash: Color { Color(nsColor: current.diffDelWash) }
    @MainActor public static var attention: Color { Color(nsColor: current.attention) }
    @MainActor public static var attentionWash: Color { Color(nsColor: current.attentionWash) }
    @MainActor public static var attentionBorder: Color { Color(nsColor: current.attentionBorder) }
    /// High-contrast text on `attentionWash`.
    @MainActor public static var attentionInk: Color { Color(nsColor: current.attentionInk) }
    /// Count text inside solid `attention` badges.
    @MainActor public static var attentionBadgeText: Color { Color(nsColor: current.attentionBadgeText) }
    @MainActor public static var problem: Color { Color(nsColor: current.problem) }
    @MainActor public static var problemWash: Color { Color(nsColor: current.problemWash) }
    @MainActor public static var problemInk: Color { Color(nsColor: current.problemInk) }
    @MainActor public static var browser: Color { Color(nsColor: current.browser) }
    @MainActor public static var merged: Color { Color(nsColor: current.merged) }
    /// High-contrast activity spinner colour on sidebar, selection, and canvas surfaces.
    @MainActor public static var spinner: Color { Color(nsColor: current.spinner) }

    /// Soft shadow under raised surfaces (composer, floating buttons).
    @MainActor public static var shadow: Color { Color(nsColor: current.shadow) }

    public enum ns {
        private static var current: AppThemeNS {
            AppThemeNS.palette(for: AppThemeStore.current, increasedContrast: AppThemeStore.isIncreasedContrast)
        }

        public static var isDark: Bool { current.isDark }
        public static var canvas: NSColor { current.canvas }
        public static var surface: NSColor { current.surface }
        public static var sidebar: NSColor { current.sidebar }
        public static var subtle: NSColor { current.subtle }
        public static var selection: NSColor { current.selection }
        public static var rowHover: NSColor { current.rowHover }
        public static var border: NSColor { current.border }
        public static var borderStrong: NSColor { current.borderStrong }
        public static var stepRule: NSColor { current.stepRule }
        public static var ink: NSColor { current.ink }
        public static var muted: NSColor { current.muted }
        public static var inkSoft: NSColor { current.inkSoft }
        /// Left bar of quotes.
        public static var quoteBar: NSColor { current.quoteBar }
        public static var outgoingBubble: NSColor { current.outgoingBubble }
        public static var bubbleBorder: NSColor { current.bubbleBorder }
        /// Code blocks and inline code.
        public static var code: NSColor { current.code }
        public static var accent: NSColor { current.accent }
        public static var accentDeep: NSColor { current.accentDeep }
        public static var accentWash: NSColor { current.accentWash }
        public static var accentRing: NSColor { current.accentRing }
        public static var positive: NSColor { current.positive }
        public static var diffAdd: NSColor { current.diffAdd }
        public static var diffAddText: NSColor { current.diffAddText }
        public static var diffAddWash: NSColor { current.diffAddWash }
        public static var diffDel: NSColor { current.diffDel }
        public static var diffDelText: NSColor { current.diffDelText }
        public static var diffDelWash: NSColor { current.diffDelWash }
        public static var attention: NSColor { current.attention }
        public static var attentionWash: NSColor { current.attentionWash }
        public static var attentionInk: NSColor { current.attentionInk }
        public static var problem: NSColor { current.problem }
        public static var problemWash: NSColor { current.problemWash }
        public static var problemInk: NSColor { current.problemInk }
        public static var browser: NSColor { current.browser }
        public static var shadow: NSColor { current.shadow }
        public static var syntaxKeyword: NSColor { current.syntaxKeyword }
        public static var syntaxType: NSColor { current.syntaxType }
        public static var syntaxComment: NSColor { current.syntaxComment }
        public static var syntaxString: NSColor { current.syntaxString }
        public static var syntaxNumber: NSColor { current.syntaxNumber }
        public static var syntaxVariable: NSColor { current.syntaxVariable }
        public static var syntaxAttribute: NSColor { current.syntaxAttribute }
        public static var spinner: NSColor { current.spinner }

        static func rgb(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
            AppThemeNS.rgb(hex, alpha: alpha)
        }
    }
}

public extension AppTheme {
    /// SwiftUI colour scheme matching this theme.
    var colorScheme: ColorScheme { isDark ? .dark : .light }

    /// AppKit appearance matching this theme and current Increase Contrast setting.
    var nsAppearance: NSAppearance? {
        nsAppearance(increasedContrast: AppThemeStore.isIncreasedContrast)
    }

    func nsAppearance(increasedContrast: Bool) -> NSAppearance? {
        if increasedContrast,
           let highContrast = NSAppearance(named: isDark ? .accessibilityHighContrastDarkAqua : .accessibilityHighContrastAqua) {
            return highContrast
        }
        return NSAppearance(named: isDark ? .darkAqua : .aqua)
    }

    /// Three representative swatches (canvas, sidebar, primary action) for theme pickers.
    var previewSwatches: [Color] {
        let p = AppThemeNS.palette(for: self)
        return [Color(nsColor: p.canvas), Color(nsColor: p.sidebar), Color(nsColor: p.primaryAction)]
    }
}
