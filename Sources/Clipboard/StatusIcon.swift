import AppKit

/// The icon of the menu-bar item: a sheet over a clipboard, as the symbol of the system it takes after
/// (`doc.on.clipboard`), drawn here. The symbol has lines thinner than a pixel, which a screen that is not Retina
/// smooths into greys. Every edge of this one is on a whole point, so it falls between two pixels on any screen, and
/// only the rounded corners are smoothed.
enum StatusIcon {
    private static let size = NSSize(width: 16, height: 18)
    private static let cornerRadius: CGFloat = 2
    /// The clipboard, behind and filled, with the slot of its clip.
    private static let board = NSRect(x: 6, y: 5, width: 9, height: 12)
    private static let clipSlot = NSRect(x: 9, y: 15, width: 3, height: 1)
    /// The sheet, in front: an outline of 1 point, which centred on half points covers whole pixels.
    private static let sheet = NSRect(x: 1.5, y: 1.5, width: 9, height: 11)
    /// What the sheet takes of the clipboard: itself and a point around it, which sets them apart.
    private static let sheetRoom = NSRect(x: 0, y: 0, width: 12, height: 14)
    /// The folded corner of the sheet: the corner it takes the place of, and the fold in rows of whole points, as a
    /// slanted line would be smoothed.
    private static let foldedCorner = NSRect(x: 8, y: 10, width: 3, height: 3)
    private static let fold = [
        NSRect(x: 7, y: 12, width: 1, height: 1),
        NSRect(x: 7, y: 11, width: 2, height: 1),
        NSRect(x: 7, y: 10, width: 3, height: 1),
        NSRect(x: 7, y: 9, width: 4, height: 1),
    ]
    /// The arrow of an update, on the sheet: its head in rows too, and its stem.
    private static let arrow = [
        NSRect(x: 5, y: 7, width: 2, height: 1),
        NSRect(x: 4, y: 6, width: 4, height: 1),
        NSRect(x: 3, y: 5, width: 6, height: 1),
        NSRect(x: 5, y: 3, width: 2, height: 2),
    ]

    /// `hasUpdate`: with an arrow and in blue, for a release that is out. Coloured, so not a template image as the
    /// plain one is: the arrow alone is too small to notice in the menu bar, and blue is what the system uses for
    /// what is new.
    static func image(hasUpdate: Bool, accessibilityDescription: String) -> NSImage {
        let image = NSImage(size: size, flipped: false) { _ in
            let color = hasUpdate
                ? NSColor.systemBlue
                : NSColor.black
            color.set()
            NSBezierPath(roundedRect: board, xRadius: cornerRadius, yRadius: cornerRadius).fill()
            clipSlot.fill(using: .clear)
            NSGraphicsContext.current?.compositingOperation = .clear
            NSBezierPath(roundedRect: sheetRoom, xRadius: cornerRadius + 1, yRadius: cornerRadius + 1).fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            let outline = NSBezierPath(roundedRect: sheet, xRadius: cornerRadius, yRadius: cornerRadius)
            outline.lineWidth = 1
            outline.stroke()
            foldedCorner.fill(using: .clear)
            fold.forEach { $0.fill() }
            if hasUpdate {
                arrow.forEach { $0.fill() }
            }
            return true
        }
        image.isTemplate = !hasUpdate
        image.accessibilityDescription = accessibilityDescription
        return image
    }
}
