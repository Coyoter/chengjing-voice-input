import SwiftUI
import AppKit
import ChengjingCore

public struct ChengjingPalette {
    public let paper: Color
    public let card: Color
    public let edge: Color
    public let ink: Color
    public let caption: Color
    public let marine: Color
    public let soft: Color
    public let track: Color
    public let selected: Color
    public let amber: Color
    public let mint: Color
    public let onMint: Color
    public let heroBase: Color
    public let heroText: Color
    public let attention: Color
    public let onHeroAlert: Color
    public let switchOn: Color
    public let isDark: Bool

    public static func resolved(for colorScheme: ColorScheme, highContrast: Bool = false) -> ChengjingPalette {
        if colorScheme == .dark {
            return ChengjingPalette(
                paper: Color(srgbHex: 0x111719),
                card: Color(srgbHex: 0x1B2326),
                edge: Color(srgbHex: highContrast ? 0x52656B : 0x303B3F),
                ink: Color(srgbHex: 0xEFF7F6),
                caption: Color(srgbHex: highContrast ? 0xC6D8DA : 0xA2B5B7),
                marine: Color(srgbHex: 0x76E3CD),
                soft: Color(srgbHex: 0x203E3C),
                track: Color(srgbHex: 0x10181B),
                selected: Color(srgbHex: 0x334347),
                amber: Color(srgbHex: 0xFFCE87),
                mint: Color(srgbHex: 0x8FF1D0),
                onMint: Color(srgbHex: 0x0B3735),
                heroBase: Color(srgbHex: 0x102F37),
                heroText: Color(srgbHex: 0xC7DEDF),
                attention: Color(srgbHex: 0xEBA151),
                onHeroAlert: Color(srgbHex: 0xFFCA85),
                switchOn: Color(srgbHex: 0x078776),
                isDark: true
            )
        } else {
            return ChengjingPalette(
                paper: Color(srgbHex: 0xF4F6F6),
                card: Color(srgbHex: 0xFFFFFF),
                edge: Color(srgbHex: highContrast ? 0x99B0B2 : 0xDFE6E6),
                ink: Color(srgbHex: 0x14292D),
                caption: Color(srgbHex: highContrast ? 0x3E5256 : 0x607377),
                marine: Color(srgbHex: 0x006E64),
                soft: Color(srgbHex: 0xDFF3EE),
                track: Color(srgbHex: 0xE8EEEE),
                selected: Color(srgbHex: 0xFFFFFF),
                amber: Color(srgbHex: 0x88510B),
                mint: Color(srgbHex: 0x8FF1D0),
                onMint: Color(srgbHex: 0x0B3735),
                heroBase: Color(srgbHex: 0x102F37),
                heroText: Color(srgbHex: 0xC7DEDF),
                attention: Color(srgbHex: 0xEBA151),
                onHeroAlert: Color(srgbHex: 0xFFCA85),
                switchOn: Color(srgbHex: 0x078776),
                isDark: false
            )
        }
    }
}

extension Color {
    /// Strict sRGB 6-digit hex constructor matching Spec §04.1.
    public init(srgbHex hex: UInt32, opacity: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: opacity)
    }
}

extension AppearancePreference {
    public var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }

    public var swiftUIColorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}
