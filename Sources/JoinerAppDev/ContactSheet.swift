import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Many screenshots in one labelled picture: a row per screen and a column per device setting (or the other
/// way round, whichever is closer to square).
public struct ContactSheet: Sendable {
    public enum Cell: Sendable, Equatable {
        case picture(Data)
        case failed(String)
        /// Doesn't apply, such as an iOS-only flow in an Android column.
        case none
    }
    public var title: String
    public var rows: [String]
    public var columns: [String]
    /// `cells[row][column]`.
    public var cells: [[Cell]]

    public init(title: String, rows: [String], columns: [String], cells: [[Cell]]) {
        self.title = title; self.rows = rows; self.columns = columns; self.cells = cells
    }

    private var flipped: ContactSheet {
        ContactSheet(title: title, rows: columns, columns: rows,
                     cells: columns.indices.map { c in rows.indices.map { r in cell(r, c) } })
    }
    private func cell(_ r: Int, _ c: Int) -> Cell { cells.indices.contains(r) && cells[r].indices.contains(c) ? cells[r][c] : .none }

    /// Phones are about twice as tall as wide, so more columns than rows comes out squarer.
    var oriented: ContactSheet {
        func off(_ r: Int, _ c: Int) -> Double { abs(log(Double(max(c, 1)) * 0.5 / Double(max(r, 1)))) }
        return off(columns.count, rows.count) < off(rows.count, columns.count) ? flipped : self
    }

    /// PNG of the sheet, each picture `cellHeight` tall. Nil when there is nothing to draw or no memory for it.
    public func render(cellHeight: Int = 900) -> Data? {
        let s = oriented
        guard !s.rows.isEmpty, !s.columns.isEmpty, s.rows.count * s.columns.count <= 200 else { return nil }
        let h = CGFloat(cellHeight), gap: CGFloat = 28, text: CGFloat = 26, strip: CGFloat = 46, head: CGFloat = 84, top: CGFloat = 86
        var pictures: [[CGImage?]] = []
        var widths = [CGFloat](repeating: h * 0.42, count: s.columns.count)
        for r in s.rows.indices {
            var line: [CGImage?] = []
            for c in s.columns.indices {
                var image: CGImage?
                if case .picture(let d) = s.cell(r, c) { image = Self.thumbnail(d, side: Int(h)) }
                if let i = image { widths[c] = max(widths[c], min(h * 1.4, CGFloat(i.width) * h / CGFloat(max(i.height, 1)))) }
                line.append(image)
            }
            pictures.append(line)
        }
        let width = widths.reduce(gap) { $0 + $1 + gap }
        let height = top + head + CGFloat(s.rows.count) * (strip + h + gap)
        guard let ctx = CGContext(data: nil, width: Int(width), height: Int(height), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        func gray(_ v: CGFloat) -> CGColor { CGColor(gray: v, alpha: 1) }
        let red = CGColor(red: 0.78, green: 0.16, blue: 0.14, alpha: 1)
        ctx.setFillColor(gray(0.95)); ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // Positions count from the top; Core Graphics counts from the bottom.
        func draw(_ t: String, x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat, size: CGFloat, bold: Bool = false, color: CGColor) {
            let font = CTFontCreateWithName((bold ? "HelveticaNeue-Bold" : "HelveticaNeue") as CFString, size, nil)
            let attrs: [CFString: Any] = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: color]
            guard let a = CFAttributedStringCreate(nil, t as CFString, attrs as CFDictionary) else { return }
            let frame = CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(a), CFRange(location: 0, length: 0),
                                                 CGPath(rect: CGRect(x: x, y: height - y - h, width: w, height: h), transform: nil), nil)
            CTFrameDraw(frame, ctx)
        }
        draw(s.title, x: gap, y: 26, w: width - 2 * gap, h: 48, size: 34, bold: true, color: gray(0.1))
        var x = gap
        for c in s.columns.indices {
            draw(s.columns[c], x: x, y: top, w: widths[c], h: head, size: text, bold: true, color: gray(0.2))
            x += widths[c] + gap
        }
        for r in s.rows.indices {
            let y = top + head + CGFloat(r) * (strip + h + gap)
            draw(s.rows[r], x: gap, y: y, w: width - 2 * gap, h: strip, size: text, color: gray(0.3))
            var x = gap
            for c in s.columns.indices {
                let box = CGRect(x: x, y: height - y - strip - h, width: widths[c], height: h)
                if let i = pictures[r][c] {
                    let scale = min(box.width / CGFloat(i.width), box.height / CGFloat(i.height))
                    let size = CGSize(width: CGFloat(i.width) * scale, height: CGFloat(i.height) * scale)
                    ctx.interpolationQuality = .high
                    ctx.draw(i, in: CGRect(x: box.minX, y: box.maxY - size.height, width: size.width, height: size.height))
                } else {
                    var why: String?
                    switch s.cell(r, c) {
                    case .failed(let m): why = m
                    case .picture: why = "The picture can't be read."
                    case .none: break
                    }
                    ctx.setStrokeColor(why == nil ? gray(0.8) : red); ctx.setLineWidth(2)
                    ctx.stroke(box.insetBy(dx: 1, dy: 1))
                    draw(why.map { "Failed\n" + $0.prefix(240) } ?? "Doesn't apply", x: box.minX + 18, y: y + strip + 18, w: box.width - 36,
                         h: h - 36, size: text, color: why == nil ? gray(0.55) : red)
                }
                x += widths[c] + gap
            }
        }
        guard let image = ctx.makeImage() else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }

    private static func thumbnail(_ d: Data, side: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(d as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceThumbnailMaxPixelSize: side * 2]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }
}
