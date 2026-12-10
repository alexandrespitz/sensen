import AppKit
import SwiftUI

/// The window's colours and small shared pieces, in one place.
enum Look {
    static let sidebar = color(0xF6F5F2, 0x222221)
    static let line = color(0xE4E2DC, 0x383836)
    static let page = color(0xFFFFFF, 0x191919)
    static let card = color(0xFFFFFF, 0x2C2C2B)
    static let text = color(0x1C1C1E, 0xF0EFEC)
    static let soft = color(0x6E6E73, 0x9D9DA2)
    static let selected = color(0xE3E8F5, 0x2E3750)
    static let hover = color(0xECEAE5, 0x2B2B2A)
    static let link = color(0x2F5BC7, 0x8FAEF7)
    static let ink = color(0x1C1C1E, 0x43434A)
    static let red = color(0xC9372C, 0xC9372C)
    static let pill = color(0xF0EFEB, 0x2C2C2B)

    private static let me = color(0x3F62B5, 0x4D71C6)
    /// All dark enough for white initials.
    private static let people = [
        color(0xA5611B, 0xAE6A24), color(0x7C548F, 0x87609A), color(0x4F7A3A, 0x588442),
        color(0xA84E45, 0xB2584F), color(0x1F7480, 0x2A7F8B), color(0xA8467A, 0xB25084),
    ]

    /// Everyone's colour in one place, so two people side by side differ.
    struct Palette {
        private let slots: [String: Int]
        init(_ names: [String]) { slots = MeetingPage.colors(names, of: Look.people.count) }
        func color(_ name: String) -> Color {
            name == MeetingPage.me ? Look.me : Look.people[slots[name] ?? 0]
        }
    }

    private static func color(_ light: Int, _ dark: Int) -> Color {
        func ns(_ hex: Int) -> NSColor {
            NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                    blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
        return Color(nsColor: NSColor(name: nil) {
            $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? ns(dark) : ns(light)
        })
    }
}

/// A person as a coloured circle with their initials; grey "?" when unknown.
struct PersonCircle: View {
    var name: String?
    var color: Color = Look.soft
    var size: CGFloat = 28

    var body: some View {
        let initials = name.map { $0 == MeetingPage.me ? Self.mine : MeetingPage.initials($0) } ?? "?"
        Text(initials)
            .font(.system(size: size * 0.39, weight: .semibold))
            .foregroundStyle(name == nil ? Look.soft : .white)
            .frame(width: size, height: size)
            .background(Circle().fill(name == nil ? Look.line : color))
            .accessibilityHidden(true)
    }

    private static let mine = MeetingPage.initials(NSFullUserName())
}

/// Text button in the window's own style.
struct SoftButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Look.text)
            .padding(.horizontal, 10).frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 7).fill(configuration.isPressed ? Look.line : Look.pill))
            .opacity(enabled ? 1 : 0.45)
    }
}

struct LinkButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.foregroundStyle(Look.link).opacity(configuration.isPressed ? 0.6 : 1)
            .contentShape(Rectangle())
    }
}

/// The "···" menu at the top right of a page.
struct MoreMenu<Items: View>: View {
    @ViewBuilder var items: Items
    var body: some View {
        Menu { items } label: {
            Image(systemName: "ellipsis").font(.system(size: 13, weight: .medium))
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .frame(width: 30, height: 26)
        .background(RoundedRectangle(cornerRadius: 7).fill(Look.pill))
        .accessibilityLabel("More")
    }
}

/// A right-hand page: a thin toolbar, then whatever it shows.
struct Page<Tools: View, Content: View>: View {
    @ViewBuilder var tools: Tools
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Spacer()
                tools
            }
            .padding(.horizontal, 14)
            .frame(height: 44)
            content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}

extension View {
    /// The text column of a page.
    func column() -> some View {
        frame(maxWidth: 680, alignment: .leading)
            .padding(.horizontal, 56)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One quiet message in the middle of an otherwise empty page.
struct EmptyPage<Extra: View>: View {
    let title: String
    var detail: String?
    @ViewBuilder var extra: Extra

    var body: some View {
        VStack(spacing: 8) {
            Text(title).font(.system(size: 15, weight: .medium)).foregroundStyle(Look.text)
            if let detail {
                Text(detail).font(.system(size: 13)).foregroundStyle(Look.soft)
                    .multilineTextAlignment(.center).frame(maxWidth: 380)
            }
            extra.padding(.top, 6)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Lays views out left to right, wrapping like words.
struct Wrap: Layout {
    var spacing: CGFloat = 12
    var lineSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        place(subviews, width: proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, at) in zip(subviews, place(subviews, width: bounds.width).points) {
            view.place(at: CGPoint(x: bounds.minX + at.x, y: bounds.minY + at.y), proposal: .unspecified)
        }
    }

    private func place(_ subviews: Subviews, width: CGFloat) -> (points: [CGPoint], size: CGSize) {
        var points: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { x = 0; y += line + lineSpacing; line = 0 }
            points.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            line = max(line, size.height)
            widest = max(widest, x - spacing)
        }
        return (points, CGSize(width: widest, height: y + line))
    }
}
