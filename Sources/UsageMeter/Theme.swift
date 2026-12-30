import AppKit
import CoreText
import SwiftUI

/// The personal-tools suite look: a black page, off-white ink (#F0EDE6) and its alpha tints,
/// Inter for text and Geist Mono for figures and code. Colour carries no meaning; quota health
/// is told apart by shape. Red is only for exhausted limits and errors.
enum Theme {
    static let ink = Color(red: 240 / 255, green: 237 / 255, blue: 230 / 255)
    static let bg = Color.black
    static let text = ink
    static let t2 = ink.opacity(0.62)
    static let t3 = ink.opacity(0.4)
    static let line = ink.opacity(0.1)
    static let hover = ink.opacity(0.06)
    static let card = ink.opacity(0.045)
    static let accent = ink
    static let danger = Color(red: 229 / 255, green: 72 / 255, blue: 77 / 255)

    static let nsBg = NSColor.black
    static let nsDanger = NSColor(red: 229 / 255, green: 72 / 255, blue: 77 / 255, alpha: 1)

    static func sans(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        let face: String
        switch weight {
        case .medium: face = "Inter-Medium"
        case .semibold, .bold, .heavy, .black: face = "Inter-SemiBold"
        default: face = "Inter-Regular"
        }
        return .custom(face, fixedSize: size)
    }

    static func mono(_ size: CGFloat) -> Font { .custom("GeistMono-Regular", fixedSize: size) }

    /// Inter and Geist Mono ship in Contents/Resources/Fonts.
    static func registerFonts() {
        guard let dir = Bundle.main.resourceURL?.appendingPathComponent("Fonts"),
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        else { return }
        for url in files where url.pathExtension == "ttf" {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
    }
}

/// A thin rule in the line tint, in place of the system Divider.
struct Rule: View {
    var body: some View { Theme.line.frame(height: 1) }
}

/// Ink track with a black knob when on; a faint track with a dim knob when off.
struct SwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        let on = configuration.isOn
        Capsule()
            .fill(on ? Theme.ink : Theme.ink.opacity(0.12))
            .frame(width: 30, height: 18)
            .overlay(alignment: on ? .trailing : .leading) {
                Circle().fill(on ? Color.black : Theme.ink.opacity(0.55))
                    .frame(width: 14, height: 14)
                    .padding(2)
            }
            .animation(.easeOut(duration: 0.15), value: on)
            .contentShape(Capsule())
            .onTapGesture { configuration.isOn.toggle() }
            .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
    }
}

/// Round checkbox, like the To-Do List icon: a ring when off, filled ink with a black tick when on.
struct CircleCheckStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        let on = configuration.isOn
        HStack(spacing: 5) {
            ZStack {
                Circle().fill(on ? Theme.ink : Color.clear)
                Circle().strokeBorder(on ? Theme.ink : Theme.ink.opacity(0.42), lineWidth: 1.2)
                if on {
                    Path { p in
                        p.move(to: CGPoint(x: 3.6, y: 6.4))
                        p.addLine(to: CGPoint(x: 5.4, y: 8.2))
                        p.addLine(to: CGPoint(x: 8.6, y: 4.4))
                    }
                    .stroke(Color.black, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                }
            }
            .frame(width: 12, height: 12)
            configuration.label
        }
        .contentShape(Rectangle())
        .onTapGesture { configuration.isOn.toggle() }
        .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
    }
}

/// Ink fill with black text; pure white on hover, the only white the suite allows.
struct PrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Primary(configuration: configuration)
    }

    private struct Primary: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false
        var body: some View {
            configuration.label
                .font(Theme.sans(11.5, .medium))
                .foregroundStyle(Color.black)
                .padding(.horizontal, 10).frame(height: 22)
                .background(RoundedRectangle(cornerRadius: 6).fill(hovering ? Color.white : Theme.ink))
                .opacity(configuration.isPressed ? 0.85 : 1)
                .onHover { hovering = $0 }
        }
    }
}

/// Outlined ink button, for everything that isn't the main action.
struct SecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Secondary(configuration: configuration)
    }

    private struct Secondary: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false
        var body: some View {
            configuration.label
                .font(Theme.sans(11.5, .medium))
                .foregroundStyle(Theme.text)
                .padding(.horizontal, 10).frame(height: 22)
                .background(RoundedRectangle(cornerRadius: 6)
                    .fill(Theme.ink.opacity(configuration.isPressed ? 0.1 : hovering ? 0.05 : 0)))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.ink.opacity(0.16)))
                .onHover { hovering = $0 }
        }
    }
}

/// Borderless icon button in the secondary tint that brightens on hover.
struct IconButtonStyle: ButtonStyle {
    var active = false

    func makeBody(configuration: Configuration) -> some View {
        IconButton(configuration: configuration, active: active)
    }

    private struct IconButton: View {
        let configuration: ButtonStyleConfiguration
        let active: Bool
        @State private var hovering = false
        var body: some View {
            configuration.label
                .foregroundStyle(active || hovering || configuration.isPressed ? Theme.text : Theme.t2)
                .frame(width: 22, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(configuration.isPressed ? Theme.ink.opacity(0.12)
                              : active ? Theme.ink.opacity(0.09)
                              : hovering ? Theme.hover : .clear)
                )
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }
    }
}

/// Compact capsule chip for subtle actions and tags.
struct ChipStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.sans(11, .medium))
            .foregroundStyle(Theme.text)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(Theme.ink.opacity(configuration.isPressed ? 0.18 : 0.08)))
    }
}
