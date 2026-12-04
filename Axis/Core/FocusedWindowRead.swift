//
//  FocusedWindowRead.swift
//  Axis
//
//  The Accessibility calls that find the focused window and read single windows, callable from
//  any thread. An app that is busy answers each call late or not at all, and the caller waits
//  meanwhile; the features that can go on later ask through `AccessibilityManager` (`readFocusedWindow`
//  and the reads next to it), which makes these calls off the main thread. The reads that stay on
//  the main thread make the same calls, so both find the same thing.
//

import AppKit
import ApplicationServices

/// The facts of a window as its app reports them, with the element they were read from.
nonisolated struct WindowAXFacts: @unchecked Sendable {
	let element: AXUIElement
	let id: CGWindowID
	let title: String
	let frame: CGRect
	let subrole: String?
	/// Whether it has a close button (tells real windows with a non-standard subrole from panels)
	let hasCloseButton: Bool

	/// Reads the facts of a window element; nil when it has no window ID.
	/// - Parameter knownID: the window ID when it was read from the element already
	static func read(_ element: AXUIElement, knownID: CGWindowID? = nil) -> WindowAXFacts? {
		// Window elements don't inherit the application element's timeout, so one is set here: a
		// call on an app that does not answer would wait the system default (seconds) otherwise.
		// Too short and it cuts off slow-responding apps (measured: Arc at 100-135ms), and
		// because that window would be treated as if it didn't exist, breaking the layout,
		// it is set with margin above the worst measured value
		AXUIElementSetMessagingTimeout(element, 0.3)

		let id: CGWindowID
		if let knownID {
			id = knownID
		} else {
			let (number, idResult) = ElementCache.windowNumber(of: element)
			guard idResult == .success, number != 0 else { return nil }
			id = number
		}

		let title = string(of: element, kAXTitleAttribute) ?? ""
		let frame = self.frame(of: element) ?? .zero
		let subrole = string(of: element, kAXSubroleAttribute)

		var closeButtonRef: CFTypeRef?
		let closeResult = AXUIElementCopyAttributeValue(element, kAXCloseButtonAttribute as CFString, &closeButtonRef)
		let hasCloseButton = closeResult == .success && closeButtonRef != nil

		return WindowAXFacts(element: element, id: id, title: title, frame: frame, subrole: subrole,
			hasCloseButton: hasCloseButton)
	}

	/// Reads the facts of the window `id` of an app, found in the list of windows the app hands
	/// out; nil when the app does not list the window or can't be read.
	static func read(window id: CGWindowID, ofPID pid: pid_t) -> WindowAXFacts? {
		let axApp = AXUIElementCreateApplication(pid)
		// A timeout, so the caller doesn't wait long for a slow-responding app
		AXUIElementSetMessagingTimeout(axApp, 0.3)

		var windowsRef: CFTypeRef?
		guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
		      let axWindows = windowsRef as? [AXUIElement] else {
			return nil
		}
		for element in axWindows {
			AXUIElementSetMessagingTimeout(element, 0.3)
			let (number, result) = ElementCache.windowNumber(of: element)
			if result == .success, number == id {
				return read(element, knownID: id)
			}
		}
		return nil
	}

	static func string(of element: AXUIElement, _ attribute: String) -> String? {
		var value: CFTypeRef?
		let result = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
		guard result == .success else { return nil }
		return value as? String
	}

	static func bool(of element: AXUIElement, _ attribute: String) -> Bool? {
		var value: CFTypeRef?
		let result = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
		guard result == .success else { return nil }
		return (value as? NSNumber)?.boolValue
	}

	static func frame(of element: AXUIElement) -> CGRect? {
		guard let position = position(of: element), let size = size(of: element) else { return nil }
		return CGRect(origin: position, size: size)
	}

	private static func position(of element: AXUIElement) -> CGPoint? {
		var positionRef: CFTypeRef?
		let result = AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionRef)
		guard result == .success, let positionValue = positionRef,
		      CFGetTypeID(positionValue) == AXValueGetTypeID() else { return nil }

		var position = CGPoint.zero
		AXValueGetValue(unsafeDowncast(positionValue, to: AXValue.self), .cgPoint, &position)
		return position
	}

	private static func size(of element: AXUIElement) -> CGSize? {
		var sizeRef: CFTypeRef?
		let result = AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef)
		guard result == .success, let sizeValue = sizeRef,
		      CFGetTypeID(sizeValue) == AXValueGetTypeID() else { return nil }

		var size = CGSize.zero
		AXValueGetValue(unsafeDowncast(sizeValue, to: AXValue.self), .cgSize, &size)
		return size
	}
}

/// What a read of the focused window's ID found
nonisolated enum FocusedWindowIDRead: Equatable, Sendable {
	case window(CGWindowID)
	/// The app answered, but no window of it is focused (or the focused one has no window ID)
	case noWindow
	/// The app ran into the timeout. Asking again only makes the caller wait for it again
	case timedOut
}

/// One read of an app's focused window.
nonisolated struct FocusedWindowAXRead: @unchecked Sendable {
	enum Outcome {
		/// The focused window's element and its ID.
		case window(AXUIElement, CGWindowID)
		/// The app did not hand out a focused window: the error of the call (`.cannotComplete`
		/// when the app did not answer in time).
		case callFailed(AXError)
		/// The app answered with something that is not an element.
		case notAnElement
		/// The focused element has no window ID.
		case noWindowID
	}

	let outcome: Outcome
	/// The window's other facts as its app reports them, when they were asked for.
	var facts: WindowAXFacts?
	/// How long the focused-window call took (around the timeout means the app did not answer).
	let callElapsed: TimeInterval

	/// Asks the app for its focused window and that window's ID.
	/// - Parameter withFacts: also ask for the window's title, frame, subrole and close button
	static func read(pid: pid_t, withFacts: Bool) -> FocusedWindowAXRead {
		let axApp = AXUIElementCreateApplication(pid)
		// A timeout, so the caller doesn't wait long for a slow-responding app
		// (too short and it misses slow apps' windows, breaking the layout)
		AXUIElementSetMessagingTimeout(axApp, 0.3)
		var focusedWindowRef: CFTypeRef?
		let start = CFAbsoluteTimeGetCurrent()
		let result = AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &focusedWindowRef)
		let callElapsed = CFAbsoluteTimeGetCurrent() - start

		guard result == .success, let axWindow = focusedWindowRef else {
			return FocusedWindowAXRead(outcome: .callFailed(result), callElapsed: callElapsed)
		}
		// Only an AXUIElement can be a window; a value of any other type from a misbehaving app
		// counts as no focused window
		guard CFGetTypeID(axWindow) == AXUIElementGetTypeID() else {
			return FocusedWindowAXRead(outcome: .notAnElement, callElapsed: callElapsed)
		}
		let element = unsafeDowncast(axWindow, to: AXUIElement.self)
		// Before any call on it: see `WindowAXFacts.read`
		AXUIElementSetMessagingTimeout(element, 0.3)
		let (id, idResult) = ElementCache.windowNumber(of: element)
		guard idResult == .success, id != 0 else {
			return FocusedWindowAXRead(outcome: .noWindowID, callElapsed: callElapsed)
		}
		var read = FocusedWindowAXRead(outcome: .window(element, id), callElapsed: callElapsed)
		if withFacts {
			read.facts = WindowAXFacts.read(element, knownID: id)
		}
		return read
	}

	/// Reads just the ID of the app's focused window, saying whether the app answered.
	/// - Parameter timeout: the longest a call may block (in seconds)
	static func readID(pid: pid_t, timeout: TimeInterval) -> FocusedWindowIDRead {
		let axApp = AXUIElementCreateApplication(pid)
		AXUIElementSetMessagingTimeout(axApp, Float(timeout))

		var focusedWindowRef: CFTypeRef?
		let start = CFAbsoluteTimeGetCurrent()
		let result = AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &focusedWindowRef)
		guard result == .success, let axWindow = focusedWindowRef else {
			// The same error that comes back at once is the app refusing to answer; one that comes
			// back after the whole timeout is an app that hangs
			let ranIntoTimeout = result == .cannotComplete && CFAbsoluteTimeGetCurrent() - start >= timeout * 0.8
			return ranIntoTimeout ? .timedOut : .noWindow
		}

		guard CFGetTypeID(axWindow) == AXUIElementGetTypeID() else { return .noWindow }
		let element = unsafeDowncast(axWindow, to: AXUIElement.self)
		AXUIElementSetMessagingTimeout(element, Float(timeout))

		let (windowID, idResult) = ElementCache.windowNumber(of: element)
		if idResult == .success, windowID != 0 {
			return .window(windowID)
		}
		let ranIntoTimeout = idResult == .cannotComplete && CFAbsoluteTimeGetCurrent() - start >= timeout * 0.8
		return ranIntoTimeout ? .timedOut : .noWindow
	}

	/// The IDs of an app's windows in the order the app lists them (an app that can't be read is
	/// reported as having no windows).
	static func windowIDs(pid: pid_t) -> [CGWindowID] {
		let axApp = AXUIElementCreateApplication(pid)
		AXUIElementSetMessagingTimeout(axApp, 0.3)

		var windowsRef: CFTypeRef?
		guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
		      let axWindows = windowsRef as? [AXUIElement] else {
			return []
		}
		return axWindows.compactMap { element in
			AXUIElementSetMessagingTimeout(element, 0.3)
			let (id, result) = ElementCache.windowNumber(of: element)
			return result == .success && id != 0 ? id : nil
		}
	}
}

/// A window's frame as its app reports it now.
nonisolated enum WindowFrameAXRead: Equatable, Sendable {
	case frame(CGRect)
	/// The app did not answer in time: it is busy, not gone.
	case busy
	/// The frame can't be read: the window is gone.
	case unreadable

	static func read(_ element: AXUIElement) -> WindowFrameAXRead {
		var positionRef: CFTypeRef?
		var sizeRef: CFTypeRef?
		let positionResult = AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionRef)
		// An app that did not answer the first call will not answer the next one either
		if positionResult == .cannotComplete { return .busy }
		let sizeResult = AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef)
		if sizeResult == .cannotComplete { return .busy }

		// The values come as AXValue (they can't be cast directly; a value of another type counts
		// as unreadable)
		guard positionResult == .success, sizeResult == .success,
		      let positionValue = positionRef, let sizeValue = sizeRef,
		      CFGetTypeID(positionValue) == AXValueGetTypeID(), CFGetTypeID(sizeValue) == AXValueGetTypeID() else {
			return .unreadable
		}
		var position = CGPoint.zero
		var size = CGSize.zero
		AXValueGetValue(unsafeDowncast(positionValue, to: AXValue.self), .cgPoint, &position)
		AXValueGetValue(unsafeDowncast(sizeValue, to: AXValue.self), .cgSize, &size)
		return .frame(CGRect(origin: position, size: size))
	}
}

/// Carries a window element to the thread that asks its app. Elements are only ever handed to
/// Accessibility calls, which may come from any thread.
nonisolated struct WindowElementBox: @unchecked Sendable {
	let element: AXUIElement
}
