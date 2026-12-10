import PDFKit
import XCTest
@testable import LessonStage

/// The region students see follows the iPad's shape: a portrait iPad at the
/// fit width shows the whole page; turned landscape, it shows a wide slice.
@MainActor
final class StageViewRegionTests: XCTestCase {
    private func letterDocument(pages: Int = 2) throws -> PDFDocument {
        let data = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 612, height: 792)).pdfData { context in
            for _ in 0..<pages { context.beginPage() }
        }
        return try XCTUnwrap(PDFDocument(data: data))
    }

    private func pdfView(_ size: CGSize, _ document: PDFDocument) -> PDFView {
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        let view = PDFView(frame: window.bounds)
        window.addSubview(view)
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.pageShadowsEnabled = false
        view.displaysPageBreaks = false
        view.document = document
        view.autoScales = true
        view.layoutIfNeeded()
        view.go(to: document.page(at: 0)!)
        view.layoutIfNeeded()
        return view
    }

    func testPortraitAtFitWidthIsTheWholePage() throws {
        let document = try letterDocument()
        let view = pdfView(CGSize(width: 612, height: 900), document)
        XCTAssertNil(StagePresenter.view(of: view, on: try XCTUnwrap(document.page(at: 0))))
    }

    func testLandscapeShowsAWideSliceOfThePage() throws {
        let document = try letterDocument()
        let view = pdfView(CGSize(width: 1366, height: 1024), document)
        let region = try XCTUnwrap(StagePresenter.view(of: view, on: try XCTUnwrap(document.page(at: 0))))
        XCTAssertEqual(region.w, 1, accuracy: 0.02)
        // 1024 tall at 1366/612 points per page point: 1024 / (792 × 2.23) ≈ 0.58
        XCTAssertEqual(region.h, 0.58, accuracy: 0.05)
        XCTAssertEqual(region.cx, 0.5, accuracy: 0.02)
        XCTAssertEqual(region.cy, region.h / 2, accuracy: 0.03) // the top of the page
    }
}
