import AppKit
import UniformTypeIdentifiers
import EverythingCore

/// Zero-disk-hit icon cache for smooth 120 FPS table scrolling, plus programmatic vector app icon rendering.
final class IconHelper {
    static let shared = IconHelper()

    private var extIconCache: [String: NSImage] = [:]
    private let appIconCache = NSCache<NSString, NSImage>()
    private lazy var folderIcon: NSImage = {
        let img = NSWorkspace.shared.icon(for: .folder)
        img.size = NSSize(width: 16, height: 16)
        return img
    }()
    private lazy var genericFileIcon: NSImage = {
        let img = NSWorkspace.shared.icon(for: .data)
        img.size = NSSize(width: 16, height: 16)
        return img
    }()

    private init() {
        appIconCache.countLimit = 512
    }

    func icon(for item: FileItemView) -> NSImage {
        if item.isPackage && item.ext == "app" {
            let key = item.fullPath as NSString
            if let cached = appIconCache.object(forKey: key) {
                return cached
            }
            let img = NSWorkspace.shared.icon(forFile: item.fullPath)
            img.size = NSSize(width: 16, height: 16)
            appIconCache.setObject(img, forKey: key)
            return img
        }

        if item.isDirectory {
            return folderIcon
        }

        let ext = item.ext
        if ext.isEmpty {
            return genericFileIcon
        }
        if let cached = extIconCache[ext] {
            return cached
        }

        let resolved: NSImage
        if let utType = UTType(filenameExtension: ext) {
            resolved = NSWorkspace.shared.icon(for: utType)
        } else {
            resolved = genericFileIcon.copy() as? NSImage ?? genericFileIcon
        }
        resolved.size = NSSize(width: 16, height: 16)
        extIconCache[ext] = resolved
        return resolved
    }

    /// Generates a crisp native macOS rounded-rect icon inspired by Voidtools Everything's orange search loupe.
    static func makeApplicationIcon(size: CGFloat = 512) -> NSImage {
        let img = NSImage(size: NSSize(width: size, height: size))
        img.lockFocus()
        guard let ctx = NSGraphicsContext.current?.cgContext else {
            img.unlockFocus()
            return img
        }

        let pad = size * 0.08
        let rect = CGRect(x: pad, y: pad, width: size - pad * 2, height: size - pad * 2)
        let corner = rect.width * 0.225
        let bgPath = NSBezierPath(roundedRect: rect, xRadius: corner, yRadius: corner)

        ctx.saveGState()
        bgPath.addClip()
        let colors = [
            NSColor(calibratedRed: 1.00, green: 0.62, blue: 0.12, alpha: 1.0).cgColor,
            NSColor(calibratedRed: 0.94, green: 0.33, blue: 0.08, alpha: 1.0).cgColor
        ] as CFArray
        if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(
                grad,
                start: CGPoint(x: rect.minX, y: rect.maxY),
                end: CGPoint(x: rect.maxX, y: rect.minY),
                options: []
            )
        }
        ctx.restoreGState()

        // Subtle inner highlight border
        NSColor(calibratedWhite: 1.0, alpha: 0.28).setStroke()
        bgPath.lineWidth = size * 0.012
        bgPath.stroke()

        // Magnifying glass ring
        let cx = size * 0.45
        let cy = size * 0.55
        let radius = size * 0.19
        let ringRect = CGRect(x: cx - radius, y: cy - radius, width: radius * 2, height: radius * 2)
        let ring = NSBezierPath(ovalIn: ringRect)
        NSColor.white.setStroke()
        ring.lineWidth = size * 0.065
        ring.stroke()

        // Handle
        let handle = NSBezierPath()
        let angle = -CGFloat.pi / 4.0
        let startX = cx + cos(angle) * (radius + size * 0.02)
        let startY = cy + sin(angle) * (radius + size * 0.02)
        let endX = cx + cos(angle) * (radius + size * 0.20)
        let endY = cy + sin(angle) * (radius + size * 0.20)
        handle.move(to: NSPoint(x: startX, y: startY))
        handle.line(to: NSPoint(x: endX, y: endY))
        handle.lineCapStyle = .round
        handle.lineWidth = size * 0.072
        handle.stroke()

        // Lightning bolt inside lens representing instant indexing
        let bolt = NSBezierPath()
        bolt.move(to: NSPoint(x: cx + size * 0.02, y: cy + size * 0.095))
        bolt.line(to: NSPoint(x: cx - size * 0.065, y: cy - size * 0.01))
        bolt.line(to: NSPoint(x: cx + size * 0.005, y: cy - size * 0.01))
        bolt.line(to: NSPoint(x: cx - size * 0.02, y: cy - size * 0.095))
        bolt.line(to: NSPoint(x: cx + size * 0.065, y: cy + size * 0.01))
        bolt.line(to: NSPoint(x: cx - size * 0.005, y: cy + size * 0.01))
        bolt.close()
        NSColor.white.setFill()
        bolt.fill()

        img.unlockFocus()
        return img
    }
}
