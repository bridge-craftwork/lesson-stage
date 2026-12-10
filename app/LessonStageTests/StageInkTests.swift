import PDFKit
import PencilKit
import XCTest
@testable import LessonStage

final class StageInkTests: XCTestCase {
    private let letter = StagePageGeometry(size: CGSize(width: 612, height: 792))

    private func stroke(_ points: [CGPoint], ink: PKInk.InkType = .pen, color: UIColor = .red, width: CGFloat = 4.5,
                        transform: CGAffineTransform = .identity) -> PKStroke {
        let path = PKStrokePath(controlPoints: points.enumerated().map { i, p in
            PKStrokePoint(location: p, timeOffset: TimeInterval(i) * 0.01, size: CGSize(width: width, height: width),
                          opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
        }, creationDate: Date())
        return PKStroke(ink: PKInk(ink, color: color), path: path, transform: transform)
    }

    func testPenStrokeBecomesPageRelativeTopLeftPoints() throws {
        let s = try XCTUnwrap(StageInk.stroke(stroke([CGPoint(x: 61.2, y: 79.2), CGPoint(x: 306, y: 396)]), page: letter))
        XCTAssertEqual(s.tool, "pen")
        let first = try XCTUnwrap(s.points.first), last = try XCTUnwrap(s.points.last)
        XCTAssertEqual(first[0], 0.1, accuracy: 0.001)
        XCTAssertEqual(first[1], 0.1, accuracy: 0.001)
        XCTAssertEqual(last[0], 0.5, accuracy: 0.001)
        XCTAssertEqual(last[1], 0.5, accuracy: 0.001)
        XCTAssertEqual(first[2], 4.5 / 612, accuracy: 0.00001, "each point carries the nib width")
        XCTAssertEqual(s.width, 4.5 / 612, accuracy: 0.00001)
        XCTAssertTrue(s.color.hasPrefix("#"))
        XCTAssertEqual(s.color.count, 7)
    }

    func testAStraightRunIsJustItsEnds() throws {
        let pts = (0...100).map { CGPoint(x: 100 + CGFloat($0) * 0.05, y: 100) } + [CGPoint(x: 300, y: 100)]
        let s = try XCTUnwrap(StageInk.stroke(stroke(pts), page: letter))
        XCTAssertLessThan(s.points.count, 10)
        XCTAssertEqual(s.points.last?[0] ?? 0, 300.0 / 612, accuracy: 0.001)
    }

    func testTheStrokeTransformIsApplied() throws {
        let s = try XCTUnwrap(StageInk.stroke(
            stroke([CGPoint(x: 0, y: 0), CGPoint(x: 10, y: 0)], transform: CGAffineTransform(translationX: 306, y: 396)),
            page: letter))
        XCTAssertEqual(s.points.first?[0] ?? 0, 0.5, accuracy: 0.001)
        XCTAssertEqual(s.points.first?[1] ?? 0, 0.5, accuracy: 0.001)
    }

    func testACurveFollowsTheDrawnSplineAndPressureVaries() throws {
        // a spiral drawn with the nib growing from 2 to 8 points
        let pts = (0...60).map { i -> CGPoint in
            let a = Double(i) / 60 * 4 * .pi, r = 20 + Double(i)
            return CGPoint(x: 300 + r * cos(a), y: 400 + r * sin(a))
        }
        let path = PKStrokePath(controlPoints: pts.enumerated().map { i, p in
            let nib = 2 + 6 * CGFloat(i) / 60
            return PKStrokePoint(location: p, timeOffset: TimeInterval(i) * 0.01, size: CGSize(width: nib, height: nib),
                                 opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
        }, creationDate: Date())
        let s = try XCTUnwrap(StageInk.stroke(PKStroke(ink: PKInk(.pen, color: .blue), path: path), page: letter))
        XCTAssertGreaterThan(s.points.count, 60, "more points than the spline's controls: the curve itself")
        XCTAssertLessThan(s.points.count, 1200)
        // every sent point is on the drawn curve
        let curve = path.interpolatedPoints(by: .distance(0.1)).map { CGPoint(x: $0.location.x / 612, y: $0.location.y / 792) }
        for p in s.points {
            let d = curve.map { hypot($0.x - p[0], $0.y - p[1]) }.min() ?? 1
            XCTAssertLessThan(d, 0.0005)
        }
        XCTAssertLessThan(s.points.first![2], s.points.last![2], "the nib widens along the stroke")
    }

    func testMarkerInkIsAHighlighter() throws {
        let s = try XCTUnwrap(StageInk.stroke(stroke([CGPoint(x: 10, y: 10), CGPoint(x: 90, y: 10)], ink: .marker, width: 18), page: letter))
        XCTAssertEqual(s.tool, "highlighter")
    }

    func testTheIdIsStableForTheSameStroke() {
        let s = stroke([CGPoint(x: 10, y: 10), CGPoint(x: 90, y: 40)])
        XCTAssertEqual(StageInk.id(for: s), StageInk.id(for: s))
        let drawing = PKDrawing(strokes: [s])
        let reloaded = try? PKDrawing(data: drawing.dataRepresentation())
        XCTAssertEqual(reloaded.map { StageInk.id(for: $0.strokes[0]) }, StageInk.id(for: s),
                       "ids must survive the sidecar round trip, or a reopened lesson resends its ink")
    }

    func testAHighlightIsOneThickLinePerRectInPageSpace() {
        // PDF space is y-up: a rect 20pt tall whose top is 92pt below the page top.
        let h = TextHighlight(rects: [CGRect(x: 61.2, y: 680, width: 244.8, height: 20)], color: .yellow)
        let strokes = StageInk.strokes(for: h, page: letter)
        XCTAssertEqual(strokes.count, 1)
        let s = strokes[0]
        XCTAssertEqual(s.tool, "highlighter")
        XCTAssertEqual(s.points[0][0], 0.1, accuracy: 0.001)
        XCTAssertEqual(s.points[1][0], 0.5, accuracy: 0.001)
        XCTAssertEqual(s.points[0][1], (792 - 690) / 792.0, accuracy: 0.001)
        XCTAssertEqual(s.width, 20 / 612.0, accuracy: 0.0001)
        XCTAssertTrue(s.id.hasSuffix("-0-yellow"))
    }

    func testRecolouringAHighlightChangesItsIds() {
        var h = TextHighlight(rects: [CGRect(x: 10, y: 10, width: 100, height: 12)], color: .yellow)
        let before = StageInk.strokes(for: h, page: letter).map(\.id)
        h.color = .orange
        XCTAssertNotEqual(StageInk.strokes(for: h, page: letter).map(\.id), before)
    }

    func testARealPageGeometryUsesItsDisplayBox() throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 792, height: 612))
        let page = try XCTUnwrap(PDFPage(image: renderer.image { _ in }))
        let g = StagePageGeometry(page: page, box: .cropBox)
        XCTAssertEqual(g.size.width, 792, accuracy: 0.5)
        let top = g.relative(pagePoint: CGPoint(x: 0, y: 612))
        XCTAssertEqual(top.y, 0, accuracy: 0.001)
        page.rotation = 90
        let turned = StagePageGeometry(page: page, box: .cropBox)
        XCTAssertEqual(turned.size.width, 612, accuracy: 0.5)
    }
}
