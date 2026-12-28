import AppCore
import AppKit

extension NSAttributedString.Key {
    /// The `TranscriptImageTile` drawn by this attachment character.
    static let imageTile = NSAttributedString.Key("AppImageTile")
}

/// A local image drawn in the text. It is decoded off the main thread; until its proportions are known it takes a
/// placeholder's room, and `TranscriptScrollView.imageLoaded` renders the message again once they are.
@MainActor final class TranscriptImageTile {
    enum Shape {
        /// The entire image, scaled down to fit.
        case whole(maxWidth: CGFloat, maxHeight: CGFloat)
        /// A preview of fixed height that crops tall images at the bottom; `more` covers it with "+N".
        case cropped(height: CGFloat, maxWidth: CGFloat, more: Int)

        /// Long side of the decoded bitmap.
        var pixels: Int {
            if case .cropped = self { return 400 }
            return TranscriptMarkdown.imagePixels
        }

        func size(of image: NSSize?) -> NSSize {
            switch self {
            case let .whole(maxWidth, maxHeight):
                guard let image else { return NSSize(width: min(320, maxWidth).rounded(), height: min(200, maxHeight).rounded()) }
                let scale = min(1, maxWidth / max(1, image.width), maxHeight / max(1, image.height))
                return NSSize(width: max(1, (image.width * scale).rounded()), height: max(1, (image.height * scale).rounded()))
            case let .cropped(height, maxWidth, _):
                let ratio = image.map { min(1.6, max(0.62, $0.width / max(1, $0.height))) } ?? 1.6
                return NSSize(width: min(maxWidth, height * ratio).rounded(), height: height)
            }
        }
    }

    let url: URL
    let shape: Shape
    let size: NSSize
    /// False while the tile has a placeholder's proportions.
    let isSized: Bool

    init(_ url: URL, shape: Shape) {
        self.url = url; self.shape = shape
        // Starts the decode when the image is not cached.
        _ = TranscriptMarkdown.image(at: url, pixels: shape.pixels)
        let known = TranscriptMarkdown.imageSize(at: url)
        isSized = known != nil
        size = shape.size(of: known)
    }

    /// The attachment with the attributes that open the image on a click.
    func text() -> NSMutableAttributedString {
        let image = NSImage(size: size, flipped: true) { [self] rect in
            MainActor.assumeIsolated { draw(in: rect) }
            return true
        }
        // Drawn from the shared cache every time, so the text does not hold the bitmaps of a long chat.
        image.cacheMode = .never
        image.accessibilityDescription = url.lastPathComponent
        let attachment = NSTextAttachment()
        attachment.image = image
        attachment.bounds = NSRect(origin: .zero, size: size)
        let result = NSMutableAttributedString(attachment: attachment)
        result.addAttributes([.link: url, .imagePreview: url, .imageTile: self,
                              .toolTip: url.path + "\n" + L10n.text("Нажмите, чтобы открыть", "Click to open")],
                             range: NSRange(location: 0, length: result.length))
        return result
    }

    private func draw(in rect: NSRect) {
        let image = TranscriptMarkdown.image(at: url, pixels: shape.pixels)
        // Decoded before this text was on screen: the notification came too early for it.
        if !isSized, image != nil {
            DispatchQueue.main.async { [url] in NotificationCenter.default.post(name: TranscriptMarkdown.didLoadImageNotification, object: url) }
        }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let hints: [NSImageRep.HintKey: Any] = [.interpolation: NSImageInterpolation.high.rawValue]
        guard case let .cropped(_, _, more) = shape else {
            if let image { image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: hints) }
            else { AppPalette.ns.subtle.setFill(); NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8).fill() }
            return
        }
        let frame = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
        AppPalette.ns.subtle.setFill(); frame.fill()
        NSGraphicsContext.saveGraphicsState()
        frame.addClip()
        if let image {
            image.draw(in: rect, from: Self.crop(image.size, to: rect.size), operation: .sourceOver, fraction: 1, respectFlipped: true, hints: hints)
        }
        if more > 0 {
            NSColor.black.withAlphaComponent(0.6).setFill(); rect.fill(using: .sourceOver)
            let label = "+\(more)" as NSString
            let style: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 20, weight: .semibold), .foregroundColor: NSColor.white]
            let text = label.size(withAttributes: style)
            label.draw(at: NSPoint(x: rect.midX - text.width / 2, y: rect.midY - text.height / 2), withAttributes: style)
        }
        NSGraphicsContext.restoreGraphicsState()
        AppPalette.ns.border.setStroke(); frame.stroke()
    }

    /// The part of an image (in its own bottom-left coordinates) that fills `target`: the top of a tall one, the middle of a wide one.
    static func crop(_ image: NSSize, to target: NSSize) -> NSRect {
        guard image.width > 0, image.height > 0, target.width > 0, target.height > 0 else { return .zero }
        let scale = max(target.width / image.width, target.height / image.height)
        let part = NSSize(width: target.width / scale, height: target.height / scale)
        return NSRect(x: (image.width - part.width) / 2, y: image.height - part.height, width: part.width, height: part.height)
    }
}

/// The previews under an answer that links to images: at most two rows, the last preview counts the rest.
@MainActor enum TranscriptImageStrip {
    static let height: CGFloat = 104, gap: CGFloat = 6, rowLimit = 2

    /// How many previews each row holds when the rows run out of room for `widths`.
    static func rows(_ widths: [CGFloat], available: CGFloat) -> [Int] {
        var rows = [0], used: CGFloat = 0
        for width in widths {
            if rows[rows.count - 1] > 0, used + width > available {
                if rows.count == rowLimit { break }
                rows.append(0); used = 0
            }
            rows[rows.count - 1] += 1
            used += width + gap
        }
        return rows
    }

    static func render(_ files: [URL], available: CGFloat) -> NSAttributedString {
        func tile(_ url: URL, more: Int = 0) -> TranscriptImageTile {
            TranscriptImageTile(url, shape: .cropped(height: height, maxWidth: available, more: more))
        }
        // Only previews that can be shown are decoded: two rows never hold more of the narrowest ones.
        let candidates = files.prefix(max(rowLimit, Int(available / (height * 0.62)) * rowLimit + 1)).map { tile($0) }
        let rows = rows(candidates.map(\.size.width), available: available)
        let shown = rows.reduce(0, +)
        let result = NSMutableAttributedString()
        var index = 0
        for row in rows {
            if index > 0 { result.append(NSAttributedString(string: "\n", attributes: [.font: NSFont.systemFont(ofSize: 4)])) }
            for _ in 0..<row {
                let hidden = index == shown - 1 ? files.count - shown : 0
                let text = (hidden > 0 ? tile(files[index], more: hidden + 1) : candidates[index]).text()
                result.append(text)
                // Kerning has no effect on an attachment, only on the space after it.
                let font = NSFont.systemFont(ofSize: 4)
                result.append(NSAttributedString(string: " ", attributes: [.font: font, .kern: gap - (" " as NSString).size(withAttributes: [.font: font]).width]))
                index += 1
            }
        }
        return result
    }
}
