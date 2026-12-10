//
//  ReadOrderingTests.swift
//  Axis core tests
//
//  The rules for work that waits for a read made off the main thread: the order border updates
//  are served in, when a hover's answer still counts, and what the border does with what was read.
//

import Foundation
import CoreGraphics

let readOrderingTests: [TestCase] = [
	// MARK: Requests served one at a time

	TestCase("requests are served one at a time, in the order they came") {
		var requests = SerialRequests<String>()
		requests.add("a")
		requests.add("b")
		requests.add("c")
		guard let first = requests.next() else { return fail("nothing to serve") }
		expectEqual(first.request, "a")
		expect(requests.next() == nil, "a second request started while the first was served")
		expect(requests.finish(first.ticket), "the first result does not count")
		guard let second = requests.next() else { return fail("nothing to serve after the first") }
		expectEqual(second.request, "b")
		expect(requests.finish(second.ticket), "the second result does not count")
		expectEqual(requests.next()?.request, "c")
	},
	TestCase("nothing is served when nothing waits") {
		var requests = SerialRequests<String>()
		expect(requests.next() == nil, "served a request that was never added")
		expect(!requests.isServing, "serving without a request")
	},
	TestCase("a request equal to the one waiting last is left out") {
		var requests = SerialRequests<String>()
		requests.add("update")
		requests.add("update")
		requests.add("update")
		expectEqual(requests.waiting, ["update"])
	},
	TestCase("a request equal to the one being served still waits: it was asked for after that read started") {
		var requests = SerialRequests<String>()
		requests.add("update")
		guard let served = requests.next() else { return fail("nothing to serve") }
		requests.add("update")
		expectEqual(requests.waiting, ["update"])
		expect(requests.finish(served.ticket), "the result does not count")
		expectEqual(requests.next()?.request, "update")
	},
	TestCase("equal requests with another between them all stay") {
		var requests = SerialRequests<String>()
		requests.add("update")
		requests.add("expecting 7")
		requests.add("update")
		expectEqual(requests.waiting, ["update", "expecting 7", "update"])
	},
	TestCase("cancelling drops the waiting requests and the result of the one being served") {
		var requests = SerialRequests<String>()
		requests.add("a")
		requests.add("b")
		guard let served = requests.next() else { return fail("nothing to serve") }
		requests.cancelAll()
		expectEqual(requests.waiting, [])
		expect(!requests.finish(served.ticket), "a result from before the cancellation counts")
		expect(requests.next() == nil, "a cancelled request was served")
	},
	TestCase("a request added after a cancellation is served and counts") {
		var requests = SerialRequests<String>()
		requests.add("a")
		guard let old = requests.next() else { return fail("nothing to serve") }
		requests.cancelAll()
		requests.add("b")
		expect(requests.next() == nil, "started while the cancelled request was still being served")
		expect(!requests.finish(old.ticket), "the cancelled result counts")
		guard let new = requests.next() else { return fail("the new request is not served") }
		expectEqual(new.request, "b")
		expect(requests.finish(new.ticket), "the new result does not count")
	},
	TestCase("cancelling with nothing under way leaves later requests alone") {
		var requests = SerialRequests<String>()
		requests.cancelAll()
		requests.add("a")
		guard let served = requests.next() else { return fail("nothing to serve") }
		expect(requests.finish(served.ticket), "the result does not count")
	},

	// MARK: Hover focus

	TestCase("a hover whose pointer stayed where it rested goes ahead") {
		var gate = HoverReadGate()
		gate.pointerMoved()
		guard let ticket = gate.pointerRested(focusMoves: 3) else { return fail("no read started") }
		expect(gate.isReading, "not reading")
		expectEqual(gate.readFinished(ticket, focusMoves: 3), .proceed)
		expect(!gate.isReading, "still reading")
	},
	TestCase("a hover is dropped when the pointer moved on during its read") {
		var gate = HoverReadGate()
		gate.pointerMoved()
		guard let ticket = gate.pointerRested(focusMoves: 0) else { return fail("no read started") }
		gate.pointerMoved()
		expectEqual(gate.readFinished(ticket, focusMoves: 0), .drop)
	},
	TestCase("a hover is dropped when a key moved focus during its read, the pointer still resting") {
		// The pointer rests on A; focus-right focuses B and the cursor is put on B without a
		// mouse-moved event; the hover's answer must not take focus back to A.
		var gate = HoverReadGate()
		gate.pointerMoved()
		guard let ticket = gate.pointerRested(focusMoves: 4) else { return fail("no read started") }
		expect(!gate.isCurrent(ticket, focusMoves: 5), "current after focus was moved")
		expectEqual(gate.readFinished(ticket, focusMoves: 5), .drop)
		expect(!gate.isReading, "still reading after the drop")
	},
	TestCase("after a hover dropped for a focus move, the next rest reads again and goes ahead") {
		var gate = HoverReadGate()
		gate.pointerMoved()
		guard let first = gate.pointerRested(focusMoves: 4) else { return fail("no read started") }
		expectEqual(gate.readFinished(first, focusMoves: 5), .drop)
		gate.pointerMoved()
		guard let second = gate.pointerRested(focusMoves: 5) else { return fail("no read after the drop") }
		expectEqual(gate.readFinished(second, focusMoves: 5), .proceed)
	},
	TestCase("a read belongs to where the pointer rests until the pointer moves") {
		var gate = HoverReadGate()
		gate.pointerMoved()
		guard let ticket = gate.pointerRested(focusMoves: 0) else { return fail("no read started") }
		expect(gate.isCurrent(ticket, focusMoves: 0), "not current right after it started")
		gate.pointerMoved()
		expect(!gate.isCurrent(ticket, focusMoves: 0), "current after the pointer moved")
		expect(gate.pointerRested(focusMoves: 0) == nil, "a second read started")
		expect(!gate.isCurrent(ticket, focusMoves: 0), "current after the pointer rested elsewhere")
		expectEqual(gate.readFinished(ticket, focusMoves: 0), .startOver)
	},
	TestCase("only one read is under way at a time") {
		var gate = HoverReadGate()
		gate.pointerMoved()
		guard let ticket = gate.pointerRested(focusMoves: 0) else { return fail("no read started") }
		gate.pointerMoved()
		expect(gate.pointerRested(focusMoves: 0) == nil, "a second read started")
		expectEqual(gate.readFinished(ticket, focusMoves: 0), .startOver)
	},
	TestCase("a rest during the read starts over once, for where the pointer rests now") {
		var gate = HoverReadGate()
		gate.pointerMoved()
		guard let first = gate.pointerRested(focusMoves: 0) else { return fail("no read started") }
		gate.pointerMoved()
		expect(gate.pointerRested(focusMoves: 0) == nil, "a second read started")
		expectEqual(gate.readFinished(first, focusMoves: 0), .startOver)
		guard let second = gate.pointerRested(focusMoves: 0) else { return fail("the hover did not start over") }
		expectEqual(gate.readFinished(second, focusMoves: 0), .proceed)
	},
	TestCase("a rest during the read starts over when focus was moved before that rest") {
		// The key came first, then the pointer moved and rested: the rest is the later wish.
		var gate = HoverReadGate()
		gate.pointerMoved()
		guard let first = gate.pointerRested(focusMoves: 1) else { return fail("no read started") }
		gate.pointerMoved()
		expect(gate.pointerRested(focusMoves: 2) == nil, "a second read started")
		expectEqual(gate.readFinished(first, focusMoves: 2), .startOver)
	},
	TestCase("a rest during the read is dropped when focus was moved after that rest") {
		// The pointer rested again, then a key moved focus: the key is the later wish.
		var gate = HoverReadGate()
		gate.pointerMoved()
		guard let first = gate.pointerRested(focusMoves: 1) else { return fail("no read started") }
		gate.pointerMoved()
		expect(gate.pointerRested(focusMoves: 1) == nil, "a second read started")
		expectEqual(gate.readFinished(first, focusMoves: 2), .drop)
		guard let next = gate.pointerRested(focusMoves: 2) else { return fail("no read after the drop") }
		expectEqual(gate.readFinished(next, focusMoves: 2), .proceed)
	},
	TestCase("a rest during the read is forgotten when the pointer moves again") {
		var gate = HoverReadGate()
		gate.pointerMoved()
		guard let ticket = gate.pointerRested(focusMoves: 0) else { return fail("no read started") }
		gate.pointerMoved()
		expect(gate.pointerRested(focusMoves: 0) == nil, "a second read started")
		gate.pointerMoved()
		expectEqual(gate.readFinished(ticket, focusMoves: 0), .drop)
	},
	TestCase("after a dropped hover the next rest reads again") {
		var gate = HoverReadGate()
		gate.pointerMoved()
		guard let first = gate.pointerRested(focusMoves: 0) else { return fail("no read started") }
		gate.pointerMoved()
		expectEqual(gate.readFinished(first, focusMoves: 0), .drop)
		guard let second = gate.pointerRested(focusMoves: 0) else { return fail("no read after the drop") }
		expectEqual(gate.readFinished(second, focusMoves: 0), .proceed)
	},

	// MARK: Border

	TestCase("a focus border waits for a window to be on screen and nontransparent") {
		expect(!BorderRules.isVisible(alpha: 0, isOnScreen: true), "a transparent window")
		expect(!BorderRules.isVisible(alpha: 1, isOnScreen: false), "a window absent from the on-screen list")
		expect(BorderRules.isVisible(alpha: 0.01, isOnScreen: true), "a visible window")
	},
	TestCase("the border waits while focus has not reached the expected window") {
		expect(BorderRules.waitsForFocus(focused: 5, expected: 7, retryCount: 0, appAnswered: true), "another window")
		expect(BorderRules.waitsForFocus(focused: nil, expected: 7, retryCount: 5, appAnswered: true), "no focused window")
	},
	TestCase("the border stops waiting once focus is on the expected window") {
		expect(!BorderRules.waitsForFocus(focused: 7, expected: 7, retryCount: 0, appAnswered: true), "arrived")
	},
	TestCase("the border stops waiting after the last retry") {
		expect(BorderRules.waitsForFocus(focused: 5, expected: 7, retryCount: BorderRules.expectationRetries - 1,
			appAnswered: true), "one retry left")
		expect(!BorderRules.waitsForFocus(focused: 5, expected: 7, retryCount: BorderRules.expectationRetries,
			appAnswered: true), "no retry left")
	},
	TestCase("the border does not ask an app again that did not answer") {
		expect(!BorderRules.waitsForFocus(focused: nil, expected: 7, retryCount: 0, appAnswered: false), "asked again")
	},
	TestCase("a requested frame is used for the window it was worked out for") {
		let own = CGRect(x: 0, y: 0, width: 800, height: 600)
		let slot = CGRect(x: 400, y: 0, width: 400, height: 600)
		let requested = BorderRules.RequestedFrame(window: 7, frame: slot)
		expectEqual(BorderRules.frame(forFocused: 7, ownFrame: own, requested: requested), slot)
	},
	TestCase("a requested frame is ignored when another window has focus by the time it is read") {
		let own = CGRect(x: 900, y: 0, width: 800, height: 600)
		let slot = CGRect(x: 400, y: 0, width: 400, height: 600)
		let requested = BorderRules.RequestedFrame(window: 7, frame: slot)
		expectEqual(BorderRules.frame(forFocused: 9, ownFrame: own, requested: requested), own)
	},
	TestCase("without a requested frame the border goes to the window's own frame") {
		let own = CGRect(x: 900, y: 0, width: 800, height: 600)
		expectEqual(BorderRules.frame(forFocused: 9, ownFrame: own, requested: nil), own)
	},
	TestCase("requested frames for different windows are different border requests") {
		let slot = CGRect(x: 400, y: 0, width: 400, height: 600)
		var requests = SerialRequests<BorderRules.RequestedFrame?>()
		requests.add(BorderRules.RequestedFrame(window: 7, frame: slot))
		requests.add(BorderRules.RequestedFrame(window: 9, frame: slot))
		requests.add(BorderRules.RequestedFrame(window: 9, frame: slot))
		expectEqual(requests.waiting.count, 2)
	},
	TestCase("a border within a point of its window is left alone") {
		let border = CGRect(x: 100, y: 100, width: 800, height: 600)
		expectEqual(BorderRules.correction(borderFrame: border, expected: border), .none)
		expectEqual(BorderRules.correction(borderFrame: border, expected: border.offsetBy(dx: 1, dy: -1)), .none)
		expectEqual(BorderRules.correction(borderFrame: border,
			expected: CGRect(x: 100, y: 100, width: 801, height: 599)), .none)
	},
	TestCase("a small drift of the border is put right at once") {
		let border = CGRect(x: 100, y: 100, width: 800, height: 600)
		expectEqual(BorderRules.correction(borderFrame: border, expected: border.offsetBy(dx: 2, dy: 0)), .snap)
		expectEqual(BorderRules.correction(borderFrame: border, expected: border.offsetBy(dx: 0, dy: -15)), .snap)
		expectEqual(BorderRules.correction(borderFrame: border,
			expected: CGRect(x: 100, y: 100, width: 800, height: 610)), .snap)
	},
	TestCase("a window that moved or changed size is followed with the slide") {
		let border = CGRect(x: 100, y: 100, width: 800, height: 600)
		expectEqual(BorderRules.correction(borderFrame: border, expected: border.offsetBy(dx: 16, dy: 0)), .follow)
		expectEqual(BorderRules.correction(borderFrame: border, expected: border.offsetBy(dx: 0, dy: -400)), .follow)
		expectEqual(BorderRules.correction(borderFrame: border,
			expected: CGRect(x: 100, y: 100, width: 400, height: 600)), .follow)
		expectEqual(BorderRules.correction(borderFrame: border,
			expected: CGRect(x: 100, y: 100, width: 800, height: 616)), .follow)
	},
	TestCase("an app's frame agrees with the window server within a point") {
		let server = CGRect(x: 12, y: 50, width: 1686, height: 1050)
		expect(BorderRules.appAgrees(frame: server, withServer: server), "equal frames")
		expect(BorderRules.appAgrees(frame: CGRect(x: 13, y: 49, width: 1685, height: 1051), withServer: server), "a point off")
	},
	TestCase("an app that has not caught up with the window server does not agree") {
		let server = CGRect(x: 12, y: 50, width: 1686, height: 1050)
		expect(!BorderRules.appAgrees(frame: server.offsetBy(dx: 2, dy: 0), withServer: server), "moved")
		expect(!BorderRules.appAgrees(frame: CGRect(x: 12, y: 50, width: 843, height: 1050), withServer: server), "resized")
		expect(!BorderRules.appAgrees(frame: .zero, withServer: server), "no frame")
	},
]
