import PDFKit
import PencilKit
import UIKit

/// One mark as the stage protocol carries it (bridge-table-service
/// `docs/stage-protocol.md`): page-relative points, 0–1 from the top-left of
/// the page as displayed, and a width as a fraction of the page width. Every
/// student's browser draws it over its own copy of the page.
struct StageStroke: Equatable {
    let id: String
    /// "pen" or "highlighter" (drawn translucent by the viewers).
    let tool: String
    let color: String
    let width: Double
    let points: [[Double]]

    var json: [String: Any] {
        ["id": id, "tool": tool, "color": color, "width": width, "points": points]
    }
}

/// The page as the viewers see it: its display box, turned by its rotation.
/// PencilKit's canvas is sized to the same thing by PDFKit's overlay provider,
/// so a canvas point divided by `size` is page-relative.
struct StagePageGeometry {
    let size: CGSize
    private let pageToDisplay: CGAffineTransform

    init(page: PDFPage, box: PDFDisplayBox) {
        let bounds = page.bounds(for: box)
        let turned = (page.rotation / 90) % 2 != 0
        size = turned ? CGSize(width: bounds.height, height: bounds.width) : bounds.size
        // Page space (y-up, from the box's origin, unrotated) → the rotated
        // box's space (y-up, origin bottom-left).
        pageToDisplay = page.transform(for: box)
    }

    /// For tests: a plain unrotated page of this size.
    init(size: CGSize) {
        self.size = size
        pageToDisplay = .identity
    }

    /// A point in PDF page space as page-relative, top-left origin.
    func relative(pagePoint p: CGPoint) -> CGPoint {
        let q = p.applying(pageToDisplay)
        return CGPoint(x: q.x / size.width, y: 1 - q.y / size.height)
    }
}

enum StageInk {
    /// The most points a stroke may carry (the service's limit).
    static let maxPoints = 5000

    /// A stable id for a PencilKit stroke. PencilKit gives strokes no identity,
    /// but `randomSeed` is set per stroke when it is drawn and kept when the
    /// drawing is saved; the point count and start pin it further.
    static func id(for stroke: PKStroke) -> String {
        let first = stroke.path.first?.location.applying(stroke.transform) ?? .zero
        return "k\(stroke.randomSeed)-\(stroke.path.count)-\(Int(first.x.rounded()))-\(Int(first.y.rounded()))"
    }

    /// A PencilKit stroke (canvas coordinates: top-left origin, page points) as
    /// a stage stroke. Nil for an empty stroke or a page with no size.
    static func stroke(_ stroke: PKStroke, page: StagePageGeometry) -> StageStroke? {
        let size = page.size
        guard size.width > 0, size.height > 0, !stroke.path.isEmpty else { return nil }
        let t = stroke.transform

        // Drop points closer than ~0.15% of the page: the path stays smooth and
        // a long stroke stays small on the wire.
        let minStep = 0.0015 * size.width
        var kept: [CGPoint] = []
        for point in stroke.path {
            let q = point.location.applying(t)
            if let last = kept.last, hypot(q.x - last.x, q.y - last.y) < minStep { continue }
            kept.append(q)
        }
        if let end = stroke.path.last?.location.applying(t), kept.last != end, kept.count > 0 {
            kept.append(end)
        }
        if kept.count > maxPoints {
            let step = Double(kept.count) / Double(maxPoints)
            kept = (0..<maxPoints).map { kept[Int(Double($0) * step)] }
        }
        let points = kept.map { [round3($0.x / size.width), round3($0.y / size.height)] }

        // Width: the stroke's average nib size, scaled by its transform.
        let scale = sqrt(t.a * t.a + t.c * t.c)
        let nib = stroke.path.reduce(0.0) { $0 + Double($1.size.width) } / Double(stroke.path.count)
        let width = min(0.2, max(0.0005, nib * scale / size.width))

        let isMarker = stroke.ink.inkType == .marker
        return StageStroke(
            id: id(for: stroke),
            tool: isMarker ? "highlighter" : "pen",
            color: hex(stroke.ink.color),
            width: (width * 100_000).rounded() / 100_000,
            points: points
        )
    }

    /// A text highlight as highlighter strokes, one per line rect: a thick line
    /// along the rect's long side, as wide as the rect is tall. The colour is in
    /// the id, so recolouring a highlight replaces its strokes.
    static func strokes(for highlight: TextHighlight, page: StagePageGeometry) -> [StageStroke] {
        let size = page.size
        guard size.width > 0, size.height > 0 else { return [] }
        return highlight.rects.enumerated().compactMap { index, rect in
            let corners = [
                CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.maxY),
            ].map { page.relative(pagePoint: $0) }
            let xs = corners.map(\.x), ys = corners.map(\.y)
            guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else { return nil }
            let wide = (maxX - minX) * size.width
            let tall = (maxY - minY) * size.height
            guard wide > 0.5, tall > 0.5 else { return nil }
            let points: [[Double]]
            let thickness: Double
            if wide >= tall {
                let y = round3((minY + maxY) / 2)
                points = [[round3(minX), y], [round3(maxX), y]]
                thickness = tall
            } else {
                let x = round3((minX + maxX) / 2)
                points = [[x, round3(minY)], [x, round3(maxY)]]
                thickness = wide
            }
            return StageStroke(
                id: "h\(highlight.id.uuidString.prefix(8).lowercased())-\(index)-\(highlight.color.rawValue)",
                tool: "highlighter",
                color: hex(highlight.color.uiColor),
                width: min(0.2, (thickness / size.width * 100_000).rounded() / 100_000),
                points: points
            )
        }
    }

    /// `#rrggbb`, resolved for a light page (the canvas draws in light mode).
    static func hex(_ color: UIColor) -> String {
        let resolved = color.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        resolved.getRed(&r, green: &g, blue: &b, alpha: &a)
        func byte(_ v: CGFloat) -> Int { Int((min(1, max(0, v)) * 255).rounded()) }
        return String(format: "#%02x%02x%02x", byte(r), byte(g), byte(b))
    }

    private static func round3(_ v: CGFloat) -> Double {
        (Double(v) * 1000).rounded() / 1000
    }
}
