import Foundation
import Observation
import PDFKit
import PencilKit

/// Mirrors what the teacher is showing to a class session's stage: the open
/// lesson PDF, the page in view, every mark on it (Pencil ink and text
/// highlights), and the zoom. Students' class pages in Bridge Classroom draw it
/// themselves; no video is sent.
///
/// It polls the reading view ten times a second while live rather than hooking
/// every place a page, mark or zoom can change: one place to read the state,
/// and each message is only sent when something actually differs.
@MainActor
@Observable
final class StagePresenter {
    let link = StageLink()

    /// Shown while the PDF uploads (the first time each lesson goes up).
    private(set) var busy: String?
    private(set) var lastError: String?

    private weak var session: LessonSession?
    private weak var host: PDFViewHost?
    private var timer: Timer?

    /// Local content hash → the service's hash, for PDFs already uploaded.
    private var uploaded: [String: String] = [:]
    private var uploading: String?
    /// The lesson on stage, by local content hash, and its service hash.
    private var activeLocal: String?
    private var activeHash: String?
    private var sentPage: Int?
    private var sentView: StageView?
    private var viewSentAt = Date.distantPast
    /// Stroke ids on the stage, by service hash and 0-based page.
    private var sent: [String: [Int: Set<String>]] = [:]
    private var inkRevision: [String: Int] = [:]

    /// The region of the page the teacher can see, page-relative: centre and
    /// size as fractions of the page. A landscape iPad at its fit width is
    /// about `w` 1, `h` 0.5, and students see that same landscape slice.
    struct StageView: Equatable {
        let cx: Double, cy: Double, w: Double, h: Double
        func near(_ other: StageView?) -> Bool {
            guard let other else { return false }
            return abs(w - other.w) / w < 0.01 && abs(h - other.h) / h < 0.01
                && abs(cx - other.cx) < 0.002 && abs(cy - other.cy) < 0.002
        }
        /// `z` too, for a service that only reads a zoom.
        var json: [String: Any] { ["w": w, "h": h, "cx": cx, "cy": cy, "z": (10_000 / w).rounded() / 10_000] }
    }

    init() {
        link.onWelcome = { [weak self] stage in self?.welcomed(stage) }
        link.onClosed = { [weak self] in self?.stopTimer() }
    }

    func attach(session: LessonSession, host: PDFViewHost) {
        self.session = session
        self.host = host
        #if DEBUG
        // `-stageCode <code>` joins at launch, for a scripted check.
        let arguments = ProcessInfo.processInfo.arguments
        if link.status == .idle, let flag = arguments.firstIndex(of: "-stageCode"),
           let code = arguments[safe: flag + 1] {
            start(code: code)
        }
        // `-stageDemo` draws a red circle and highlights a line on the open page,
        // then zooms in 3×, a few seconds after launch — the simulator can't
        // draw with PencilKit or pinch, so this is how the sender's ink and zoom
        // paths get exercised end to end.
        if arguments.contains("-stageDemo") {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(4))
                self?.runDemo()
            }
        }
        #endif
    }

    #if DEBUG
    private func runDemo() {
        guard let tab = session?.selectedTab, let drawings = tab.drawings,
              let pdfView = host?.pdfView, let page = pdfView.currentPage,
              let index = tab.document?.index(for: page) else { return }
        let size = StagePageGeometry(page: page, box: pdfView.displayBox).size
        let points = (0...36).map { i -> PKStrokePoint in
            let a = Double(i) / 36 * 2 * .pi
            return PKStrokePoint(location: CGPoint(x: size.width * (0.3 + 0.08 * cos(a)), y: size.height * (0.3 + 0.05 * sin(a))),
                                 timeOffset: Double(i) * 0.01, size: CGSize(width: 4.5, height: 4.5),
                                 opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
        }
        var drawing = drawings.drawing(forPage: index)
        drawing.strokes.append(PKStroke(ink: PKInk(.pen, color: PenColor.red.uiColor),
                                        path: PKStrokePath(controlPoints: points, creationDate: Date())))
        drawings.update(drawing, forPage: index)
        let bounds = page.bounds(for: pdfView.displayBox)
        drawings.addHighlight(TextHighlight(rects: [CGRect(x: bounds.minX + bounds.width * 0.1, y: bounds.minY + bounds.height * 0.5,
                                                           width: bounds.width * 0.5, height: 14)], color: .yellow), toPage: index)
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            pdfView.scaleFactor = pdfView.scaleFactorForSizeToFit * 3
        }
    }
    #endif

    func start(code: String) {
        lastError = nil
        link.connect(code: code)
    }

    /// Take the stage down for the class.
    func stop() {
        link.stop()
        stopTimer()
        reset()
    }

    private func reset() {
        activeLocal = nil
        activeHash = nil
        sentPage = nil
        sentView = nil
        sent = [:]
        inkRevision = [:]
        busy = nil
    }

    private func welcomed(_ stage: [String: Any]) {
        reset()
        // What the stage already shows from an earlier connection: our own
        // ink on its document, so marks erased while we were away come off.
        if let doc = stage["doc"] as? [String: Any], let hash = doc["hash"] as? String,
           let strokes = stage["strokes"] as? [String: Any] {
            var pages: [Int: Set<String>] = [:]
            for (key, list) in strokes {
                guard let page = Int(key), let list = list as? [[String: Any]] else { continue }
                let ids = list.compactMap { $0["id"] as? String }.filter { $0.hasPrefix("k") || $0.hasPrefix("h") }
                pages[page - 1] = Set(ids)
            }
            sent[hash] = pages
        }
        startTimer()
        tick()
    }

    private func startTimer() {
        stopTimer()
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    // MARK: - Keeping the stage in step

    private func tick() {
        guard link.isLive, let session, let tab = session.selectedTab,
              let document = tab.document, let drawings = tab.drawings else { return }
        let local = drawings.contentHash

        // 1. The document: upload once, then put it on stage.
        if activeLocal != local {
            guard let hash = uploaded[local] else {
                upload(tab, local: local)
                return
            }
            let page = currentPageIndex(document) ?? tab.pageIndex
            link.send([
                "t": "stage_doc",
                "doc": ["hash": hash, "kind": "pdf", "name": tab.title, "pages": document.pageCount],
                "page": page + 1,
            ])
            activeLocal = local
            activeHash = hash
            sentPage = page
            sentView = nil
            inkRevision[local] = nil
        }
        guard let hash = activeHash else { return }

        // 2. The page in view.
        if let page = currentPageIndex(document), page != sentPage {
            link.send(["t": "stage_page", "page": page + 1])
            sentPage = page
            sentView = nil // a page turn shows the whole page
        }

        // 3. Ink and highlights, when anything changed.
        if inkRevision[local] != drawings.revision {
            inkRevision[local] = drawings.revision
            syncInk(drawings, document: document, hash: hash)
        }

        // 4. The zoom, at most ~10 a second.
        if let pdfView = host?.pdfView, let page = pdfView.currentPage {
            let view = Self.view(of: pdfView, on: page)
            let changed = view == nil ? sentView != nil : !(view!.near(sentView))
            if changed, Date().timeIntervalSince(viewSentAt) > 0.09 {
                link.send(["t": "stage_view", "view": view?.json ?? NSNull()])
                sentView = view
                viewSentAt = Date()
            }
        }
    }

    private func currentPageIndex(_ document: PDFDocument) -> Int? {
        guard let pdfView = host?.pdfView, pdfView.document === document,
              let page = pdfView.currentPage else { return nil }
        return document.index(for: page)
    }

    private func upload(_ tab: LessonTab, local: String) {
        guard uploading != local else { return }
        uploading = local
        busy = "Sending “\(tab.title)” to the class…"
        let url = tab.url
        Task {
            defer {
                if uploading == local { uploading = nil }
                busy = nil
            }
            let data = await Task.detached(priority: .userInitiated) { LessonTab.coordinatedRead(url) }.value
            guard let data else {
                lastError = "Couldn’t read \(tab.title)."
                return
            }
            do {
                uploaded[local] = try await link.upload(data)
                tick()
            } catch {
                lastError = error.localizedDescription
            }
        }
    }

    private func syncInk(_ drawings: DrawingSet, document: PDFDocument, hash: String) {
        let box = host?.pdfView.displayBox ?? .cropBox
        var onStage = sent[hash] ?? [:]
        let pages = Set(drawings.drawings.keys).union(drawings.highlights.keys).union(onStage.keys)
        for index in pages.sorted() {
            guard let page = document.page(at: index) else { continue }
            let geometry = StagePageGeometry(page: page, box: box)
            var marks: [StageStroke] = []
            for stroke in drawings.drawing(forPage: index).strokes {
                if let s = StageInk.stroke(stroke, page: geometry) { marks.append(s) }
            }
            for highlight in drawings.highlights(forPage: index) {
                marks.append(contentsOf: StageInk.strokes(for: highlight, page: geometry))
            }
            let now = Set(marks.map(\.id))
            let before = onStage[index] ?? []
            let gone = before.subtracting(now)
            if !gone.isEmpty {
                link.send(["t": "stage_erase", "page": index + 1, "ids": Array(gone)])
            }
            for mark in marks where !before.contains(mark.id) {
                link.send(["t": "stage_stroke", "page": index + 1, "stroke": mark.json])
            }
            onStage[index] = now.isEmpty ? nil : now
        }
        sent[hash] = onStage
    }

    /// What the teacher can see of the page, as the stage carries it: the
    /// visible part of the page, page-relative. Nil (the whole page) when all of
    /// it is in view, or on a turned page.
    static func view(of pdfView: PDFView, on page: PDFPage) -> StageView? {
        guard page.rotation % 360 == 0 else { return nil }
        let bounds = page.bounds(for: pdfView.displayBox)
        let visible = pdfView.convert(pdfView.bounds, to: page).intersection(bounds)
        guard !visible.isNull, visible.width > 1, visible.height > 1,
              bounds.width > 0, bounds.height > 0 else { return nil }
        let w = min(1, visible.width / bounds.width)
        let h = min(1, visible.height / bounds.height)
        guard w < 0.98 || h < 0.98 else { return nil }
        let cx = (visible.midX - bounds.minX) / bounds.width
        let cy = (bounds.maxY - visible.midY) / bounds.height
        func r(_ v: CGFloat) -> Double { (Double(v) * 10_000).rounded() / 10_000 }
        return StageView(cx: r(cx), cy: r(cy), w: r(w), h: r(h))
    }
}
