import AccessibilityCore
import ActionDSL
import AppKit
import WebKit

/// Only addresses the dedicated test process. No real browser, model or global input.
@MainActor
enum PageCheck {
    enum Failure: Error { case unavailable, incomplete, disclosure, stale, wrongProject, hiddenTarget }

    static func serve(simulate: Bool) throws {
        let html = try String(contentsOfFile: "Evals/Use-Labor.html", encoding: .utf8)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let window = NSWindow(contentRect: NSRect(x: 18, y: 30, width: 930, height: 660),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "PrivateFixture"
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: NSRect(x: 150, y: 0, width: 780, height: 660), configuration: config)
        window.contentView?.addSubview(web)
        let sidebar = NSButton(title: "PrivateFixture", target: nil, action: nil)
        sidebar.frame = NSRect(x: 4, y: 450, width: 135, height: 40)
        window.contentView?.addSubview(sidebar)
        // Scroll the outer document so the clipped May button overlaps the
        // visible release button. The project selection scrolls the inner list.
        let exercise = """
        <script>
        addEventListener("load", () => window.scrollTo(0, 318));
        document.getElementById("south").addEventListener("click", () => {
          const list = document.getElementById("stack");
          list.scrollTop = list.scrollHeight;
        });
        </script>
        """
        if simulate {
            window.ignoresMouseEvents = true
            window.alphaValue = 0
            window.orderBack(nil)
            web.loadHTMLString(html, baseURL: nil)
            LabRun.serve(web)
            DispatchQueue.main.asyncAfter(deadline: .now() + 480) { exit(2) }
            withExtendedLifetime(window) { app.run() }
            return
        }
        web.loadHTMLString(html + exercise, baseURL: nil)
        window.orderFrontRegardless()
        // The helper receives one fixed signal. Keep the user's app active.
        DispatchQueue.global().async {
            guard FileHandle.standardInput.readData(ofLength: 1) == Data([1]) else { return }
            DispatchQueue.main.async { web.evaluateJavaScript("document.getElementById('south').click()") }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { exit(2) }
        withExtendedLifetime(window) { app.run() }
    }

    static func run() async throws {
        guard AXIsProcessTrusted() else { throw Failure.unavailable }
        let child = Process()
        child.executableURL = Bundle.main.executableURL
        child.arguments = ["ax-page-fixture"]
        let control = Pipe()
        child.standardInput = control
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        let pid = child.processIdentifier
        let graph = AXSnapshotter()
        var diagnostics = "No active test window"
        let deadline = ContinuousClock.now.advanced(by: .seconds(7))
        repeat {
            try await Task.sleep(for: .milliseconds(90))
            guard child.isRunning, let app = NSRunningApplication(processIdentifier: pid) else { continue }
            let snap = graph.captureSnapshot(for: app, raw: true)
            diagnostics = "active=\(app.isActive) fixture=\(snap.windowTitle == "PrivateFixture") web=\(snap.root?.webDocument != nil) details=\(snap.root?.matches("Details").count ?? -1)"
            guard snap.windowTitle == "PrivateFixture", let root = snap.root,
                  let web = root.webDocument, !web.matches("Details").isEmpty else { continue }
            guard let display = root.frame, let page = snap.pageOnly(in: display), let tree = page.root,
                  let may = web.matches("Mai").first, let november = web.matches("November").first,
                  !tree.matches("Freigeben").isEmpty else { continue }
            let compact = page.renderInteractiveSummary(transform: nil)
            let inspect = page.renderCompact(transform: nil)
            guard !compact.contains("PrivateFixture"), !inspect.contains("PrivateFixture"),
                  inspect.contains("Scope: visible web page") else { throw Failure.disclosure }
            guard !compact.contains("Mai"), !inspect.contains("November"),
                  graph.liveNode(may.id, pid: pid) == nil,
                  graph.liveNode(november.id, pid: pid) == nil else { throw Failure.hiddenTarget }
            guard let january = tree.matches("Januar").first,
                  graph.liveNode(january.id, pid: pid) != nil else { throw Failure.incomplete }
            let matches = tree.matches("Details")
            guard matches.count == 2, let south = matches.first(where: { node in
                compact.split(separator: "\n").contains { $0.hasPrefix("#\(node.id) ") && $0.contains("Projekt Süd") }
            }), graph.liveNode(south.id, pid: pid, expected: south) != nil else { throw Failure.wrongProject }
            try control.fileHandleForWriting.write(contentsOf: Data([1]))
            let change = try await graph.waitForPageChange(from: tree, in: app, display: display)
            guard change == .changed else { throw Failure.incomplete }
            for _ in 0..<24 {
                try await Task.sleep(for: .milliseconds(80))
                guard child.isRunning else { throw Failure.unavailable }
                let fresh = graph.captureSnapshot(for: app)
                guard let after = fresh.pageOnly(in: display), let newTree = after.root,
                      let visible = newTree.matches("November").first else { continue }
                guard graph.liveNode(january.id, pid: pid) == nil,
                      graph.liveNode(visible.id, pid: pid, expected: visible) != nil,
                      newTree.matches("Januar").isEmpty, newTree.matches("Mai").isEmpty
                else { throw Failure.stale }
                print("Verified page isolation, grouped duplicate controls, clipping, live IDs and inner scroll in WebKit.")
                return
            }
            throw Failure.incomplete
        } while ContinuousClock.now < deadline
        print(diagnostics)
        throw Failure.unavailable
    }
}
