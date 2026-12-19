import AppKit
import SwiftUI

enum ThemeStyle: String, CaseIterable, Identifiable {
    case pullyard, system
    var id: String { rawValue }

    var title: String {
        switch self {
        case .pullyard: return "PullYard"
        case .system: return "System"
        }
    }
}

enum ColorMode: String, CaseIterable, Identifiable {
    case graphite, classic, tide, signals, fleet
    var id: String { rawValue }

    var title: String {
        switch self {
        case .graphite: return "Graphite"
        case .classic: return "Classic"
        case .tide: return "Tide"
        case .signals: return "Signals"
        case .fleet: return "Fleet"
        }
    }

    func preview(dark: Bool) -> [UInt32] {
        switch self {
        case .graphite: return dark ? [0x0B0C10, 0x0F1116, 0x5BB8EC, 0xEE6F5F, 0x5DBE8A] : [0xEEF0F3, 0xFAFBFC, 0x1F74AD, 0xD8513F, 0x2E8A57]
        case .classic: return dark ? [0x0A0F1B, 0x0E1526, 0x5BB8EC, 0x9D8CF0, 0x56C2B0] : [0xEFECE5, 0xF7F5F0, 0x2A8BC8, 0x6B55D6, 0x23877A]
        case .tide: return dark ? [0x08101A, 0x0B141D, 0x5BB8EC, 0x7DD3FC, 0x5DBE8A] : [0xE2ECF4, 0xF5F9FC, 0x1F74AD, 0x1F7FB8, 0x2E8A57]
        case .signals: return dark ? [0x0B0C10, 0x0F1116, 0xE8B44C, 0xEE6F5F, 0x9C8FE0] : [0xEEF0F3, 0xFAFBFC, 0xB7791F, 0xD8513F, 0x6A57C8]
        case .fleet: return dark ? [0x0B0C10, 0x0F1116, 0x56C2B0, 0xD08BC6, 0x8C97E8] : [0xEEF0F3, 0xFAFBFC, 0x23877A, 0x9A4A8E, 0x4E5BC4]
        }
    }

    var detail: String {
        switch self {
        case .graphite: return "Neutral surfaces, colour only for status."
        case .classic: return "The original navy look with colour-coded sections."
        case .tide: return "A sea tint runs through surfaces, selection and the sidebar."
        case .signals: return "Each section and pull request state keeps its own colour."
        case .fleet: return "Every repository gets its own colour wherever it appears."
        }
    }
}

/// How much Liquid Glass the window chrome uses on macOS 26 and later.
/// `.off` keeps the flat, opaque surfaces of earlier releases.
enum GlassLevel: String, CaseIterable, Identifiable {
    case off, regular, clear
    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: return "Off"
        case .regular: return "Regular"
        case .clear: return "Clear"
        }
    }
}

enum AppearanceMode: String, CaseIterable, Identifiable {
    case auto, light, dark
    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "Match system"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .auto: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255, blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
    }
}

enum Theme {
    static let styleKey = "theme.style"
    static let appearanceKey = "theme.appearance"
    static let colorModeKey = "theme.colorMode"
    static let glassKey = "theme.glass"

    nonisolated(unsafe) static var style: ThemeStyle = ThemeStyle(rawValue: UserDefaults.standard.string(forKey: styleKey) ?? "") ?? .pullyard
    static var isBrand: Bool { style == .pullyard }
    nonisolated(unsafe) static var colorMode: ColorMode = ColorMode(rawValue: UserDefaults.standard.string(forKey: colorModeKey) ?? "") ?? .graphite
    static var isTide: Bool { isBrand && colorMode == .tide }
    static var isClassic: Bool { isBrand && colorMode == .classic }
    static var isSignals: Bool { isBrand && colorMode == .signals }
    static var isFleet: Bool { isBrand && colorMode == .fleet }
    // MARK: Custom colours (Settings › Appearance › Custom colours)
    static let customEnabledKey = "theme.custom.enabled"
    static let customBackdropKey = "theme.custom.backdrop"   // "RRGGBB,RRGGBB,RRGGBB"
    static let customAccentKey = "theme.custom.accent"       // "RRGGBB"
    nonisolated(unsafe) static var customEnabled = false
    nonisolated(unsafe) static var customBackdrop: [UInt32] = []
    nonisolated(unsafe) static var customAccent: UInt32?

    /// Reads the custom colour settings into the statics the colour providers use.
    static func loadCustomColours(enabled: Bool, backdrop: String, accent: String) {
        customEnabled = enabled
        let parsed = backdrop.split(separator: ",").compactMap { UInt32($0.trimmingCharacters(in: .whitespaces), radix: 16) }
        customBackdrop = parsed.count == 3 ? parsed : []
        customAccent = enabled ? UInt32(accent, radix: 16) : nil
    }

    nonisolated(unsafe) static var glass: GlassLevel = GlassLevel(rawValue: UserDefaults.standard.string(forKey: glassKey) ?? "") ?? .off
    /// Glass chrome is drawn: the user has not turned it off and the OS supports it.
    /// Views still check `accessibilityReduceTransparency` themselves (see `GlassChrome`).
    static var usesGlass: Bool { glass != .off && GlassSupport.isAvailable }

    static var appearance: AppearanceMode {
        AppearanceMode(rawValue: UserDefaults.standard.string(forKey: appearanceKey) ?? "") ?? .auto
    }

    /// Keeps an accent readable on the app's surfaces: lifts it toward white when too dark in
    /// dark mode, deepens it toward black when too light in light mode. Hue is kept.
    static func readable(_ color: NSColor, dark: Bool) -> NSColor {
        guard let c = color.usingColorSpace(.sRGB) else { return color }
        let lum = 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent
        if dark, lum < 0.42 {
            return c.blended(withFraction: min(0.8, (0.42 - lum) / max(0.01, 1 - lum) + 0.08), of: .white) ?? c
        }
        if !dark, lum > 0.55 {
            return c.blended(withFraction: min(0.7, (lum - 0.55) / max(0.01, lum) + 0.08), of: .black) ?? c
        }
        return c
    }

    /// Accent fills carry white text: never too light, never invisible-black.
    static func readableFill(_ color: NSColor) -> NSColor {
        guard let c = color.usingColorSpace(.sRGB) else { return color }
        let lum = 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent
        if lum > 0.5 { return c.blended(withFraction: 0.35, of: .black) ?? c }
        if lum < 0.12 { return c.blended(withFraction: 0.25, of: .white) ?? c }
        return c
    }

    @MainActor
    static func applyAppearance() {
        NSApp.appearance = appearance.nsAppearance
        // Under glass the main window draws a translucent backdrop (see WindowGlassBackground);
        // the opaque window colour stays underneath as the live-resize / Reduce Transparency
        // fallback, and the title bar loses its hairline so the backdrop runs through it.
        let glass = usesGlass && !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        for window in NSApp.windows where window.styleMask.contains(.titled) && !(window is NSPanel) {
            window.backgroundColor = NSColor.syWindow
            guard window.identifier?.rawValue.hasPrefix("main") == true else { continue }
            if glass {
                window.titlebarSeparatorStyle = .none
            } else if window.titlebarSeparatorStyle == .none {
                window.titlebarSeparatorStyle = .automatic
            }
        }
    }

    fileprivate static func color(_ name: String, light: NSColor, dark: NSColor, system: NSColor, systemDark: NSColor? = nil, contrastLight: NSColor? = nil, contrastDark: NSColor? = nil, alts: [ColorMode: (light: NSColor, dark: NSColor)] = [:]) -> NSColor {
        NSColor(name: NSColor.Name("sy." + name)) { appearance in
            let isDarkAppearance = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            if let hex = customAccent, ["accent", "link", "sky", "accentFill"].contains(name) {
                let base = NSColor(hex: hex)
                // Fill keeps contrast for white text; light mode deepens the accent a step.
                if name == "accentFill" { return Theme.readableFill(base.blended(withFraction: 0.18, of: .black) ?? base) }
                return Theme.readable(isDarkAppearance ? base : (base.blended(withFraction: 0.25, of: .black) ?? base), dark: isDarkAppearance)
            }
            if !isBrand, name == "accentFill" {
                return Theme.readableFill(system.usingColorSpace(.sRGB) ?? system)
            }
            if !isBrand, ["accent", "link", "sky"].contains(name) {
                // System style uses the macOS accent; Graphite (or any very dark/light accent) would
                // vanish on the matching background, so keep it readable.
                return Theme.readable(system.usingColorSpace(.sRGB) ?? system, dark: isDarkAppearance)
            }
            guard isBrand else {
                // The System style keeps native colours, except its dark surfaces, which use deeper neutral greys.
                if let systemDark, appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua { return systemDark }
                return system
            }
            let alt = alts[colorMode]
            switch appearance.bestMatch(from: [.accessibilityHighContrastDarkAqua, .accessibilityHighContrastAqua, .darkAqua, .aqua]) {
            case .accessibilityHighContrastDarkAqua?: return contrastDark ?? alt?.dark ?? dark
            case .accessibilityHighContrastAqua?: return contrastLight ?? alt?.light ?? light
            case .darkAqua?: return alt?.dark ?? dark
            default: return alt?.light ?? light
            }
        }
    }

    fileprivate static func color(_ name: String, light: UInt32, dark: UInt32, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1, system: NSColor, systemDark: UInt32? = nil, contrast: Contrast = .same, alts: [ColorMode: Alt] = [:]) -> NSColor {
        let l = NSColor(hex: light, alpha: lightAlpha), d = NSColor(hex: dark, alpha: darkAlpha)
        let sd = systemDark.map { NSColor(hex: $0) }
        let resolved = alts.mapValues { (light: NSColor(hex: $0.light, alpha: $0.lightAlpha ?? lightAlpha), dark: NSColor(hex: $0.dark, alpha: $0.darkAlpha ?? darkAlpha)) }
        switch contrast {
        case .same:
            return color(name, light: l, dark: d, system: system, systemDark: sd, alts: resolved)
        case .strongerLine:
            return color(name, light: l, dark: d, system: system, systemDark: sd, contrastLight: NSColor(hex: light, alpha: min(1, lightAlpha * 2)), contrastDark: NSColor(hex: dark, alpha: min(1, darkAlpha * 2)), alts: resolved)
        case .hex(let hl, let hd):
            return color(name, light: l, dark: d, system: system, systemDark: sd, contrastLight: NSColor(hex: hl), contrastDark: NSColor(hex: hd), alts: resolved)
        }
    }

    struct Alt {
        let light: UInt32
        let dark: UInt32
        var lightAlpha: CGFloat?
        var darkAlpha: CGFloat?

        init(_ light: UInt32, _ dark: UInt32, lightAlpha: CGFloat? = nil, darkAlpha: CGFloat? = nil) {
            self.light = light
            self.dark = dark
            self.lightAlpha = lightAlpha
            self.darkAlpha = darkAlpha
        }
    }

    enum Contrast {
        case same, strongerLine, hex(UInt32, UInt32)
    }
}

extension NSColor {
    static let syWindow = Theme.color("window", light: 0xF5F6F8, dark: 0x0F1116, system: .windowBackgroundColor, systemDark: 0x161616, alts: [.classic: Theme.Alt(0xF7F5F0, 0x0C1220), .tide: Theme.Alt(0xEDF3F8, 0x0B141D)])
    static let sySidebar = Theme.color("sidebar", light: 0xEEF0F3, dark: 0x0B0C10, system: .clear, systemDark: 0x1C1C1B, alts: [.classic: Theme.Alt(0xEFECE5, 0x0A0F1B), .tide: Theme.Alt(0xE2ECF4, 0x08101A)])
    static let syList = Theme.color("list", light: 0xFAFBFC, dark: 0x0F1116, system: .clear, systemDark: 0x191919, alts: [.classic: Theme.Alt(0xF3F1EC, 0x0E1526), .tide: Theme.Alt(0xF5F9FC, 0x0B141D)])
    static let syPanel = Theme.color("panel", light: 0xFFFFFF, dark: 0x121419, system: .clear, systemDark: 0x161616, alts: [.classic: Theme.Alt(0xFDFCFA, 0x101828), .tide: Theme.Alt(0xFFFFFF, 0x0E1822)])
    static let syRaised = Theme.color("raised", light: 0xFFFFFF, dark: 0x191C22, system: .controlBackgroundColor, systemDark: 0x252524, alts: [.classic: Theme.Alt(0xFFFFFF, 0x152036), .tide: Theme.Alt(0xFFFFFF, 0x15212D)])
    static let sySunken = Theme.color("sunken", light: 0xF0F2F5, dark: 0x0B0C10, system: .textBackgroundColor, systemDark: 0x111111, alts: [.classic: Theme.Alt(0xF1EEE8, 0x0A101C), .tide: Theme.Alt(0xE8F0F6, 0x08101A)])
    static let syBar = Theme.color("bar", light: 0xF3F4F7, dark: 0x121419, system: .windowBackgroundColor, systemDark: 0x161616, alts: [.classic: Theme.Alt(0xF5F3EE, 0x111A2C), .tide: Theme.Alt(0xEAF1F7, 0x0E1822)])
    static let syLine = Theme.color("line", light: 0x14171F, dark: 0xE8EAF0, lightAlpha: 0.09, darkAlpha: 0.08, system: .separatorColor, contrast: .strongerLine, alts: [.classic: Theme.Alt(0x1A2333, 0xA0AEC4, lightAlpha: 0.12, darkAlpha: 0.14), .tide: Theme.Alt(0x1F4A6E, 0x9CC8EC, lightAlpha: 0.11, darkAlpha: 0.09)])
    static let syLineStrong = Theme.color("lineStrong", light: 0x14171F, dark: 0xE8EAF0, lightAlpha: 0.16, darkAlpha: 0.15, system: .separatorColor, contrast: .strongerLine, alts: [.classic: Theme.Alt(0x1A2333, 0xA0AEC4, lightAlpha: 0.20, darkAlpha: 0.22), .tide: Theme.Alt(0x1F4A6E, 0x9CC8EC, lightAlpha: 0.19, darkAlpha: 0.16)])

    static let syText = Theme.color("text", light: 0x14171F, dark: 0xECEEF2, system: .labelColor, alts: [.classic: Theme.Alt(0x1A2333, 0xE6EBF2), .tide: Theme.Alt(0x121A24, 0xE9EEF4)])
    static let syMuted = Theme.color("muted", light: 0x4E5563, dark: 0xA3A8B4, system: .secondaryLabelColor, contrast: .hex(0x3A404C, 0xC2C6CF), alts: [.classic: Theme.Alt(0x5F6B7E, 0x8693A8), .tide: Theme.Alt(0x4A5568, 0xA0ABBB)])
    static let syDim = Theme.color("dim", light: 0x5D6577, dark: 0x80869A, system: .tertiaryLabelColor, contrast: .hex(0x3A404C, 0xC2C6CF), alts: [.classic: Theme.Alt(0x646C80, 0x7D899F), .tide: Theme.Alt(0x5A6679, 0x7D899B)])

    static let syAccent = Theme.color("accent", light: 0x1F74AD, dark: 0x5BB8EC, system: .controlAccentColor, alts: [.classic: Theme.Alt(0x2A8BC8, 0x5BB8EC)])
    static let syLink = Theme.color("link", light: 0x1F6FA3, dark: 0x5BB8EC, system: .linkColor)
    static let sySky = Theme.color("sky", light: 0x1F7FB8, dark: 0x5BB8EC, system: .systemBlue)
    static let syViolet = Theme.color("violet", light: 0x6A57C8, dark: 0x9C8FE0, system: NSColor(srgbRed: 0.55, green: 0.36, blue: 0.9, alpha: 1), alts: [.classic: Theme.Alt(0x6B55D6, 0x9D8CF0)])
    static let syCoral = Theme.color("coral", light: 0xD8513F, dark: 0xEE6F5F, system: .systemPink)
    static let syCoralInk = Theme.color("coralInk", light: 0xB8412F, dark: 0xEE6F5F, system: .systemPink)
    static let syCoralFill = Theme.color("coralFill", light: 0xC24533, dark: 0xC24533, system: .systemPink)
    static let syOnCoral = Theme.color("onCoral", light: 0xFFFFFF, dark: 0xFFFFFF, system: .white)
    static let syGreen = Theme.color("green", light: 0x2E8A57, dark: 0x5DBE8A, system: NSColor(srgbRed: 0.12, green: 0.6, blue: 0.27, alpha: 1))
    static let syRed = Theme.color("red", light: 0xC2412F, dark: 0xE8746A, system: NSColor(srgbRed: 0.85, green: 0.2, blue: 0.22, alpha: 1))
    static let syAmber = Theme.color("amber", light: 0xB7791F, dark: 0xE8B44C, system: NSColor(srgbRed: 0.8, green: 0.6, blue: 0.1, alpha: 1))
    static let syAmberInk = Theme.color("amberInk", light: 0x9A6416, dark: 0xE8B44C, system: NSColor(srgbRed: 0.6, green: 0.4, blue: 0.08, alpha: 1))
    static let syHarborLine = Theme.color("harborLine", light: 0x1F6FA3, dark: 0x7DD3FC, lightAlpha: 0.22, darkAlpha: 0.20, system: NSColor.controlAccentColor.withAlphaComponent(0.2))
    static let syWake = Theme.color("wake", light: 0x1F6FA3, dark: 0x7DD3FC, lightAlpha: 0.55, darkAlpha: 0.75, system: NSColor.controlAccentColor.withAlphaComponent(0.6))
    static let syTeal = Theme.color("teal", light: 0x23877A, dark: 0x56C2B0, system: .systemTeal)
    static let syIndigo = Theme.color("indigo", light: 0x4E5BC4, dark: 0x8C97E8, system: .systemIndigo)
    static let syPlum = Theme.color("plum", light: 0x9A4A8E, dark: 0xD08BC6, system: .systemPink)
    static let sySand = Theme.color("sand", light: 0x806A47, dark: 0xC8B08A, system: .systemBrown)
    static let sySlate = Theme.color("slate", light: 0x6B7280, dark: 0x959AA8, system: .systemGray, alts: [.classic: Theme.Alt(0x6B7486, 0x939CB0)])

    static let syAddBG = Theme.color("addBG", light: 0x2E8A57, dark: 0x5DBE8A, lightAlpha: 0.11, darkAlpha: 0.10, system: NSColor.systemGreen.withAlphaComponent(0.14))
    static let syDelBG = Theme.color("delBG", light: 0xC2412F, dark: 0xE8746A, lightAlpha: 0.10, darkAlpha: 0.11, system: NSColor.systemRed.withAlphaComponent(0.14))
    static let syHunkBG = Theme.color("hunkBG", light: 0x1F7FB8, dark: 0x5BB8EC, lightAlpha: 0.08, darkAlpha: 0.08, system: NSColor.controlAccentColor.withAlphaComponent(0.08))
    static let syAddWord = Theme.color("addWord", light: 0x2E8A57, dark: 0x5DBE8A, lightAlpha: 0.26, darkAlpha: 0.28, system: NSColor.systemGreen.withAlphaComponent(0.3))
    static let syDelWord = Theme.color("delWord", light: 0xC2412F, dark: 0xE8746A, lightAlpha: 0.22, darkAlpha: 0.28, system: NSColor.systemRed.withAlphaComponent(0.3))
    static let syAddText = Theme.color("addText", light: 0x1E5A3A, dark: 0xC2E9D2, system: .textColor)
    static let syDelText = Theme.color("delText", light: 0x7A2A20, dark: 0xF3C4BE, system: .textColor)
    static let syHunkText = Theme.color("hunkText", light: 0x1F6E9E, dark: 0x8CCBEE, system: .secondaryLabelColor)
    static let syGutter = Theme.color("gutter", light: 0x6B7280, dark: 0x7A8093, system: .tertiaryLabelColor, contrast: .hex(0x3A404C, 0xC2C6CF), alts: [.classic: Theme.Alt(0x687084, 0x7D899F)])

    static let syAccentFill = Theme.color("accentFill", light: 0x1D70A6, dark: 0x1D70A6, system: .controlAccentColor)
    static let syGreenFill = Theme.color("greenFill", light: 0x2B7F50, dark: 0x2B7F50, system: .systemGreen)
    static let syVioletFill = Theme.color("violetFill", light: 0x5E48C8, dark: 0x5E48C8, system: .systemPurple)
    static let syRedFill = Theme.color("redFill", light: 0xB23A2A, dark: 0xB23A2A, system: .systemRed)
    static let sySlateFill = Theme.color("slateFill", light: 0x5B6476, dark: 0x5B6476, system: .systemGray)
    static let syOnAccent = Theme.color("onAccent", light: 0xFFFFFF, dark: 0xFFFFFF, system: .white)
    static let syHover = Theme.color("hover", light: 0x14171F, dark: 0xECEEF2, lightAlpha: 0.04, darkAlpha: 0.045, system: NSColor.labelColor.withAlphaComponent(0.05), alts: [.classic: Theme.Alt(0x1A2333, 0xE6EBF2, lightAlpha: 0.04, darkAlpha: 0.05), .tide: Theme.Alt(0x1F74AD, 0x5BB8EC, lightAlpha: 0.05, darkAlpha: 0.06)])
    static let sySelected = Theme.color("selected", light: 0x14171F, dark: 0xECEEF2, lightAlpha: 0.065, darkAlpha: 0.075, system: NSColor.labelColor.withAlphaComponent(0.08), alts: [.classic: Theme.Alt(0x1A2333, 0xE6EBF2, lightAlpha: 0.07, darkAlpha: 0.08), .tide: Theme.Alt(0x1F74AD, 0x5BB8EC, lightAlpha: 0.13, darkAlpha: 0.17)])
}

extension Color {
    static let syWindow = Color(nsColor: .syWindow)
    static let sySidebar = Color(nsColor: .sySidebar)
    static let syList = Color(nsColor: .syList)
    static let syPanel = Color(nsColor: .syPanel)
    static let syRaised = Color(nsColor: .syRaised)
    static let sySunken = Color(nsColor: .sySunken)
    static let syBar = Color(nsColor: .syBar)
    static let syLine = Color(nsColor: .syLine)
    static let syLineStrong = Color(nsColor: .syLineStrong)
    static let syText = Color(nsColor: .syText)
    static let syMuted = Color(nsColor: .syMuted)
    static var syAgentAccent: Color { Theme.isBrand ? .syCoral : .accentColor }
    static var syAgentFill: Color { Theme.isBrand ? .syCoralFill : .accentColor }
    static let syDim = Color(nsColor: .syDim)
    static let syAccent = Color(nsColor: .syAccent)
    static let syLink = Color(nsColor: .syLink)
    static let sySky = Color(nsColor: .sySky)
    static let syViolet = Color(nsColor: .syViolet)
    static let syCoral = Color(nsColor: .syCoral)
    static let syCoralInk = Color(nsColor: .syCoralInk)
    static let syCoralFill = Color(nsColor: .syCoralFill)
    static let syOnCoral = Color(nsColor: .syOnCoral)
    static let syGreen = Color(nsColor: .syGreen)
    static let syRed = Color(nsColor: .syRed)
    static let syAmber = Color(nsColor: .syAmber)
    static let syAmberInk = Color(nsColor: .syAmberInk)
    static let syHarborLine = Color(nsColor: .syHarborLine)
    static let syWake = Color(nsColor: .syWake)
    static let syTeal = Color(nsColor: .syTeal)
    static let syIndigo = Color(nsColor: .syIndigo)
    static let sySlate = Color(nsColor: .sySlate)
    static let syPlum = Color(nsColor: .syPlum)
    static let sySand = Color(nsColor: .sySand)
    static let syAddBG = Color(nsColor: .syAddBG)
    static let syDelBG = Color(nsColor: .syDelBG)
    static let syAccentFill = Color(nsColor: .syAccentFill)
    static let syGreenFill = Color(nsColor: .syGreenFill)
    static let syVioletFill = Color(nsColor: .syVioletFill)
    static let syRedFill = Color(nsColor: .syRedFill)
    static let sySlateFill = Color(nsColor: .sySlateFill)
    static let syOnAccent = Color(nsColor: .syOnAccent)
    static let syHover = Color(nsColor: .syHover)
    static let sySelected = Color(nsColor: .sySelected)
}

enum RepoHue {
    static let palette: [Color] = [.syTeal, .syIndigo, .syViolet, .syPlum, .sySand]

    static func color(for repo: String) -> Color {
        let key = (repo.split(separator: "/").last.map(String.init) ?? repo).lowercased()
        var hash: UInt32 = 5381
        for byte in key.utf8 { hash = (hash &<< 5) &+ hash &+ UInt32(byte) }
        return palette[Int(hash % UInt32(palette.count))]
    }
}

struct RepoSwatch: View {
    let repo: String
    var size: CGFloat = 8

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
            .fill(RepoHue.color(for: repo))
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

enum Space {
    static let xxs: CGFloat = 2
    static let xs: CGFloat = 4
    static let s: CGFloat = 6
    static let m: CGFloat = 8
    static let l: CGFloat = 12
    static let xl: CGFloat = 16
    static let xxl: CGFloat = 24
}

enum Radius {
    static let xs: CGFloat = 4
    static let s: CGFloat = 6
    static let m: CGFloat = 8
    static let card: CGFloat = 10
    static let l: CGFloat = 12
    static let xl: CGFloat = 16
}

enum Tint {
    static let subtle = 0.06
    static let banner = 0.08
    static let chip = 0.12
    static let tile = 0.14
    static let strong = 0.22
}

enum Elevation {
    case popover, floating, sheet

    var radius: CGFloat {
        switch self {
        case .popover: return 4
        case .floating: return 8
        case .sheet: return 16
        }
    }

    var y: CGFloat {
        switch self {
        case .popover: return 1
        case .floating: return 2
        case .sheet: return 6
        }
    }

    var opacity: Double {
        switch self {
        case .popover: return 0.10
        case .floating: return 0.16
        case .sheet: return 0.22
        }
    }
}

@Observable
final class TextZoom {
    static let shared = TextZoom()
    static let key = "text.zoom"
    static let levels: [CGFloat] = [0.8, 0.9, 1, 1.1, 1.2, 1.3, 1.4, 1.5]

    private(set) var scale: CGFloat
    @ObservationIgnored private var fonts: [Font.TextStyle: Font] = [:]
    @ObservationIgnored private var keyMonitor: Any?

    private init() {
        let saved = UserDefaults.standard.double(forKey: Self.key)
        scale = saved == 0 ? 1 : Self.levels.min { abs($0 - saved) < abs($1 - saved) } ?? 1
    }

    var canZoomIn: Bool { scale < Self.levels[Self.levels.count - 1] - 0.001 }
    var canZoomOut: Bool { scale > Self.levels[0] + 0.001 }
    var isDefault: Bool { abs(scale - 1) < 0.001 }

    func zoomIn() { set(Self.levels.first { $0 > scale + 0.001 } ?? scale) }
    func zoomOut() { set(Self.levels.last { $0 < scale - 0.001 } ?? scale) }
    func reset() { set(1) }
    func setScale(_ value: CGFloat) { set(Self.levels.min { abs($0 - value) < abs($1 - value) } ?? 1) }

    func installEqualsShortcut() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command, event.charactersIgnoringModifiers == "=" else { return event }
            zoomIn()
            return nil
        }
    }

    private func set(_ value: CGFloat) {
        guard abs(value - scale) > 0.001 else { return }
        fonts.removeAll()
        scale = value
        UserDefaults.standard.set(Double(value), forKey: Self.key)
    }

    func font(_ style: Font.TextStyle) -> Font {
        let current = scale
        if let f = fonts[style] { return f }
        let d = NSFontDescriptor.preferredFontDescriptor(forTextStyle: style.nsStyle)
        let size = Self.size(d.pointSize, at: current)
        let f = Font(NSFont(descriptor: d, size: size) ?? .systemFont(ofSize: size))
        fonts[style] = f
        return f
    }

    func size(_ base: CGFloat) -> CGFloat { Self.size(base, at: scale) }

    static func size(_ base: CGFloat, at scale: CGFloat) -> CGFloat { (base * scale * 2).rounded() / 2 }
}

private extension Font.TextStyle {
    var nsStyle: NSFont.TextStyle {
        switch self {
        case .largeTitle: return .largeTitle
        case .title: return .title1
        case .title2: return .title2
        case .title3: return .title3
        case .headline: return .headline
        case .subheadline: return .subheadline
        case .callout: return .callout
        case .footnote: return .footnote
        case .caption: return .caption1
        case .caption2: return .caption2
        default: return .body
        }
    }
}

extension Font {
    static var syLargeTitle: Font { TextZoom.shared.font(.largeTitle) }
    static var syTitle: Font { TextZoom.shared.font(.title) }
    static var syTitle2: Font { TextZoom.shared.font(.title2) }
    static var syTitle3: Font { TextZoom.shared.font(.title3) }
    static var syHeadline: Font { TextZoom.shared.font(.headline) }
    static var sySubheadline: Font { TextZoom.shared.font(.subheadline) }
    static var syBody: Font { TextZoom.shared.font(.body) }
    static var syCallout: Font { TextZoom.shared.font(.callout) }
    static var syFootnote: Font { TextZoom.shared.font(.footnote) }
    static var syCaption: Font { TextZoom.shared.font(.caption) }
    static var syCaption2: Font { TextZoom.shared.font(.caption2) }

    static func sy(size: CGFloat, weight: Font.Weight? = nil, design: Font.Design? = nil) -> Font {
        .system(size: TextZoom.shared.size(size), weight: weight, design: design)
    }

    static func syIcon(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
        .system(size: TextZoom.shared.size(size), weight: weight)
    }
}

enum Surface {
    case sidebar, list, panel, raised, sunken, bar

    var color: Color {
        switch self {
        case .sidebar: return .sySidebar
        case .list: return .syList
        case .panel: return .syPanel
        case .raised: return .syRaised
        case .sunken: return .sySunken
        case .bar: return .syBar
        }
    }
}

struct SurfaceBackground: ViewModifier {
    let surface: Surface
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    /// Base surfaces that a glass container already paints (glass panel or content layer).
    private var paintedByGlass: Bool {
        switch surface {
        case .panel, .list, .sidebar, .bar: return true
        case .raised, .sunken: return false
        }
    }

    func body(content: Content) -> some View {
        if paintedByGlass, GlassChrome.isActive(reduceTransparency: reduceTransparency) {
            // Under glass the container draws this layer; an opaque fill here would cover it.
            content.scrollContentBackground(.hidden)
        } else if Theme.isBrand || scheme == .dark {
            content.scrollContentBackground(.hidden).background(surface.color)
        } else {
            content
        }
    }
}

struct CardStyle: ViewModifier {
    var radius: CGFloat = Radius.card
    var fill: Color = .syRaised

    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: radius).fill(fill))
    }
}

extension View {
    func surface(_ s: Surface) -> some View { modifier(SurfaceBackground(surface: s)) }
    func card(radius: CGFloat = Radius.card, fill: Color = .syRaised) -> some View { modifier(CardStyle(radius: radius, fill: fill)) }
    func elevation(_ e: Elevation) -> some View { shadow(color: .black.opacity(e.opacity), radius: e.radius, y: e.y) }
}

struct IconTile: View {
    let systemImage: String
    let color: Color
    var size: CGFloat = 20

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: size * 0.55, weight: .medium))
            .foregroundStyle(color)
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: max(4, size * 0.25), style: .continuous).fill(Color.syText.opacity(0.06)))
            .accessibilityHidden(true)
    }
}

struct ChipView: View {
    let text: String
    var color: Color = .syMuted
    var icon: String?
    var mono = false

    var body: some View {
        HStack(spacing: 4) {
            if let icon { Image(systemName: icon).imageScale(.small) }
            Text(text).lineLimit(1).truncationMode(.middle)
        }
        .font(mono ? .syCaption.monospaced() : .syCaption.weight(.medium))
        .foregroundStyle(color)
        .padding(.horizontal, 6)
        .padding(.vertical, Space.xxs)
        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(color.opacity(Tint.banner)))
        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(color.opacity(Tint.chip), lineWidth: 1))
    }
}
