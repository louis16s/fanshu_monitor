import SwiftUI

struct MonitorPalette {
    let colorScheme: ColorScheme

    private var isDark: Bool {
        colorScheme == .dark
    }

    var primaryText: Color {
        isDark ? Color.white.opacity(0.96) : Color(hex: 0x171D2A)
    }

    var valueText: Color {
        isDark ? Color.white.opacity(0.90) : Color(hex: 0x2F3747)
    }

    var secondaryText: Color {
        isDark ? Color.white.opacity(0.82) : Color(hex: 0x465164)
    }

    var captionText: Color {
        isDark ? Color.white.opacity(0.68) : Color(hex: 0x5A6475)
    }

    var trackFill: Color {
        isDark ? Color.white.opacity(0.08) : Color(hex: 0x3C485A).opacity(0.08)
    }

    func signalTint(for bars: UInt64) -> Color {
        switch bars {
        case 1: Color(hex: isDark ? 0xFF6B63 : 0xD8323C)
        case 2: Color(hex: isDark ? 0xFF994C : 0xCA570F)
        case 3: Color(hex: isDark ? 0xFFD052 : 0xA77A00)
        case 4: Color(hex: isDark ? 0xA2DF5C : 0x59890D)
        case 5: Color(hex: isDark ? 0x41D99C : 0x008259)
        default: trackFill
        }
    }

    func liveDot(for loadLevel: MenuBarComputeLoadLevel) -> Color {
        Color(nsColor: loadLevel.coreColor(darkMode: isDark))
    }

    var displayTint: Color {
        Color(hex: 0xA855F7)
    }

    func rowGlassTint(for kind: MonitorKind) -> Color {
        neutralGlassTint
    }

    func rowSeparator(for kind: MonitorKind) -> Color {
        neutralSeparator
    }

    var displayGlassTint: Color {
        neutralGlassTint
    }

    var displaySeparator: Color {
        neutralSeparator
    }

    var displayBadgeFill: Color {
        displayTint.opacity(isDark ? 0.18 : 0.10)
    }

    func badgeFill(for kind: MonitorKind) -> Color {
        moduleTint(for: kind).opacity(isDark ? 0.20 : 0.12)
    }

    var neutralGlassTint: Color {
        Color(hex: 0x7A91B4).opacity(isDark ? 0.12 : 0.06)
    }

    var neutralSeparator: Color {
        Color(hex: 0x7A91B4).opacity(isDark ? 0.22 : 0.14)
    }

    func moduleTint(for kind: MonitorKind) -> Color {
        switch kind {
        case .cpu:
            Color(hex: 0xF97316)
        case .gpu:
            Color(hex: 0x06B6D4)
        case .memory:
            Color(hex: 0x22C55E)
        case .battery:
            Color(hex: 0x84CC16)
        case .codex:
            Color(hex: 0xEC4899)
        }
    }

}

extension Color {
    init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }
}
