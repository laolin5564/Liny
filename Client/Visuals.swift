import AppKit
import SwiftUI

enum Ink {
    static func paint(_ light: Int, _ dark: Int) -> Color {
        func make(_ value: Int) -> NSColor {
            NSColor(
                srgbRed: CGFloat((value >> 16) & 255) / 255, green: CGFloat((value >> 8) & 255) / 255,
                blue: CGFloat(value & 255) / 255, alpha: 1)
        }
        let day = make(light)
        let night = make(dark)
        return Color(
            nsColor: NSColor(name: nil) { appearance in
                appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? night : day
            })
    }
    static let canvas = paint(0xFEFEFD, 0x1D1E20)
    static let side = paint(0xF3F3F1, 0x17181A)
    static let flat = paint(0xF4F4F2, 0x2B2C2F)
    static let input = paint(0xFFFFFF, 0x252629)
    static let selection = paint(0xE5E5E1, 0x313236)
    static let text = paint(0x242524, 0xF2F1EF)
    // Small labels also appear on the darker, selected sidebar rows.
    static let muted = paint(0x5A5B57, 0xB4B5B5)
    static let hint = paint(0x656661, 0xA9AAA9)
    static let line = paint(0xE5E5E2, 0x353638)
    static let rim = paint(0xD6D6D2, 0x46474B)
    static let accent = paint(0xAB4626, 0xFF956C)
    static let button = paint(0xBF502A, 0xBF502A)
    static let hover = Color.primary.opacity(0.055)
    static let green = paint(0x1F724D, 0x76D3A2)
    static let red = paint(0xB53838, 0xFF8A84)
    static let fast = paint(0x7837CC, 0xBD96FF)
    static let amber = paint(0x955408, 0xEBBF73)
}

struct CodeMark: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let a = min(rect.width, rect.height)
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.midX + (x - 0.5) * a, y: rect.midY + (y - 0.5) * a)
        }
        p.move(to: point(0.22, 0.18))
        p.addLine(to: point(0.22, 0.60))
        p.addQuadCurve(to: point(0.42, 0.8), control: point(0.22, 0.8))
        p.addLine(to: point(0.78, 0.8))
        p.move(to: point(0.56, 0.18))
        p.addLine(to: point(0.78, 0.37))
        p.addLine(to: point(0.56, 0.56))
        return p.strokedPath(StrokeStyle(lineWidth: a * 0.15, lineCap: .round, lineJoin: .round))
    }
}

struct MiniLogo: View {
    var size: CGFloat = 32
    var body: some View {
        CodeMark().fill(Ink.accent).frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

struct DividerLine: View {
    var vertical = false
    var body: some View {
        if vertical { Ink.line.frame(width: 1) } else { Ink.line.frame(height: 1) }
    }
}

struct HoverStyle: ButtonStyle {
    var chosen = false
    var radius: CGFloat = 7
    func makeBody(configuration: Configuration) -> some View {
        HoverContent(config: configuration, chosen: chosen, radius: radius)
    }
    private struct HoverContent: View {
        let config: ButtonStyle.Configuration
        let chosen: Bool
        let radius: CGFloat
        @Environment(\.isEnabled) private var enabled
        @Environment(\.colorSchemeContrast) private var contrast
        @State private var over = false
        var body: some View {
            let shape = RoundedRectangle(cornerRadius: radius)
            config.label
                .contentShape([.interaction, .focusEffect], shape)
                .background(chosen ? Ink.selection : over && enabled ? Ink.hover : Color.clear, in: shape)
                .overlay {
                    if chosen && contrast == .increased {
                        shape.strokeBorder(Ink.muted).allowsHitTesting(false)
                    }
                }
                .opacity(enabled ? (config.isPressed ? 0.65 : 1) : 0.44)
                .onHover { over = $0 }
        }
    }
}

struct IconAction: View {
    let symbol: String
    let label: String
    var active = false
    var size: CGFloat = 14
    var length: CGFloat = 28
    let action: () -> Void
    init(
        _ symbol: String, _ label: String, active: Bool = false, size: CGFloat = 14, length: CGFloat = 28,
        action: @escaping () -> Void
    ) {
        self.symbol = symbol
        self.label = label
        self.active = active
        self.size = size
        self.length = length
        self.action = action
    }
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: size, weight: .medium))
                .foregroundStyle(active ? Ink.accent : Ink.muted).frame(width: length, height: length)
        }
        .accessibilityLabel(label)
        .accessibilityAddTraits(active ? .isSelected : [])
        .help(label)
        .buttonStyle(HoverStyle(chosen: active))
    }
}

struct SolidStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        ActionLabel(config: configuration, solid: true)
    }
}

struct SoftStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        ActionLabel(config: configuration, solid: false)
    }
}

private struct ActionLabel: View {
    let config: ButtonStyle.Configuration
    let solid: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var over = false

    private var fill: Color {
        // Some call sites already dim the whole button. Keep its label legible.
        guard enabled else { return solid ? Ink.selection : .clear }
        if solid { return Ink.button }
        return config.isPressed ? Ink.selection : Ink.flat
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: solid ? 9 : 7)
        let foreground = solid ? Color.white : Ink.text
        config.label.font(.system(size: solid ? 13 : 12, weight: .medium))
            .padding(.horizontal, solid ? 14 : 10).padding(.vertical, solid ? 8 : 6)
            .foregroundStyle(enabled ? foreground : Ink.muted)
            .contentShape([.interaction, .focusEffect], shape)
            .background {
                shape.fill(fill)
                if solid && enabled {
                    shape.fill(.black.opacity(config.isPressed ? 0.18 : over ? 0.07 : 0))
                } else {
                    let edge = contrast == .increased || (enabled && over) ? Ink.muted : Ink.rim
                    shape.strokeBorder(edge)
                }
            }
            .onHover { over = $0 }
    }
}

struct StatusDot: View {
    var color: Color
    var size: CGFloat = 7
    var body: some View { Circle().fill(color).frame(width: size, height: size).accessibilityHidden(true) }
}

struct Waiting: View {
    @Environment(\.accessibilityReduceMotion) private var reduce
    var size: CGFloat = 12

    var body: some View {
        ActivityRing(size: size, animating: !reduce)
            .frame(width: size, height: size)
            .allowsHitTesting(false)
            .accessibilityElement()
            .accessibilityLabel("进行中")
    }
}

/// Animate only the ring in the compositor. Multiple busy tools, tabs and
/// sidebar badges shouldn't require SwiftUI to update on every display tick.
private struct ActivityRing: NSViewRepresentable {
    let size: CGFloat
    let animating: Bool

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.addSublayer(context.coordinator)
        return view
    }

    func makeCoordinator() -> CAShapeLayer {
        let ring = CAShapeLayer()
        ring.fillColor = nil
        ring.lineWidth = 1.8
        ring.lineCap = .round
        ring.strokeStart = 0.08
        ring.strokeEnd = 0.80
        return ring
    }

    func updateNSView(_ view: NSView, context: Context) {
        let ring = context.coordinator
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if ring.bounds.width != size {
            ring.bounds = CGRect(x: 0, y: 0, width: size, height: size)
            ring.position = CGPoint(x: size / 2, y: size / 2)
            ring.path = CGPath(ellipseIn: ring.bounds, transform: nil)
        }
        ring.strokeColor = Ink.accent.resolve(in: context.environment).cgColor
        if !animating {
            ring.removeAnimation(forKey: "spin")
        } else if ring.animation(forKey: "spin") == nil {
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.byValue = -2 * Double.pi
            spin.duration = 0.9
            spin.repeatCount = .infinity
            ring.add(spin, forKey: "spin")
        }
    }
}

struct ChangeCount: View {
    var plus: Int
    var minus: Int
    var body: some View {
        HStack(spacing: 5) {
            Text("+\(plus)").foregroundStyle(Ink.green)
            Text("−\(minus)").foregroundStyle(Ink.red)
        }.font(.system(size: 12, weight: .medium, design: .monospaced)).fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("增加 \(plus) 行，删除 \(minus) 行")
    }
}

extension View {
    func compactMenu() -> some View {
        self.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().tint(Ink.muted)
    }
    func toolIcon(_ symbol: String) -> some View { labelStyle(.titleAndIcon) }
}

extension Workspace {
    func openInCursor(_ folder: URL) {
        let app =
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.todesktop.230313mzl4w4u92")
            ?? URL(fileURLWithPath: "/Applications/Cursor.app")
        NSWorkspace.shared.open([folder], withApplicationAt: app, configuration: .init()) { _, error in
            if let error { DispatchQueue.main.async { self.tell("Cursor 打开失败。\(error.localizedDescription)") } }
        }
    }
    func reveal(_ url: URL) {
        if url.hasDirectoryPath {
            NSWorkspace.shared.open(url)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }
}
