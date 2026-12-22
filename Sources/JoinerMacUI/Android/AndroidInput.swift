import Foundation
import CoreGraphics

/// Android key codes the panel sends (android.view.KeyEvent).
enum AndroidKey: Int32, Sendable, CaseIterable {
    case home = 3, back = 4, dpadUp = 19, dpadDown = 20, dpadLeft = 21, dpadRight = 22
    case volumeUp = 24, volumeDown = 25, power = 26, tab = 61, enter = 66, del = 67
    case menu = 82, pageUp = 92, pageDown = 93, escape = 111, forwardDel = 112
    case moveHome = 122, moveEnd = 123, appSwitch = 187

    var title: String {
        switch self {
        case .home: "Home"
        case .back: "Back"
        case .appSwitch: "Recent apps"
        case .power: "Power"
        case .volumeUp: "Volume up"
        case .volumeDown: "Volume down"
        case .menu: "Menu"
        default: "\(self)"
        }
    }

    /// The panel's key names (the ones `emu_key` takes too) to key codes.
    init?(name: String) {
        switch name.lowercased() {
        case "home": self = .home
        case "back": self = .back
        case "recents", "app_switch", "appswitch", "overview": self = .appSwitch
        case "power": self = .power
        case "volume_up", "volumeup": self = .volumeUp
        case "volume_down", "volumedown": self = .volumeDown
        case "menu": self = .menu
        case "enter": self = .enter
        default: return nil
        }
    }

    /// Mac virtual key codes (kVK_*) for keys that don't type text, to Android keys. Escape is Back, which
    /// is what it means on a phone.
    static func forMacKey(_ code: UInt16) -> AndroidKey? {
        switch code {
        case 36, 76: .enter          // Return, keypad Enter
        case 51: .del                // Delete (backspace)
        case 117: .forwardDel        // Forward delete
        case 48: .tab
        case 53: .back               // Escape
        case 123: .dpadLeft
        case 124: .dpadRight
        case 125: .dpadDown
        case 126: .dpadUp
        case 115: .moveHome
        case 119: .moveEnd
        case 116: .pageUp
        case 121: .pageDown
        default: nil
        }
    }

    /// Characters worth sending as text: printable, no control characters, no private-use function keys.
    static func typedText(_ s: String?) -> String? {
        guard let s, !s.isEmpty else { return nil }
        let ok = s.unicodeScalars.allSatisfy { u in
            !CharacterSet.controlCharacters.contains(u) && !(0xF700...0xF8FF).contains(u.value)
        }
        return ok ? s : nil
    }
}

/// Maps a point in the view showing the stream to a pixel of the video, which the server maps to the
/// screen. The video is already upright for the device's rotation and sized for its current display (a
/// fold or a turn starts a new capture session with the new size), so the mapping only needs the view
/// size, the video size and how the picture is fitted.
enum AndroidPointMapper {
    /// `p` is in view coordinates with the origin at the top left. `fill`: the picture fills the view and
    /// is cropped (the panel's tall frame), else it is fitted with bars. With `clamp`, a point outside the
    /// picture lands on its nearest edge (a drag that leaves the frame still ends on the device); without,
    /// such a point maps to nil.
    static func videoPoint(_ p: CGPoint, view: CGSize, video: CGSize, fill: Bool, clamp: Bool = false) -> CGPoint? {
        guard view.width > 0, view.height > 0, video.width > 0, video.height > 0 else { return nil }
        let sx = view.width / video.width, sy = view.height / video.height
        let s = fill ? max(sx, sy) : min(sx, sy)
        let ox = (view.width - video.width * s) / 2, oy = (view.height - video.height * s) / 2
        var x = (p.x - ox) / s, y = (p.y - oy) / s
        let inside = x >= 0 && y >= 0 && x <= video.width && y <= video.height
        if !inside {
            // Within a point of the picture counts as its edge: swipes from the edge start there.
            guard clamp || (x >= -1 / s && y >= -1 / s && x <= video.width + 1 / s && y <= video.height + 1 / s) else { return nil }
            x = min(max(x, 0), video.width); y = min(max(y, 0), video.height)
        }
        // Pixel indices: the far edge is the last pixel, not one past it.
        return CGPoint(x: min(x.rounded(.down), video.width - 1), y: min(y.rounded(.down), video.height - 1))
    }

    /// Pixels of a scroll-wheel delta to wheel notches for the scroll message. Precise (trackpad) deltas
    /// come in points, about 10 per notch; line-based mice already count notches.
    static func notches(_ delta: CGFloat, precise: Bool) -> Float {
        Float(precise ? delta / 10 : delta)
    }
}

/// What part of the video the panel shows for a folded foldable whose guest keeps its full display
/// (see `AndroidAVDCatalog.foldRegion`): the folded region of the lcd, scaled to the video.
enum AndroidFoldCrop {
    /// The region in video pixels (origin top left), or nil to show the whole picture. Only applied when
    /// the video is in the lcd's own orientation: the region is defined for the natural orientation, and
    /// a turned picture is shown whole rather than cropped wrongly.
    static func visibleRect(video: CGSize, lcd: CGSize, region: CGRect) -> CGRect? {
        guard video.width > 0, video.height > 0, lcd.width > 0, lcd.height > 0, region.width > 0, region.height > 0,
              (video.width > video.height) == (lcd.width > lcd.height) else { return nil }
        let sx = video.width / lcd.width, sy = video.height / lcd.height
        let r = CGRect(x: (region.minX * sx).rounded(), y: (region.minY * sy).rounded(),
                       width: (region.width * sx).rounded(), height: (region.height * sy).rounded())
            .intersection(CGRect(origin: .zero, size: video))
        return r.isEmpty || r.size == video ? nil : r
    }

    /// The crop as a layer `contentsRect` (unit square). macOS layers are not flipped, so the unit
    /// space's origin is the bottom left: y is measured from the bottom.
    static func contentsRect(_ crop: CGRect, video: CGSize) -> CGRect {
        CGRect(x: crop.minX / video.width, y: (video.height - crop.maxY) / video.height,
               width: crop.width / video.width, height: crop.height / video.height)
    }
}

extension AndroidPointMapper {
    /// As `videoPoint`, for a view that shows only `crop` of the video (a folded foldable).
    static func videoPoint(_ p: CGPoint, view: CGSize, video: CGSize, crop: CGRect?, fill: Bool, clamp: Bool = false) -> CGPoint? {
        guard let crop else { return videoPoint(p, view: view, video: video, fill: fill, clamp: clamp) }
        guard let local = videoPoint(p, view: view, video: crop.size, fill: fill, clamp: clamp) else { return nil }
        return CGPoint(x: local.x + crop.minX, y: local.y + crop.minY)
    }
}
