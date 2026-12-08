import AppKit

/// The menu bar icon while a meeting records: a red record dot and the
/// elapsed time, drawn as a non-template image so it stays red (the normal
/// icons are templates, which macOS tints monochrome).
enum MeetingIndicator {

    static func image(elapsed: TimeInterval) -> NSImage {
        let red = NSColor.systemRed
        let text = NSAttributedString(
            string: AppCoordinator.clock(elapsed),
            attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
                .foregroundColor: red,
            ])
        let dot: CGFloat = 9
        let gap: CGFloat = 4
        let height: CGFloat = 16
        let textSize = text.size()
        let size = NSSize(width: ceil(dot + gap + textSize.width), height: height)

        let image = NSImage(size: size, flipped: false) { _ in
            red.setFill()
            NSBezierPath(ovalIn: NSRect(x: 0, y: (height - dot) / 2, width: dot, height: dot)).fill()
            text.draw(at: NSPoint(x: dot + gap, y: (height - textSize.height) / 2))
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = "Recording meeting, \(AppCoordinator.clock(elapsed))"
        return image
    }
}
