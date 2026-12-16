import AccessibilityCore
import ActionDSL
import CaptureCore
@testable import CerebrasEngine
import Foundation
import XCTest

final class InteractionTests: XCTestCase {
    func testAppActionsNeverUseEmbeddedControlsEvenWithIdenticalLabel() {
        let pageButton = UIElementNode(id:5,role:"AXButton",title:"Appearance")
        let nested = UIElementNode(id:4,role:"AXGroup",children:[pageButton])
        let content = UIElementNode(id:3,role:"AXWebArea",url:"https://example.org/article",children:[nested])
        let native = UIElementNode(id:2,role:"AXButton",title:"Appearance")
        let window = UIElementTreePruner().prune(UIElementNode(id:1,role:"AXWindow",children:[native,content]))
        XCTAssertEqual(window.matches("Appearance").count,2)
        XCTAssertEqual(window.nativeControl("Appearance").map(\.id),[2])
        XCTAssertTrue(window.nativeControl("#5").isEmpty)
        XCTAssertEqual(window.webDocument?.id,3)
        XCTAssertEqual(window.webOrigin,"https://example.org")
        XCTAssertEqual(content.webOrigin,window.webOrigin)
        let otherPort = UIElementNode(id:6,role:"AXWebArea",url:"https://example.org:8443/path")
        XCTAssertNotEqual(window.webOrigin,otherPort.webOrigin)
        let parser = StreamingCommandParser()
        let scope = InteractionScope(classification:" application\n")
        for command in ["click 960,82","click left","press cmd+w","open_url https://example.com","text bad","move 15,33","hotkey screenshot","inspect","scroll -150"] {
            guard let action = parser.parseCompletedLine(command) else { XCTFail(command); continue }
            XCTAssertFalse(scope.permits(action), command)
        }
        let dialog = parser.parseCompletedLine("app_menu Darstellung…")
        XCTAssertEqual(dialog,.local(.appMenu("Darstellung…")))
        XCTAssertTrue(scope.permits(.local(.appMenu("Darstellung…"))))
        XCTAssertFalse(InteractionScope.document.permits(.local(.appMenu("Darstellung…"))))
        XCTAssertFalse(InteractionScope.human.permits(.press(keys:["return"])))
        XCTAssertFalse(InteractionScope(classification:"application\nclick 12,15").permits(.click(button:.left,count:1,point:nil)))
    }

    func testTimedInputAcceptsLongPhasesButRetainsTotalBound() throws {
        for t in [1501,2000,2500,3000,4000,6000,45000] {
            let plan = try XCTUnwrap(PracticePlan("1 h:\(t)"))
            XCTAssertEqual(plan.rhythm.durationMs,t)
        }
        XCTAssertEqual(PracticePlan("1 x:2000 x+y:700 x:1500 x+z:700 x:1200")?.rhythm.durationMs,6100)
        XCTAssertNil(PracticePlan("1 x:45001"))
        XCTAssertNil(PracticePlan("10 x:4501"))
        XCTAssertNil(PracticePlan("1 x:45000 s:25"))
        XCTAssertEqual(StreamingCommandParser().parseCompletedLine("rhythm 8 x:6000"),.local(.invalidTiming))
        XCTAssertNil(PracticePlan("1 cmd+s:500"))
    }

    func testMultipleAdjacentPlansHaveNoSpuriousRelease() throws {
        let focus = DesktopAction.click(button:.left,count:1,point:CGPoint(x:120,y:310))
        let a = DesktopAction.rhythm(try XCTUnwrap(PracticePlan("1 x:1200")),adapt:false)
        let b = DesktopAction.rhythm(try XCTUnwrap(PracticePlan("1 x+j:800")),adapt:false)
        let expected = DesktopAction.rhythm(try XCTUnwrap(PracticePlan("1 x:1200 x+j:800")),adapt:false)
        XCTAssertEqual(GameplayBurst.compile([focus,a,b]),[focus,expected])
        XCTAssertEqual(GameplayBurst.compile([a,.release,b]),[a,.release,b])
        XCTAssertTrue(GameplayBurst.allowsPrefix([.move(x:1,y:1,relative:false,speed:nil),focus]))
        XCTAssertFalse(GameplayBurst.allowsPrefix([focus,focus]))
        XCTAssertFalse(GameplayBurst.allowsPrefix([.press(keys:["escape"])]))
        XCTAssertFalse(GameplayBurst.permits(.press(keys:["cmd","s"])))
        XCTAssertFalse(GameplayBurst.permits(.press(keys:["meta","ctrl","f"])))
        XCTAssertTrue(GameplayBurst.permits(.press(keys:["j"])))
    }

    func testInconclusiveMotionDoesNotAuthorizeBlindRepetition() throws {
        var control = ContinuousControl(), feedback = MotionFeedback()
        for i in 0...10 {
            feedback.observe(Array(repeating:UInt8(i%2*180),count:MotionFeedback.width*MotionFeedback.height))
        }
        XCTAssertEqual(feedback.signal,"inconclusive motion")
        let p = try XCTUnwrap(PracticePlan("3 x:1500"))
        control.record(p,motion:feedback)
        control.record(p,motion:feedback)
        XCTAssertFalse(control.permits(try XCTUnwrap(PracticePlan("1 x:3000"))))
        XCTAssertNil(control.probe("x"))
        XCTAssertTrue(control.permits(try XCTUnwrap(PracticePlan("1 x+j:300 x:2000"))))
        control.record(p,motion:feedback,measuredProgress:true)
        XCTAssertTrue(control.permits(p))
    }

    func testRecoveryDoesNotResetJustBecauseTheModelInspected() {
        var progress = RecoveryProgress()
        for _ in 0..<3 { progress.record(failed:true,loop:false,acted:false,evidence:false) }
        progress.record(failed:false,loop:false,acted:false,evidence:false)
        XCTAssertEqual(progress.failures,3)
        progress.record(failed:false,loop:true,acted:true,evidence:false)
        progress.record(failed:true,loop:false,acted:false,evidence:false)
        XCTAssertTrue(progress.stalled)
        progress.record(failed:false,loop:false,acted:true,evidence:false)
        XCTAssertFalse(progress.stalled)
        XCTAssertEqual(progress.failures,0)
    }

    func testAnimationKeepsOnlyTheLastPairOfFrames() {
        let rect = CGRect(x:0,y:0,width:16,height:16)
        let region = DisplayRegion(displayID:1,desktopBounds:rect,pictureRect:rect,isPrimaryView:true,isMouseDisplay:true)
        var visual = VisualContext()
        var messages:[[String:Any]] = [["role":"system","content":"instructions"]]
        for n in 1...12 {
            let frame = CapturedFrame(jpegData:Data([UInt8(n)]),pictureSize:rect.size,transform:.init(pictureSize:rect.size,regions:[region],primaryRegion:region),capturedAt:Date(),monotonicSeconds:1,captureMs:0,encodeMs:0,tileDiffScore:0,cursorPicturePoint:nil,displaySummary:"test")
            XCTAssertEqual(visual.append(frame,observation:"Frame time: \(n)",to:&messages,compareMotion:true),n == 1 ? "full" : "comparison")
            let images = messages.compactMap { $0["content"] as? [[String:Any]] }.flatMap { $0 }.compactMap { ($0["image_url"] as? [String:String])?["url"] }
            XCTAssertEqual(images.count,min(n,2))
            if n > 1 { XCTAssertTrue(images[0].hasSuffix(Data([UInt8(n-1)]).base64EncodedString())) }
        }
    }
}
