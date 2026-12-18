import AccessibilityCore
import ActionDSL
import AppKit
import InputCore
import WebKit

/// A separate process owns every target. No global pointer/keyboard events,
/// model calls, recording, or interaction with existing windows.
@MainActor
final class DesktopCheck: NSObject {
    struct Step: Decodable {
        let goal: String
        let buttons: [String]
        let target: Int
    }
    enum Failure: Error { case documentUnavailable, invalidDataset, missingAccessibility, fixtureUnavailable, wrongResult(Int), rejected(Int) }

    private static let page = URL(string: "https://fixture.example/overview?q=demo")!
    private let steps: [Step]
    private var index = 0
    private var window: NSWindow!

    init(path: String) throws {
        steps = try JSONDecoder().decode([Step].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        guard !steps.isEmpty, steps.allSatisfy({ (2...5).contains($0.buttons.count) && $0.buttons.indices.contains($0.target) })
        else { throw Failure.invalidDataset }
    }

    private func render() {
        let view = NSView(frame: window.contentView!.bounds)
        if index < steps.count {
            for (i, label) in steps[index].buttons.enumerated() {
                let button = NSButton(title: label, target: self, action: #selector(selected(_:)))
                button.tag = i
                button.frame = CGRect(x: 18, y: 180 - i * 40, width: 250, height: 32)
                view.addSubview(button)
            }
        } else {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            let web = WKWebView(frame: view.bounds, configuration: configuration)
            view.addSubview(web)
            web.loadSimulatedRequest(URLRequest(url: Self.page), responseHTML: "<h1>Overview</h1><p>All steps verified.</p>")
        }
        window.contentView = view
        window.title = "Use Evaluation \(index)"
    }

    @objc private func selected(_ sender: NSButton) {
        guard index < steps.count, sender.tag == steps[index].target else {
            window.title = "Wrong selection"
            return
        }
        index += 1
        render()
    }

    func serve() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        window = NSWindow(contentRect: NSRect(x: 60, y: 80, width: 286, height: 226),
                          styleMask: [.titled], backing: .buffered, defer: false)
        render()
        window.makeKeyAndOrderFront(nil)
        app.activate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { exit(2) }
        app.run()
    }

    func run(path: String) async throws {
        guard DesktopExecutor.hasAccessibilityPermission(prompt: false) else { throw Failure.missingAccessibility }
        let child = Process()
        child.executableURL = Bundle.main.executableURL
        child.arguments = ["ax-fixture", path]
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        let pid = child.processIdentifier
        let graph = AXSnapshotter()
        for i in 0...steps.count {
            let deadline = ContinuousClock.now.advanced(by: .seconds(4))
            var root: UIElementNode?
            repeat {
                guard child.isRunning else { throw Failure.fixtureUnavailable }
                if let app = NSRunningApplication(processIdentifier: pid), app.isActive {
                    let snapshot = graph.captureSnapshot(for: app)
                    if snapshot.windowTitle == "Wrong selection" { throw Failure.wrongResult(i) }
                    if snapshot.windowTitle == "Use Evaluation \(i)" { root = snapshot.root }
                }
                if root != nil { break }
                try await Task.sleep(for: .milliseconds(40))
            } while ContinuousClock.now < deadline
            guard let root else { throw Failure.fixtureUnavailable }
            if i == steps.count { break }
            let action = LocalIntent.command(steps[i].goal, installed: { _ in false }, uniqueControl: {
                let nodes = root.matches($0)
                return nodes.count == 1 && nodes[0].isInteractiveRole && nodes[0].frame?.isEmpty == false
            })
            guard case let .local(.press(label)) = action, let node = root.matches(label).first,
                  child.isRunning, graph.liveNode(node.id, pid: pid, focus: false, expected: node) != nil
            else { throw Failure.rejected(i) }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        let expected = NavigationTarget(Self.page)!
        let wrong = NavigationTarget(URL(string: "https://fixture.example/overview?q=other")!)!
        repeat {
            guard child.isRunning, let app = NSRunningApplication(processIdentifier: pid), app.isActive else {
                throw Failure.fixtureUnavailable
            }
            if await graph.hasDestination(expected, in: app) {
                guard await !graph.hasDestination(wrong, in: app) else { throw Failure.documentUnavailable }
                print("Verified \(steps.count) native AX transitions and WebKit destination in a separate fixture process")
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        } while ContinuousClock.now < deadline
        throw Failure.documentUnavailable
    }
}
