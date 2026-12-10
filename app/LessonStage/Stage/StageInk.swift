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

        // The path's points are the control points of the spline PencilKit
        // draws, not points on the line: joining them straight gave a spiral
        // visible bumps. Sample the drawn curve itself, densely, then keep only
        // the points the shape needs (a straight run needs its two ends).
        let scale = sqrt(t.a * t.a + t.c * t.c)
        let step = max(0.2, 0.0004 * size.width)
        var samples: [Sample] = stroke.path.interpolatedPoints(by: .distance(step)).map {
            Sample(at: $0.location.applying(t), nib: Double($0.size.width) * scale)
        }
        if samples.isEmpty {
            samples = stroke.path.map { Sample(at: $0.location.applying(t), nib: Double($0.size.width) * scale) }
        }
        var kept = simplify(samples, tolerance: 0.00015 * size.width, nibTolerance: 0.04)
        if kept.count > maxPoints {
            let stride = Double(kept.count) / Double(maxPoints)
            let last = kept[kept.count - 1]
            kept = (0..<maxPoints - 1).map { kept[Int(Double($0) * stride)] } + [last]
        }

        // Pressure: each point carries the nib's width there (a fraction of the
        // page width), so a firm-then-light stroke thins as it does on the iPad.
        // `width` stays the average, for viewers that draw one width.
        func fraction(_ nib: Double) -> Double { min(0.2, max(0.0002, nib / size.width)) }
        let points = kept.map { [round4($0.at.x / size.width), round4($0.at.y / size.height), round5(fraction($0.nib))] }
        let width = fraction(kept.reduce(0.0) { $0 + $1.nib } / Double(kept.count))

        let isMarker = stroke.ink.inkType == .marker
        return StageStroke(
            id: id(for: stroke),
            tool: isMarker ? "highlighter" : "pen",
            color: hex(stroke.ink.color),
            width: round5(width),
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

    private static func round4(_ v: CGFloat) -> Double {
        (Double(v) * 10_000).rounded() / 10_000
    }

    private static func round5(_ v: Double) -> Double {
        (v * 100_000).rounded() / 100_000
    }

    struct Sample {
        let at: CGPoint
        let nib: Double
    }

    /// Ramer–Douglas–Peucker: drop the points that lie within `tolerance` of
    /// the line between their neighbours and whose nib width is within
    /// `nibTolerance` (relative) of the straight blend between them.
    static func simplify(_ points: [Sample], tolerance: CGFloat, nibTolerance: Double) -> [Sample] {
        guard points.count > 2 else { return points }
        var keep = [Bool](repeating: false, count: points.count)
        keep[0] = true
        keep[points.count - 1] = true
        var stack = [(0, points.count - 1)]
        while let (a, b) = stack.popLast() {
            guard b > a + 1 else { continue }
            let p = points[a].at, q = points[b].at
            let dx = q.x - p.x, dy = q.y - p.y
            let length = hypot(dx, dy)
            var worst = -1, worstOff: CGFloat = 0
            for i in (a + 1)..<b {
                let r = points[i].at
                let off = length > 0 ? abs(dy * (r.x - p.x) - dx * (r.y - p.y)) / length : hypot(r.x - p.x, r.y - p.y)
                let u = Double(i - a) / Double(b - a)
                let blend = points[a].nib + (points[b].nib - points[a].nib) * u
                let nibOff = abs(points[i].nib - blend) / max(blend, 0.1)
                let score = max(off / tolerance, CGFloat(nibOff / nibTolerance))
                if score > 1, score > worstOff { worst = i; worstOff = score }
            }
            if worst >= 0 {
                keep[worst] = true
                stack.append((a, worst))
                stack.append((worst, b))
            }
        }
        return points.indices.filter { keep[$0] }.map { points[$0] }
    }
}
