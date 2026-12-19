import XCTest
@testable import ChengjingCore

final class GestureDetectorTests: XCTestCase {
    private let cmdFlag = GestureDetector.maskCommand
    private let rCmdFlags = GestureDetector.maskCommand | GestureDetector.deviceRightCommandMask
    private let lCmdFlags = GestureDetector.maskCommand | GestureDetector.deviceLeftCommandMask

    // KEY01: two holds each 310 ms, gap 360 ms -> triggers ONCE on 2nd release
    func testKEY01ExactBoundaryHoldAndGapTriggersOnSecondRelease() {
        let det = GestureDetector(targetSide: .right)
        let k = GestureDetector.keyCodeRightCommand

        XCTAssertEqual(det.process(.init(kind: .flagsChanged, keyCode: k, rawFlags: rCmdFlags, timestamp: 1.000), phase: .idle), .passThrough)
        XCTAssertEqual(det.process(.init(kind: .flagsChanged, keyCode: k, rawFlags: 0, timestamp: 1.310), phase: .idle), .passThrough)
        XCTAssertEqual(det.process(.init(kind: .flagsChanged, keyCode: k, rawFlags: rCmdFlags, timestamp: 1.670), phase: .idle), .passThrough)
        let finalDecision = det.process(.init(kind: .flagsChanged, keyCode: k, rawFlags: 0, timestamp: 1.980), phase: .idle)
        XCTAssertEqual(finalDecision, .emit(.startDictation))

        // Immediate extra release must not retrigger
        XCTAssertEqual(det.process(.init(kind: .flagsChanged, keyCode: k, rawFlags: 0, timestamp: 2.000), phase: .idle), .passThrough)
    }

    // KEY02: 311 ms hold or 361 ms gap -> must NOT trigger
    func testKEY02ExceedingHoldOrGapDoesNotTrigger() {
        let det = GestureDetector(targetSide: .right)
        let k = GestureDetector.keyCodeRightCommand

        // 311 ms first hold
        _ = det.process(.init(kind: .flagsChanged, keyCode: k, rawFlags: rCmdFlags, timestamp: 1.000), phase: .idle)
        _ = det.process(.init(kind: .flagsChanged, keyCode: k, rawFlags: 0, timestamp: 1.311), phase: .idle)
        _ = det.process(.init(kind: .flagsChanged, keyCode: k, rawFlags: rCmdFlags, timestamp: 1.400), phase: .idle)
        XCTAssertEqual(det.process(.init(kind: .flagsChanged, keyCode: k, rawFlags: 0, timestamp: 1.500), phase: .idle), .passThrough)

        // 361 ms gap
        let det2 = GestureDetector(targetSide: .right)
        _ = det2.process(.init(kind: .flagsChanged, keyCode: k, rawFlags: rCmdFlags, timestamp: 1.000), phase: .idle)
        _ = det2.process(.init(kind: .flagsChanged, keyCode: k, rawFlags: 0, timestamp: 1.100), phase: .idle)
        _ = det2.process(.init(kind: .flagsChanged, keyCode: k, rawFlags: rCmdFlags, timestamp: 1.461), phase: .idle)
        XCTAssertEqual(det2.process(.init(kind: .flagsChanged, keyCode: k, rawFlags: 0, timestamp: 1.561), phase: .idle), .passThrough)
    }

    // KEY03: mixed left/right, other modifiers, mouse click, Cmd+C never trigger and pass through
    func testKEY03InterruptionsNeverTriggerOrBreakShortcuts() {
        let det = GestureDetector(targetSide: .right)
        let r = GestureDetector.keyCodeRightCommand
        let l = GestureDetector.keyCodeLeftCommand

        // Mixed right then left
        _ = det.process(.init(kind: .flagsChanged, keyCode: r, rawFlags: rCmdFlags, timestamp: 1.0), phase: .idle)
        _ = det.process(.init(kind: .flagsChanged, keyCode: r, rawFlags: 0, timestamp: 1.1), phase: .idle)
        _ = det.process(.init(kind: .flagsChanged, keyCode: l, rawFlags: lCmdFlags, timestamp: 1.2), phase: .idle)
        XCTAssertEqual(det.process(.init(kind: .flagsChanged, keyCode: l, rawFlags: 0, timestamp: 1.3), phase: .idle), .passThrough)

        // Cmd+C passes through and cancels pending tap
        _ = det.process(.init(kind: .flagsChanged, keyCode: r, rawFlags: rCmdFlags, timestamp: 2.0), phase: .idle)
        let copyDown = det.process(.init(kind: .keyDown, keyCode: 8, rawFlags: rCmdFlags, timestamp: 2.05), phase: .idle)
        XCTAssertEqual(copyDown, .passThrough)
        _ = det.process(.init(kind: .flagsChanged, keyCode: r, rawFlags: 0, timestamp: 2.1), phase: .idle)
        _ = det.process(.init(kind: .flagsChanged, keyCode: r, rawFlags: rCmdFlags, timestamp: 2.2), phase: .idle)
        XCTAssertEqual(det.process(.init(kind: .flagsChanged, keyCode: r, rawFlags: 0, timestamp: 2.3), phase: .idle), .passThrough)

        // Mouse click cancels pending tap
        _ = det.process(.init(kind: .flagsChanged, keyCode: r, rawFlags: rCmdFlags, timestamp: 3.0), phase: .idle)
        _ = det.process(.init(kind: .flagsChanged, keyCode: r, rawFlags: 0, timestamp: 3.1), phase: .idle)
        XCTAssertEqual(det.process(.init(kind: .mouseDown, timestamp: 3.15), phase: .idle), .passThrough)
        _ = det.process(.init(kind: .flagsChanged, keyCode: r, rawFlags: rCmdFlags, timestamp: 3.2), phase: .idle)
        XCTAssertEqual(det.process(.init(kind: .flagsChanged, keyCode: r, rawFlags: 0, timestamp: 3.3), phase: .idle), .passThrough)

        // Simultaneous left + right Command
        let bothFlags = cmdFlag | GestureDetector.deviceLeftCommandMask | GestureDetector.deviceRightCommandMask
        _ = det.process(.init(kind: .flagsChanged, keyCode: r, rawFlags: bothFlags, timestamp: 4.0), phase: .idle)
        XCTAssertEqual(det.process(.init(kind: .flagsChanged, keyCode: r, rawFlags: 0, timestamp: 4.1), phase: .idle), .passThrough)
    }

    // KEY04: held Enter, rapid re-press, keypad Enter submit once and suppress keyUp/repeats
    func testKEY04EnterRepeatAndKeypadEnterSubmitOnlyOnce() {
        let det = GestureDetector(targetSide: .right)
        let ret = GestureDetector.keyCodeReturn
        let kp = GestureDetector.keyCodeKeypadEnter

        XCTAssertEqual(det.process(.init(kind: .keyDown, keyCode: ret, rawFlags: 0, timestamp: 1.0), phase: .listening), .suppress(.finishAndSubmit))
        XCTAssertEqual(det.process(.init(kind: .keyDown, keyCode: ret, rawFlags: 0, isAutoRepeat: true, timestamp: 1.1), phase: .listening), .suppress())
        XCTAssertEqual(det.process(.init(kind: .keyDown, keyCode: kp, rawFlags: 0, timestamp: 1.15), phase: .listening), .suppress())
        XCTAssertEqual(det.process(.init(kind: .keyUp, keyCode: ret, rawFlags: 0, timestamp: 1.2), phase: .finishing), .suppress())
        XCTAssertEqual(det.process(.init(kind: .keyDown, keyCode: kp, rawFlags: 0, timestamp: 1.3), phase: .polishing), .suppress())

        // Self-posted Return passes through untouched!
        XCTAssertEqual(
            det.process(.init(kind: .keyDown, keyCode: ret, rawFlags: 0, timestamp: 1.5, userData: AppMetadata.selfEventMarker), phase: .inserting),
            .passThrough
        )
    }

    // KEY05: double-tap same-side Command while listening finishes insert-only
    func testKEY05SecondDoubleTapDuringListeningEmitsInsertOnly() {
        let det = GestureDetector(targetSide: .left)
        let l = GestureDetector.keyCodeLeftCommand

        _ = det.process(.init(kind: .flagsChanged, keyCode: l, rawFlags: lCmdFlags, timestamp: 1.0), phase: .listening)
        _ = det.process(.init(kind: .flagsChanged, keyCode: l, rawFlags: 0, timestamp: 1.1), phase: .listening)
        _ = det.process(.init(kind: .flagsChanged, keyCode: l, rawFlags: lCmdFlags, timestamp: 1.2), phase: .listening)
        XCTAssertEqual(det.process(.init(kind: .flagsChanged, keyCode: l, rawFlags: 0, timestamp: 1.3), phase: .listening), .emit(.finishInsertOnly))

        // Ignored during finishing/polishing/inserting
        _ = det.process(.init(kind: .flagsChanged, keyCode: l, rawFlags: lCmdFlags, timestamp: 2.0), phase: .polishing)
        _ = det.process(.init(kind: .flagsChanged, keyCode: l, rawFlags: 0, timestamp: 2.1), phase: .polishing)
        _ = det.process(.init(kind: .flagsChanged, keyCode: l, rawFlags: lCmdFlags, timestamp: 2.2), phase: .polishing)
        XCTAssertEqual(det.process(.init(kind: .flagsChanged, keyCode: l, rawFlags: 0, timestamp: 2.3), phase: .polishing), .passThrough)
    }

    // KEY06: Esc cancels across preparing/listening/polishing, passes through when idle
    func testKEY06EscapeCancelsAllBusyPhases() {
        let det = GestureDetector(targetSide: .right)
        let esc = GestureDetector.keyCodeEscape

        XCTAssertEqual(det.process(.init(kind: .keyDown, keyCode: esc, timestamp: 1.0), phase: .idle), .passThrough)
        XCTAssertEqual(det.process(.init(kind: .keyDown, keyCode: esc, timestamp: 2.0), phase: .preparing), .suppress(.cancel))
        XCTAssertEqual(det.process(.init(kind: .keyUp, keyCode: esc, timestamp: 2.05), phase: .idle), .suppress())
        XCTAssertEqual(det.process(.init(kind: .keyDown, keyCode: esc, timestamp: 3.0), phase: .listening), .suppress(.cancel))
        XCTAssertEqual(det.process(.init(kind: .keyDown, keyCode: esc, timestamp: 4.0), phase: .polishing), .suppress(.cancel))
        XCTAssertEqual(det.process(.init(kind: .keyDown, keyCode: GestureDetector.keyCodeReturn, timestamp: 5.0), phase: .preparing), .suppress(.cancel))
    }
}
