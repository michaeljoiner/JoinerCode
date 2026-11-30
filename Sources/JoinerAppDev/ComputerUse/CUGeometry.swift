import CoreGraphics
import Foundation

/// The mapping between one window screenshot and the screen. Screenshots are scaled down so the long side
/// is at most `maxLongSide` pixels (about what Claude's own computer use sends, 1372 px on a 16-inch
/// MacBook Pro), and the agent clicks in screenshot pixels; this turns those back into global screen points.
public struct CUImageMap: Sendable, Hashable, Codable {
    /// The window's frame in global screen points (top-left origin, as CGWindowList and AX report it).
    public var windowFrame: CGRect
    /// Screenshot size in pixels.
    public var imageWidth: Int
    public var imageHeight: Int

    public static let maxLongSide = 1280

    public init(windowFrame: CGRect, imageWidth: Int, imageHeight: Int) {
        self.windowFrame = windowFrame; self.imageWidth = imageWidth; self.imageHeight = imageHeight
    }

    /// The map for a window captured at most `maxLongSide` pixels on its long side, never upscaled past
    /// `pixelScale` (2 on Retina).
    public init(windowFrame: CGRect, pixelScale: CGFloat = 2, maxLongSide: Int = CUImageMap.maxLongSide) {
        let nativeW = windowFrame.width * pixelScale, nativeH = windowFrame.height * pixelScale
        let longSide = max(nativeW, nativeH, 1)
        let k = min(1, CGFloat(maxLongSide) / longSide)
        self.init(windowFrame: windowFrame,
                  imageWidth: max(1, Int((nativeW * k).rounded())), imageHeight: max(1, Int((nativeH * k).rounded())))
    }

    /// Screen points per image pixel.
    public var scaleX: CGFloat { windowFrame.width / CGFloat(max(imageWidth, 1)) }
    public var scaleY: CGFloat { windowFrame.height / CGFloat(max(imageHeight, 1)) }

    /// A screenshot pixel to a global screen point, nil when it falls outside the image.
    public func screenPoint(imageX x: Double, imageY y: Double) -> CGPoint? {
        guard x >= 0, y >= 0, x <= Double(imageWidth), y <= Double(imageHeight) else { return nil }
        return CGPoint(x: windowFrame.minX + CGFloat(x) * scaleX, y: windowFrame.minY + CGFloat(y) * scaleY)
    }

    /// A point relative to the window's top-left corner (in points) to a global screen point.
    public func screenPoint(windowX x: Double, windowY y: Double) -> CGPoint? {
        guard x >= 0, y >= 0, x <= Double(windowFrame.width), y <= Double(windowFrame.height) else { return nil }
        return CGPoint(x: windowFrame.minX + CGFloat(x), y: windowFrame.minY + CGFloat(y))
    }

    /// A global screen rect in screenshot pixels (to tell the agent where an element sits in the image).
    public func imageRect(screenRect r: CGRect) -> CGRect {
        CGRect(x: (r.minX - windowFrame.minX) / scaleX, y: (r.minY - windowFrame.minY) / scaleY,
               width: r.width / scaleX, height: r.height / scaleY).integral
    }
}
