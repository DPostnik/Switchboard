import Foundation
import Observation
import SwiftUI
import UIKit

/// Theme selection on iPhone: follows iOS Light/Dark mode by default (`system`), or pins one of
/// Switchboard's three themes (Swiss Zinc, Nordic Mist, Midnight Slate).
enum MobileThemePreference: String, CaseIterable, Identifiable, Sendable {
    case system
    case swissZinc = "swiss-zinc"
    case nordicMist = "nordic-mist"
    case midnightSlate = "midnight-slate"

    var id: String { rawValue }

    var fixedTheme: AppTheme? {
        switch self {
        case .system: nil
        case .swissZinc: .swissZinc
        case .nordicMist: .nordicMist
        case .midnightSlate: .midnightSlate
        }
    }

    var title: String {
        switch self {
        case .system: L10n.text("Системная", "System")
        case .swissZinc: AppTheme.swissZinc.title
        case .nordicMist: AppTheme.nordicMist.title
        case .midnightSlate: AppTheme.midnightSlate.title
        }
    }

    var summary: String {
        switch self {
        case .system: L10n.text("Swiss Zinc днём · Midnight Slate ночью", "Swiss Zinc in light · Midnight Slate in dark")
        case .swissZinc: AppTheme.swissZinc.summary
        case .nordicMist: AppTheme.nordicMist.summary
        case .midnightSlate: AppTheme.midnightSlate.summary
        }
    }

    func resolve(for systemScheme: ColorScheme) -> AppTheme {
        if let fixed = fixedTheme { return fixed }
        return systemScheme == .dark ? .midnightSlate : .swissZinc
    }

    static func parse(_ raw: String?) -> MobileThemePreference {
        guard let raw else { return .system }
        if let match = MobileThemePreference(rawValue: raw) { return match }
        switch raw {
        case "dark": return .midnightSlate
        case "light": return .swissZinc
        default: return .system
        }
    }
}

/// Persisted theme preference for the iOS app.
@MainActor @Observable final class MobileThemeStore {
    static let shared = MobileThemeStore()
    static let preferenceKey = "mobileThemePreference"

    private(set) var preference: MobileThemePreference

    init(defaults: UserDefaults = .standard) {
        #if targetEnvironment(simulator)
        let args = ProcessInfo.processInfo.arguments
        if let idx = args.firstIndex(of: "-preview-theme"), idx + 1 < args.count {
            self.preference = MobileThemePreference.parse(args[idx + 1])
            return
        }
        #endif
        self.preference = MobileThemePreference.parse(defaults.string(forKey: Self.preferenceKey))
    }

    func set(_ value: MobileThemePreference) {
        guard value != preference else { return }
        preference = value
        UserDefaults.standard.set(value.rawValue, forKey: Self.preferenceKey)
    }

    func resolve(for systemScheme: ColorScheme) -> AppTheme {
        preference.resolve(for: systemScheme)
    }
}

/// Semantic colour palette matching `Sources/ContextTranscript/DeskPalette.swift` and `Web/src/styles.css`.
struct MobilePalette: Equatable, Sendable {
    let theme: AppTheme
    let isDark: Bool

    // Surfaces
    let canvas: Color
    let surface: Color
    let sidebar: Color
    let subtle: Color
    let selection: Color
    let border: Color
    let borderStrong: Color
    let stepRule: Color

    // Typography
    let ink: Color
    let muted: Color
    let inkSoft: Color
    let quoteBar: Color

    // Transcript
    let outgoingBubble: Color
    let bubbleBorder: Color
    let code: Color

    // Brand & Accent
    let accent: Color
    let accentDeep: Color
    let accentWash: Color
    let accentRing: Color
    let primaryAction: Color
    let primaryActionForeground: Color

    // Semantic
    let positive: Color
    let diffAddWash: Color
    let diffDelWash: Color
    let attention: Color
    let attentionWash: Color
    let attentionBorder: Color
    let attentionInk: Color
    let problem: Color
    let problemWash: Color
    let problemInk: Color
    let shadow: Color

    // Syntax highlighting (matching Mac DeskThemeNS)
    let syntaxKeyword: Color
    let syntaxType: Color
    let syntaxComment: Color
    let syntaxString: Color
    let syntaxNumber: Color
    let syntaxVariable: Color
    let syntaxAttribute: Color

    // UIKit counterparts for UITextView (`SelectableText`) and navigation chrome
    let uiCanvas: UIColor
    let uiSidebar: UIColor
    let uiSurface: UIColor
    let uiInk: UIColor
    let uiMuted: UIColor
    let uiInkSoft: UIColor
    let uiCode: UIColor
    let uiAccentDeep: UIColor

    static func rgb(_ hex: UInt32, alpha: Double = 1) -> Color {
        Color(.sRGB,
              red: Double((hex >> 16) & 0xFF) / 255,
              green: Double((hex >> 8) & 0xFF) / 255,
              blue: Double(hex & 0xFF) / 255,
              opacity: alpha)
    }

    static func uiRGB(_ hex: UInt32, alpha: CGFloat = 1) -> UIColor {
        UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: alpha)
    }

    static let swissZinc = MobilePalette(
        theme: .swissZinc,
        isDark: false,
        canvas: rgb(0xFCFCFD),
        surface: rgb(0xFFFFFF),
        sidebar: rgb(0xF4F4F6),
        subtle: rgb(0xEAEAEF),
        selection: rgb(0xE2E2E8),
        border: rgb(0xE4E4E8),
        borderStrong: rgb(0xD4D4DC),
        stepRule: rgb(0xDCDCE3),
        ink: rgb(0x18181B),
        muted: rgb(0x64646D),
        inkSoft: rgb(0x4A4A52),
        quoteBar: rgb(0xC7C7D1),
        outgoingBubble: rgb(0xEFEFF3),
        bubbleBorder: rgb(0x18181B, alpha: 0.06),
        code: rgb(0xF3F3F6),
        accent: rgb(0x27272A),
        accentDeep: rgb(0x2563EB),
        accentWash: rgb(0xEEF3FE),
        accentRing: rgb(0x18181B, alpha: 0.28),
        primaryAction: rgb(0x18181B),
        primaryActionForeground: rgb(0xFFFFFF),
        positive: rgb(0x16A34A),
        diffAddWash: rgb(0x16A34A, alpha: 0.12),
        diffDelWash: rgb(0xDC2626, alpha: 0.11),
        attention: rgb(0xD97706),
        attentionWash: rgb(0xFEF7EB),
        attentionBorder: rgb(0xD97706, alpha: 0.24),
        attentionInk: rgb(0x78350F),
        problem: rgb(0xDC2626),
        problemWash: rgb(0xFEECEB),
        problemInk: rgb(0x991B1B),
        shadow: rgb(0x18181B, alpha: 0.07),
        syntaxKeyword: rgb(0x6D28D9),
        syntaxType: rgb(0x0369A1),
        syntaxComment: rgb(0x71717A),
        syntaxString: rgb(0x15803D),
        syntaxNumber: rgb(0xC2410C),
        syntaxVariable: rgb(0x0F766E),
        syntaxAttribute: rgb(0xB45309),
        uiCanvas: uiRGB(0xFCFCFD),
        uiSidebar: uiRGB(0xF4F4F6),
        uiSurface: uiRGB(0xFFFFFF),
        uiInk: uiRGB(0x18181B),
        uiMuted: uiRGB(0x64646D),
        uiInkSoft: uiRGB(0x4A4A52),
        uiCode: uiRGB(0xF3F3F6),
        uiAccentDeep: uiRGB(0x2563EB)
    )

    static let nordicMist = MobilePalette(
        theme: .nordicMist,
        isDark: false,
        canvas: rgb(0xFCFDFF),
        surface: rgb(0xFFFFFF),
        sidebar: rgb(0xF1F4F9),
        subtle: rgb(0xE7ECF4),
        selection: rgb(0xDCE4F2),
        border: rgb(0xDFE5F0),
        borderStrong: rgb(0xCFD8E8),
        stepRule: rgb(0xD6DFEE),
        ink: rgb(0x141926),
        muted: rgb(0x5A657D),
        inkSoft: rgb(0x434E63),
        quoteBar: rgb(0xBCC8DF),
        outgoingBubble: rgb(0xECF1FA),
        bubbleBorder: rgb(0x4358D6, alpha: 0.10),
        code: rgb(0xF1F4FA),
        accent: rgb(0x4358D6),
        accentDeep: rgb(0x3547B5),
        accentWash: rgb(0xEEF1FC),
        accentRing: rgb(0x4358D6, alpha: 0.36),
        primaryAction: rgb(0x4358D6),
        primaryActionForeground: rgb(0xFFFFFF),
        positive: rgb(0x15803D),
        diffAddWash: rgb(0x15803D, alpha: 0.12),
        diffDelWash: rgb(0xDC2626, alpha: 0.11),
        attention: rgb(0xCA8A04),
        attentionWash: rgb(0xFEF9EA),
        attentionBorder: rgb(0xCA8A04, alpha: 0.25),
        attentionInk: rgb(0x714908),
        problem: rgb(0xDC2626),
        problemWash: rgb(0xFEECEB),
        problemInk: rgb(0x991B1B),
        shadow: rgb(0x141926, alpha: 0.07),
        syntaxKeyword: rgb(0x6D48A8),
        syntaxType: rgb(0x2563A6),
        syntaxComment: rgb(0x748099),
        syntaxString: rgb(0x15803D),
        syntaxNumber: rgb(0xC2410C),
        syntaxVariable: rgb(0x0F766E),
        syntaxAttribute: rgb(0xB45309),
        uiCanvas: uiRGB(0xFCFDFF),
        uiSidebar: uiRGB(0xF1F4F9),
        uiSurface: uiRGB(0xFFFFFF),
        uiInk: uiRGB(0x141926),
        uiMuted: uiRGB(0x5A657D),
        uiInkSoft: uiRGB(0x434E63),
        uiCode: uiRGB(0xF1F4FA),
        uiAccentDeep: uiRGB(0x3547B5)
    )

    static let midnightSlate = MobilePalette(
        theme: .midnightSlate,
        isDark: true,
        canvas: rgb(0x0D0F14),
        surface: rgb(0x161B26),
        sidebar: rgb(0x12151D),
        subtle: rgb(0x181D29),
        selection: rgb(0x222A3D),
        border: rgb(0xB8C7FF, alpha: 0.10),
        borderStrong: rgb(0xB8C7FF, alpha: 0.17),
        stepRule: rgb(0xB8C7FF, alpha: 0.08),
        ink: rgb(0xEDF0F7),
        muted: rgb(0x8C97B0),
        inkSoft: rgb(0xADB6CC),
        quoteBar: rgb(0x465475),
        outgoingBubble: rgb(0x1A202E),
        bubbleBorder: rgb(0xB8C7FF, alpha: 0.12),
        code: rgb(0x141822),
        accent: rgb(0x7A86F5),
        accentDeep: rgb(0xB4BEFF),
        accentWash: rgb(0x5E6AD2, alpha: 0.18),
        accentRing: rgb(0x7A86F5, alpha: 0.45),
        primaryAction: rgb(0x5E6AD2),
        primaryActionForeground: rgb(0xFFFFFF),
        positive: rgb(0x4ADE80),
        diffAddWash: rgb(0x4ADE80, alpha: 0.14),
        diffDelWash: rgb(0xF87171, alpha: 0.14),
        attention: rgb(0xEAB308),
        attentionWash: rgb(0xEAB308, alpha: 0.11),
        attentionBorder: rgb(0xEAB308, alpha: 0.24),
        attentionInk: rgb(0xFDE047),
        problem: rgb(0xF87171),
        problemWash: rgb(0xF87171, alpha: 0.14),
        problemInk: rgb(0xFCA5A5),
        shadow: rgb(0x000000, alpha: 0.42),
        syntaxKeyword: rgb(0xC4B5FD),
        syntaxType: rgb(0x7DD3FC),
        syntaxComment: rgb(0x78839C),
        syntaxString: rgb(0x86EFAC),
        syntaxNumber: rgb(0xFCA5A5),
        syntaxVariable: rgb(0x5EEAD4),
        syntaxAttribute: rgb(0xFDE047),
        uiCanvas: uiRGB(0x0D0F14),
        uiSidebar: uiRGB(0x12151D),
        uiSurface: uiRGB(0x161B26),
        uiInk: uiRGB(0xEDF0F7),
        uiMuted: uiRGB(0x8C97B0),
        uiInkSoft: uiRGB(0xADB6CC),
        uiCode: uiRGB(0x141822),
        uiAccentDeep: uiRGB(0xB4BEFF)
    )

    static func palette(for theme: AppTheme) -> MobilePalette {
        switch theme {
        case .swissZinc: .swissZinc
        case .nordicMist: .nordicMist
        case .midnightSlate: .midnightSlate
        }
    }

    var swatches: [Color] { [canvas, sidebar, primaryAction] }
}

private struct MobilePaletteKey: EnvironmentKey {
    static let defaultValue: MobilePalette = .swissZinc
}

extension EnvironmentValues {
    var mobilePalette: MobilePalette {
        get { self[MobilePaletteKey.self] }
        set { self[MobilePaletteKey.self] = newValue }
    }
}

/// Three overlapping palette circles (canvas, sidebar, primary action) identifying a theme at a glance.
struct MobileThemeSwatches: View {
    let preference: MobileThemePreference
    var size: CGFloat = 13
    @Environment(\.mobilePalette) private var palette

    var body: some View {
        if let theme = preference.fixedTheme {
            let target = MobilePalette.palette(for: theme)
            HStack(spacing: -3) {
                ForEach(Array(target.swatches.enumerated()), id: \.offset) { _, color in
                    Circle()
                        .fill(color)
                        .frame(width: size, height: size)
                        .overlay(Circle().strokeBorder(palette.borderStrong, lineWidth: 1))
                }
            }
            .accessibilityHidden(true)
        } else {
            // Split circle representing automatic light/dark switching.
            ZStack {
                Circle().fill(MobilePalette.swissZinc.canvas)
                Circle()
                    .trim(from: 0, to: 0.5)
                    .fill(MobilePalette.midnightSlate.canvas)
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: size + 2, height: size + 2)
            .overlay(Circle().strokeBorder(palette.borderStrong, lineWidth: 1))
            .accessibilityHidden(true)
        }
    }
}

// MARK: - Provider Brand Icons

enum MobileProviderKind: Equatable, Sendable {
    case claude
    case gemini
    case openAI

    /// Resolves the visual provider brand (Claude, Gemini/Antigravity, OpenAI/Codex) from agent or model metadata.
    static func resolve(agent: String? = nil, modelID: String? = nil, modelName: String? = nil) -> MobileProviderKind? {
        let normalizedAgent = agent?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if normalizedAgent == "claude" { return .claude }
        if normalizedAgent == "antigravity" || normalizedAgent == "gemini" { return .gemini }
        if normalizedAgent == "codex" || normalizedAgent == "openai" { return .openAI }

        let hint = "\(modelID ?? "") \(modelName ?? "")".lowercased()
        if hint.contains("claude") || hint.contains("opus") || hint.contains("sonnet") || hint.contains("haiku") {
            return .claude
        }
        if hint.contains("gemini") || hint.contains("antigravity") || hint.contains("neon") {
            return .gemini
        }
        if hint.contains("gpt") || hint.contains("codex") || hint.contains("o1") || hint.contains("o3") || hint.contains("o4") {
            return .openAI
        }
        return nil
    }
}

/// Vector brand mark matching `Sources/ContextDesk/AgentMark.swift` and `Web/src/components/ProviderIcon.tsx`.
struct MobileProviderIcon: View {
    let provider: MobileProviderKind
    var size: CGFloat = 12
    var tinted = false
    @Environment(\.mobilePalette) private var palette

    static let claudeColor = Color(.sRGB, red: 0xD9 / 255.0, green: 0x77 / 255.0, blue: 0x57 / 255.0, opacity: 1)

    var body: some View {
        Group {
            switch provider {
            case .claude:
                MobileBrandGlyph(glyph: MobileBrandGlyph.claude)
                    .fill(tinted ? AnyShapeStyle(Self.claudeColor) : AnyShapeStyle(.foreground))
            case .openAI:
                MobileBrandGlyph(glyph: MobileBrandGlyph.openAI)
                    .fill(.foreground)
            case .gemini:
                MobileBrandGlyph(glyph: MobileBrandGlyph.gemini)
                    .fill(tinted ? AnyShapeStyle(palette.accentDeep) : AnyShapeStyle(.foreground))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// 24x24 vector logo drawn from Simple Icons / Switchboard path data.
private struct MobileBrandGlyph: Shape {
    let glyph: Path

    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width, rect.height) / 24
        let transform = CGAffineTransform(translationX: rect.midX - 12 * scale, y: rect.midY - 12 * scale)
            .scaledBy(x: scale, y: scale)
        return glyph.applying(transform)
    }

    static let claude = parse("""
        M4.7144 15.9555 L9.4318 13.3084 L9.5108 13.0777 L9.4318 12.9502 L9.2011 12.9502 L8.4118 12.9016 L5.7162
        12.8287 L3.3787 12.7316 L1.1141 12.6102 L0.5434 12.4887 L0.0091 11.7845 L0.0637 11.4323 L0.5434 11.1105
        L1.2294 11.1713 L2.7473 11.2745 L5.024 11.4323 L6.6754 11.5295 L9.1222 11.7845 L9.5108 11.7845 L9.5654 11.6266
        L9.4318 11.5295 L9.3286 11.4323 L6.973 9.8356 L4.423 8.1477 L3.0874 7.1763 L2.3649 6.6845 L2.0006 6.2231
        L1.8428 5.2153 L2.4985 4.4928 L3.3788 4.5535 L3.6034 4.6142 L4.4959 5.3002 L6.4023 6.7756 L8.8916 8.6092
        L9.2559 8.9127 L9.4016 8.8095 L9.4198 8.7367 L9.2558 8.4634 L7.9019 6.0167 L6.4569 3.5274 L5.8134 2.4954
        L5.6434 1.876 C5.5827 1.621 5.5402 1.4086 5.5402 1.1475 L6.287 0.1335 L6.6997 0 L7.6954 0.1336 L8.1144 0.4978
        L8.7336 1.9125 L9.7354 4.1407 L11.2897 7.1703 L11.745 8.0688 L11.9879 8.9006 L12.0789 9.1556 L12.2368 9.1556
        L12.2368 9.0099 L12.3643 7.3039 L12.6011 5.2092 L12.8318 2.5135 L12.9107 1.7546 L13.2871 0.8439 L14.0339
        0.3521 L14.6167 0.6314 L15.0964 1.3174 L15.0296 1.7607 L14.7443 3.6124 L14.1857 6.5145 L13.8214 8.4574
        L14.0339 8.4574 L14.2768 8.2145 L15.2603 6.9092 L16.9117 4.8449 L17.6403 4.0253 L18.4903 3.1207 L19.0367
        2.6896 L20.0688 2.6896 L20.8278 3.8189 L20.4878 4.9846 L19.4253 6.3324 L18.5449 7.4738 L17.2821 9.1738
        L16.4928 10.5338 L16.5657 10.6431 L16.7539 10.6248 L19.6074 10.0178 L21.1495 9.7384 L22.9891 9.4227 L23.8209
        9.8113 L23.9119 10.2059 L23.5841 11.0134 L21.6171 11.4991 L19.3099 11.9605 L15.8735 12.7741 L15.831 12.8045
        L15.8796 12.8652 L17.4278 13.0109 L18.0896 13.0473 L19.7106 13.0473 L22.7281 13.272 L23.5173 13.794 L23.9909
        14.4316 L23.9119 14.9173 L22.6977 15.5366 L21.0584 15.148 L17.2334 14.2373 L15.9221 13.9094 L15.7399 13.9094
        L15.7399 14.0187 L16.8328 15.0873 L18.8363 16.8965 L21.3438 19.2279 L21.4713 19.8047 L21.1495 20.2601 L20.8095
        20.2115 L18.6056 18.554 L17.7556 17.8072 L15.831 16.1862 L15.7035 16.1862 L15.7035 16.3562 L16.1467 17.0058
        L18.4903 20.5272 L18.6117 21.6079 L18.4417 21.96 L17.8346 22.1725 L17.1667 22.0511 L15.7946 20.1265 L14.38
        17.959 L13.2386 16.0162 L13.0989 16.0952 L12.4249 23.3504 L12.1093 23.7207 L11.3807 24 L10.7736 23.5386
        L10.4518 22.7918 L10.7736 21.3165 L11.1622 19.3919 L11.4779 17.8619 L11.7632 15.9615 L11.9332 15.3301 L11.9211
        15.2876 L11.7814 15.3058 L10.3486 17.273 L8.169 20.2176 L6.4447 22.0632 L6.0319 22.2272 L5.3155 21.8568
        L5.3822 21.195 L5.783 20.6061 L8.169 17.5704 L9.6079 15.6884 L10.5369 14.6016 L10.5307 14.4437 L10.4761
        14.4437 L4.1376 18.5601 L3.0083 18.7058 L2.5226 18.2504 L2.5834 17.5037 L2.8141 17.2608 L4.7205 15.9494 Z
        """)

    static let openAI = parse("""
        M22.2819 9.8211 C22.8248 8.1862 22.6369 6.3967 21.7662 4.9103 C20.4571 2.6316 17.826 1.4595 15.2564 2.0103
        C13.8083 0.3995 11.6112 -0.3168 9.492 0.1311 C7.3728 0.5789 5.6533 2.1229 4.9807 4.1818 C3.2928 4.5279 1.836
        5.5847 0.983 7.0818 C-0.3404 9.3568 -0.0401 12.2267 1.7257 14.1784 C1.1808 15.8125 1.367 17.6022 2.2367
        19.0891 C3.5475 21.3686 6.1803 22.5406 8.7513 21.9892 C9.8948 23.277 11.5377 24.0097 13.2599 24 C15.8937
        24.0024 18.2271 22.3021 19.0317 19.7942 C20.7194 19.4475 22.176 18.3908 23.0294 16.8941 C24.3368 14.6231
        24.0351 11.7688 22.2819 9.8212 Z M13.2599 22.4292 C12.2086 22.4309 11.1903 22.0624 10.3835 21.3884 L10.5254
        21.308 L15.3037 18.5498 C15.5456 18.4079 15.6949 18.149 15.6964 17.8685 L15.6964 11.1316 L17.7164 12.3002
        C17.7367 12.3105 17.7508 12.3298 17.7544 12.3522 L17.7544 17.9348 C17.7491 20.4148 15.7399 22.424 13.2599
        22.4292 Z M3.5992 18.3038 C3.072 17.3934 2.8827 16.3263 3.0646 15.2901 L3.2066 15.3753 L7.9896 18.1335 C8.2306
        18.2749 8.5292 18.2749 8.7702 18.1335 L14.613 14.765 L14.613 17.0974 C14.6119 17.1219 14.5997 17.1445 14.5798
        17.1589 L9.74 19.9502 C7.5893 21.1891 4.8416 20.4525 3.5992 18.3038 Z M2.3408 7.8956 C2.8717 6.9794 3.7096
        6.2805 4.7063 5.9228 L4.7063 11.6 C4.7026 11.8793 4.8513 12.1386 5.0942 12.2765 L10.9086 15.6308 L8.8885
        16.7993 C8.8663 16.8111 8.8397 16.8111 8.8175 16.7993 L3.9872 14.0128 C1.8408 12.7686 1.1047 10.023 2.3408
        7.872 Z M18.9371 11.7514 L13.1038 8.364 L15.1192 7.2 C15.1414 7.1882 15.168 7.1882 15.1902 7.2 L20.0205 9.9913
        C21.5281 10.8612 22.3979 12.5234 22.2531 14.258 C22.1083 15.9926 20.975 17.4876 19.344 18.0955 L19.344 12.4183
        C19.3355 12.1397 19.1808 11.8863 18.937 11.7513 Z M20.9478 8.7283 L20.8058 8.6431 L16.0323 5.8613 C15.7898
        5.719 15.4894 5.719 15.2469 5.8613 L9.409 9.2297 L9.409 6.8974 C9.4065 6.8732 9.4174 6.8496 9.4374 6.8359
        L14.2677 4.0493 C15.779 3.1787 17.6573 3.2599 19.0877 4.2578 C20.5182 5.2556 21.2431 6.9903 20.9479 8.7093 Z
        M8.3065 12.863 L6.2865 11.6992 C6.266 11.6869 6.2521 11.6661 6.2485 11.6425 L6.2485 6.0742 C6.2508 4.3304
        7.2605 2.7449 8.8397 2.0054 C10.419 1.2659 12.2833 1.5056 13.6242 2.6205 L13.4822 2.701 L8.704 5.459 C8.4621
        5.6009 8.3128 5.8598 8.3113 6.1403 Z M9.4041 10.4976 L12.0061 8.9978 L14.613 10.4976 L14.613 13.497 L12.0156
        14.9967 L9.4089 13.497 Z
        """)

    static let gemini = parse("""
        M12 1.2 C12.9 7.1 16.9 11.1 22.8 12 C16.9 12.9 12.9 16.9 12 22.8 C11.1 16.9 7.1 12.9 1.2 12 C7.1 11.1 11.1 7.1 12 1.2 Z
        """)

    static func parse(_ data: String) -> Path {
        var path = Path()
        var command: Character = "M"
        var numbers: [CGFloat] = []
        func flush() {
            switch command {
            case "M" where numbers.count == 2: path.move(to: CGPoint(x: numbers[0], y: numbers[1]))
            case "L" where numbers.count == 2: path.addLine(to: CGPoint(x: numbers[0], y: numbers[1]))
            case "C" where numbers.count == 6:
                path.addCurve(to: CGPoint(x: numbers[4], y: numbers[5]),
                              control1: CGPoint(x: numbers[0], y: numbers[1]),
                              control2: CGPoint(x: numbers[2], y: numbers[3]))
            default: return
            }
            numbers.removeAll()
        }
        for token in data.split(whereSeparator: \.isWhitespace) {
            var text = Substring(token)
            if let first = text.first, first.isLetter {
                numbers.removeAll()
                command = first
                text = text.dropFirst()
                if first == "Z" { path.closeSubpath(); continue }
            }
            if let value = Double(text) { numbers.append(CGFloat(value)); flush() }
        }
        return path
    }
}
