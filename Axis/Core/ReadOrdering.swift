//
//  ReadOrdering.swift
//  Axis
//
//  The rules for work that waits for an Accessibility read made off the main thread: in which
//  order requests are served, and whether an answer still counts when it comes back. The reads
//  take as long as the asked app takes to answer, and the main thread goes on meanwhile, so what
//  an answer was asked for can be over by the time it arrives.
//

import Foundation
import CoreGraphics

/// Requests served one at a time, in the order they came: the next one starts when the one
/// before is done, so their effects follow each other as the requests did.
nonisolated struct SerialRequests<Request: Equatable> {
	/// Stands for one request being served.
	struct Ticket: Equatable {
		fileprivate let epoch: Int
	}

	private(set) var waiting: [Request] = []
	private(set) var isServing = false
	/// Goes up with every cancellation: the request served then no longer counts.
	private var epoch = 0

	/// Adds a request. One equal to the request waiting last is left out: served right after it,
	/// it would find the same thing.
	mutating func add(_ request: Request) {
		guard waiting.last != request else { return }
		waiting.append(request)
	}

	/// The next request to serve and its ticket; nil while one is being served or none waits.
	mutating func next() -> (request: Request, ticket: Ticket)? {
		guard !isServing, !waiting.isEmpty else { return nil }
		isServing = true
		return (waiting.removeFirst(), Ticket(epoch: epoch))
	}

	/// The request of `ticket` is done. Returns whether its result counts: false when the
	/// requests were cancelled while it was served.
	mutating func finish(_ ticket: Ticket) -> Bool {
		isServing = false
		return ticket.epoch == epoch
	}

	/// Drops the waiting requests, and the result of the one being served.
	mutating func cancelAll() {
		waiting.removeAll()
		epoch += 1
	}
}

/// One read of the focused window at a time for hover focus. The pointer goes on moving while a
/// read is under way: an answer counts only for the place the pointer still rests at.
nonisolated struct HoverReadGate {
	enum Answer: Equatable {
		/// The pointer has not moved since the read started: focus the window under it.
		case proceed
		/// The pointer came to rest again during the read: read again for where it rests now.
		case startOver
		/// The pointer moved on and has not come to rest yet: its next rest brings the next read.
		case drop
	}

	private var moveCount = 0
	private(set) var isReading = false
	private var restedDuringRead = false

	mutating func pointerMoved() {
		moveCount += 1
		restedDuringRead = false
	}

	/// The pointer came to rest. Returns the ticket of the read to start now, or nil while a read
	/// is under way (its answer then says to start over).
	mutating func pointerRested() -> Int? {
		guard !isReading else {
			restedDuringRead = true
			return nil
		}
		isReading = true
		return moveCount
	}

	/// Whether the pointer still rests where the read started with `ticket` began.
	func isCurrent(_ ticket: Int) -> Bool {
		ticket == moveCount
	}

	/// The read started with `ticket` is back.
	mutating func readFinished(_ ticket: Int) -> Answer {
		isReading = false
		if restedDuringRead {
			restedDuringRead = false
			return .startOver
		}
		return ticket == moveCount ? .proceed : .drop
	}
}

/// Decisions of the focus border that depend only on what was read.
nonisolated enum BorderRules {
	/// How often the focused window is read again while focus has not reached the expected
	/// window (50 ms apart, so focus gets about 0.3 s to arrive).
	static let expectationRetries = 6

	/// Whether to go on waiting for focus to reach `expected`. An app that did not answer is not
	/// asked again: every read of it takes the whole timeout.
	static func waitsForFocus(focused: CGWindowID?, expected: CGWindowID, retryCount: Int, appAnswered: Bool) -> Bool {
		focused != expected && retryCount < expectationRetries && appAnswered
	}

	enum FrameCorrection: Equatable {
		/// The border is on its window.
		case none
		/// A small drift (up to 15 pt): the border is put right at once.
		case snap
		/// The window moved or changed size: the border follows with its slide.
		case follow
	}

	/// What the border at `borderFrame` needs when its window asks for `expected`.
	static func correction(borderFrame: CGRect, expected: CGRect) -> FrameCorrection {
		let dx = abs(borderFrame.origin.x - expected.origin.x)
		let dy = abs(borderFrame.origin.y - expected.origin.y)
		let dw = abs(borderFrame.width - expected.width)
		let dh = abs(borderFrame.height - expected.height)
		if dx > 15 || dy > 15 || dw > 15 || dh > 15 {
			return .follow
		}
		if dx > 1 || dy > 1 || dw > 1 || dh > 1 {
			return .snap
		}
		return .none
	}

	/// Whether the frame an app reports is where the window server shows the window. While they
	/// differ the app has not caught up, and its frame is read again.
	static func appAgrees(frame: CGRect, withServer bounds: CGRect) -> Bool {
		abs(frame.minX - bounds.minX) <= 1 && abs(frame.minY - bounds.minY) <= 1
			&& abs(frame.width - bounds.width) <= 1 && abs(frame.height - bounds.height) <= 1
	}
}
