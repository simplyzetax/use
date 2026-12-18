@testable import AccessibilityCore
import ActionDSL
import AppKit
import CaptureCore
import XCTest

final class PageObservationTests: XCTestCase {
    let screen = CGRect(x: 0, y: 0, width: 900, height: 700)
    let viewport = CGRect(x: 150, y: 80, width: 700, height: 580)
    var transform: CoordinateTransform {
        let region = DisplayRegion(displayID: 1, desktopBounds: screen, pictureRect: screen,
                                   isPrimaryView: true, isMouseDisplay: true)
        return .init(pictureSize: screen.size, regions: [region], primaryRegion: region)
    }

    private func fixture(scrolled: Bool = false, reversed: Bool = false, split: Bool = false,
                         secure: Bool = false) -> AccessibilitySnapshot {
        func button(_ id: Int, _ title: String, _ x: Int, _ y: Int) -> UIElementNode {
            UIElementNode(id: id, role: "AXButton", title: title, frame: CGRect(x: x, y: y, width: 100, height: 30))
        }
        let start = scrolled ? -200 : 405
        let months = ["Januar","Februar","März","April","Mai","Juni","Juli","August","September","Oktober","November"]
            .enumerated().map { button(30 + $0.offset, $0.element, 200, start + $0.offset * 60) }
        let archive = UIElementNode(id: 5, role: "AXGroup", descriptionText: "Archiv",
            frame: CGRect(x: 185, y: 390, width: 300, height: 116), children: months)
        var projects = [UIElementNode]()
        for (index, title) in ["Projekt Nord", "Projekt Süd"].enumerated() {
            let x = (reversed ? 1 - index : index) * 300 + 200
            projects.append(.init(id: index + 10, role: "AXGroup", descriptionText: title,
                frame: CGRect(x: x, y: 200, width: 220, height: 90),
                children: [button(index + 20, "Details", x, 230)]))
        }
        let page = UIElementNode(id: 4, role: "AXWebArea", url: "file:///PRIVATE/token",
            frame: CGRect(x: 150, y: -300, width: 700, height: 1600),
            children: projects + [archive, button(70,"Freigeben",200,630), button(71,"Hidden",200,30)])
        let scroll = UIElementNode(id: 3, role: "AXScrollArea", frame: viewport, children: [page])
        let root = UIElementNode(id: 1, role: "AXWindow", title: "PRIVATE", frame: screen,
            children: [button(2,"PRIVATE",0,200),scroll] + (split ? [page] : []))
        return AccessibilitySnapshot(appName: "Browser", bundleID: nil, windowTitle: "PRIVATE", isSecureInputActive: secure,
            selectedText: "PRIVATE", focusedElementSummary: "PRIVATE", root: root, captureMs: 1)
    }

    func testInspectNeverExportsWindowMetadataOrLocalURLs() throws {
        for reversed in [true,false] {
            let original = fixture(reversed: reversed)
            let page = try XCTUnwrap(original.pageOnly(in: screen))
            XCTAssertEqual(page.root?.frame, viewport)
            XCTAssertNil(page.selectedText)
            XCTAssertNil(page.focusedElementSummary)
            XCTAssertNil(page.windowTitle)
            let summary = page.renderInteractiveSummary(transform: transform)
            let inspection = original.renderCompact(transform: transform)
            for output in [summary, inspection, page.renderCompact(transform: nil)] {
                XCTAssertFalse(output.contains("PRIVATE"))
                XCTAssertFalse(output.contains("Hidden"))
                XCTAssertTrue(output.contains("Januar"))
                XCTAssertTrue(output.contains("Freigeben"))
                XCTAssertFalse(output.contains("Mai"))
                XCTAssertFalse(output.contains("November"))
            }
            for (id, name) in [(20,"Projekt Nord"), (21,"Projekt Süd")] {
                XCTAssertTrue(summary.split(separator: "\n").contains {
                    $0.hasPrefix("#\(id) ") && $0.contains(name) && $0.contains("Details")
                }, summary)
            }
        }
        for unavailable in [fixture(split: true), fixture(secure: true)] {
            XCTAssertNil(unavailable.pageOnly(in: screen))
            XCTAssertFalse(unavailable.renderCompact(transform: nil).contains("PRIVATE"))
        }
    }

    func testPageSelectionCountsDoNotExposeSecureFields() throws {
        var root = try XCTUnwrap(fixture().pageOnly(in: screen)?.root)
        root.children.append(.init(id: 86, role: "AXTextField", title: "Referenz", isFocused: true,
                                   selectionLength: 7, frame: CGRect(x: 180, y: 120, width: 140, height: 30)))
        root.children.append(.init(id: 87, role: "AXTextField", subrole: "AXSecureTextField", value: "PRIVATE",
                                   frame: CGRect(x: 350, y: 120, width: 140, height: 30)))
        let snapshot = AccessibilitySnapshot(appName: "Test", bundleID: nil, windowTitle: nil,
            isSecureInputActive: false, selectedText: "PRIVATE", focusedElementSummary: nil, root: root, captureMs: 1)
        for text in [snapshot.renderInteractiveSummary(transform: transform), snapshot.renderCompact(transform: nil)] {
            XCTAssertTrue(text.contains("selected=7"))
            XCTAssertFalse(text.contains("PRIVATE"))
        }
    }

    func testPageProgressIsBoundedAndNeverReplaysFieldContents() throws {
        var history = PageProgress()
        let before = try XCTUnwrap(fixture().pageOnly(in: screen)?.root)
        var after = try XCTUnwrap(fixture(scrolled: true,reversed: true).pageOnly(in: screen)?.root)
        after.children.append(.init(id: 86, role: "AXTextField", value: "PRIVATE", isFocused: true,
                                    selectionLength: 7, frame: CGRect(x: 180, y: 120, width: 140, height: 30)))
        _ = history.record(before, turn:1, transform:transform)
        let diff = history.record(after, turn:2, transform:transform)
        for marker in ["appeared #40", "disappeared #30", "moved #20", "focus #86 selected=7"] {
            XCTAssertTrue(diff.contains(marker),diff)
        }
        XCTAssertFalse(diff.contains("PRIVATE"))
        for i in 3...22 { _ = history.record(after, turn:i, transform:transform) }
        XCTAssertFalse(history.record(after,turn:23,transform:transform).contains("T2 "))
        after.id = 42
        XCTAssertFalse(history.record(after,turn:24,transform:transform).contains("T23 "))
    }

    func testClippingBeforeAndAfterScroll() throws {
        for scrolled in [true,false] {
            let snap = fixture(scrolled: scrolled)
            let page = try XCTUnwrap(snap.pageOnly(in: screen)?.root)
            let summary = snap.renderInteractiveSummary(transform: transform)
            XCTAssertEqual(summary.contains("November"), scrolled)
            XCTAssertEqual(summary.contains("Januar"), !scrolled)
            XCTAssertFalse(summary.contains("Mai"))
            XCTAssertTrue(page.matches("#34").isEmpty)
            let hidden = scrolled ? "#30" : "#40"
            XCTAssertNil(PageAction.resolve(.local(.press(hidden)), root: page, transform: transform))
            XCTAssertNotNil(PageAction.resolve(.local(.press(scrolled ? "#40" : "#30")), root: page, transform: transform))
        }
    }

    func testPageModeStartsOnlyWithAnExplicitCommand() {
        for input in ["/page", "/page task", "  /PAGE\ntask", "/page\ttask"] {
            XCTAssertTrue(PageAction.requested(in: input))
        }
        for input in ["", "/pages", "explain /page", "go to /page"] {
            XCTAssertFalse(PageAction.requested(in: input))
        }
    }

    func testPageActionCannotTargetChromeOrHiddenSelectors() throws {
        let root = try XCTUnwrap(fixture().pageOnly(in: screen)?.root)
        let denied: [DesktopAction] = [.openApp("Finder"), .press(keys: ["cmd","l"]), .local(.press("#2")),
            .local(.press("Details")), .click(button: .left, count: 1, point: CGPoint(x: 100,y: 200)),
            .scroll(dy: -30, dx: 0, point: nil), .local(.waitFor(.window, "PRIVATE")),
            .clickText(query: "Mai", button: .left, count: 1, near: CGPoint(x: 250,y: 645))]
        for action in denied { XCTAssertNil(PageAction.resolve(action, root: root, transform: transform)) }
        guard case .observeChange = PageAction.resolve(.local(.waitFor(.semantic, "invoice appeared")), root:root, transform:transform)
        else { return XCTFail("Page waits must re-observe locally") }
        let targeted = DesktopAction.clickText(query:"Details",button:.left,count:1,near:CGPoint(x:530,y:245))
        guard case let .control(target, _) = PageAction.resolve(targeted, root:root,transform:transform)
        else { return XCTFail("Expected disambiguated action") }
        XCTAssertEqual(target.id,21)
    }

    func testMaskKeepsCoordinatesAndRemovesOutsidePixels() throws {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 900, pixelsHigh: 700,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        guard let pixels = rep.bitmapData else { return XCTFail() }
        memset(pixels, 255, rep.bytesPerRow * 700)
        let image = try XCTUnwrap(rep.representation(using: .jpeg, properties: [:]))
        let frame = CapturedFrame(jpegData: image, pictureSize: screen.size, transform: transform,
            capturedAt: Date(), monotonicSeconds: 0, captureMs: 0, encodeMs: 0, tileDiffScore: 0,
            cursorPicturePoint: CGPoint(x:50,y:50), displaySummary:"PRIVATE")
        let masked = try frame.showingOnly(viewport)
        XCTAssertEqual(masked.transform, transform)
        XCTAssertNil(masked.cursorPicturePoint)
        XCTAssertFalse(masked.displaySummary.contains("PRIVATE"))
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: masked.jpegData))
        for (x,y) in [(80,300),(300,56),(880,500),(400,685)] {
            XCTAssertLessThan(try XCTUnwrap(bitmap.colorAt(x:x,y:y)).redComponent,0.2)
        }
        XCTAssertGreaterThan(try XCTUnwrap(bitmap.colorAt(x:300,y:645)).redComponent,0.9)
        XCTAssertThrowsError(try frame.showingOnly(.zero))
    }
}
