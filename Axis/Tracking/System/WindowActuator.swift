//
//	WindowActuator.swift
//	Axis
//
//	Applies planned window operations to the system via the Accessibility API.
//	Executes operations in two phases: showing windows first, then hiding windows.
//	Suppresses window animations per application, handles retry logic with read-backs,
//	and guards against unresponsive applications.
//

import Foundation
import AppKit
import ApplicationServices
import CoreGraphics

enum WindowActuator {
	private static let frameTolerance: CGFloat = 2.0
	private static let frameMaxAttempts = 3
	private static let relayoutWaitMicroseconds: useconds_t = 15_000
	private static let messagingTimeout: Float = 0.3
	private static var cachedMinSizes: [WindowID: CGSize] = [:]

	/// Drops what is cached for a window that is gone, so the cache does not grow with every
	/// window ever seen and a reused id does not inherit another window's minimum size.
	static func forget(window id: WindowID) {
		cachedMinSizes[id] = nil
	}

	// MARK: - Plan Execution

	/// Executes the actions of a plan on the main thread, running the show phase before the hide phase.
	/// - Parameter allowIgnoredDisplays: When false (the default), refuses to write frames to windows
	///   whose live bounds currently sit on an ignored display. Set true only when explicitly restoring
	///   parked windows on a display that is being added to `ignoredDisplays`.
	@discardableResult
	static func execute(_ plan: Plan, allowIgnoredDisplays: Bool = false) -> [WriteResult] {
		var unresponsivePIDs: Set<PID> = []
		var results: [WriteResult] = []

		for group in plan.show {
			if unresponsivePIDs.contains(group.pid) {
				continue
			}
			executeGroup(group, allowIgnoredDisplays: allowIgnoredDisplays, unresponsivePIDs: &unresponsivePIDs, results: &results)
		}

		for group in plan.hide {
			if unresponsivePIDs.contains(group.pid) {
				continue
			}
			executeGroup(group, allowIgnoredDisplays: allowIgnoredDisplays, unresponsivePIDs: &unresponsivePIDs, results: &results)
		}

		return results
	}

	// MARK: - Application Group Execution

	/// Apps whose enhanced user interface was turned off for a group and could not be turned back
	/// on because the app stopped answering. Their next group turns it back on, so the app does not
	/// keep it off until it relaunches; the restore waits for that group because a call to a hung
	/// app would wait out the timeout.
	private static var enhancedUIToRestore: Set<PID> = []

	/// Drops what is kept for a process that quit, so a later process reusing its pid does not get
	/// its enhanced user interface turned on.
	static func forget(pid: PID) {
		enhancedUIToRestore.remove(pid)
	}

	/// Executes all actions for a single application group while temporarily disabling animations.
	private static func executeGroup(
		_ group: PlanGroup,
		allowIgnoredDisplays: Bool,
		unresponsivePIDs: inout Set<PID>,
		results: inout [WriteResult]
	) {
		let pid = group.pid
		let appElement = ElementCache.shared.appElement(pid)
		let timeoutErr = AXUIElementSetMessagingTimeout(appElement, messagingTimeout)
		if timeoutErr == .cannotComplete {
			markUnresponsive(pid: pid, group: group, unresponsivePIDs: &unresponsivePIDs, results: &results)
			return
		}

		var wasEnabled: CFTypeRef?
		let copyErr = AXUIElementCopyAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, &wasEnabled)
		if copyErr == .cannotComplete {
			markUnresponsive(pid: pid, group: group, unresponsivePIDs: &unresponsivePIDs, results: &results)
			return
		}

		let wasEnabledBool = ((wasEnabled as? Bool) ?? false) || enhancedUIToRestore.contains(pid)
		if wasEnabledBool {
			let setErr = AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
			if setErr == .cannotComplete {
				markUnresponsive(pid: pid, group: group, unresponsivePIDs: &unresponsivePIDs, results: &results)
				return
			}
		}

		defer {
			if wasEnabledBool {
				if unresponsivePIDs.contains(pid) {
					enhancedUIToRestore.insert(pid)
				} else if AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) == .cannotComplete {
					enhancedUIToRestore.insert(pid)
				} else {
					enhancedUIToRestore.remove(pid)
				}
			}
		}

		for action in group.actions {
			if unresponsivePIDs.contains(pid) {
				break
			}
			let result = executeAction(action, allowIgnoredDisplays: allowIgnoredDisplays)
			results.append(result)
			if result.error == AXErrorCode.cannotComplete {
				unresponsivePIDs.insert(pid)
				break
			}
		}
	}

	/// Marks an application unresponsive and records a failed result for its first action.
	private static func markUnresponsive(
		pid: PID,
		group: PlanGroup,
		unresponsivePIDs: inout Set<PID>,
		results: inout [WriteResult]
	) {
		unresponsivePIDs.insert(pid)
		if let first = group.actions.first {
			let target = targetRect(for: first.kind, observed: first.observed)
			results.append(WriteResult(
				window: first.window,
				pid: pid,
				kind: writeKind(for: first.kind),
				target: target,
				result: nil,
				error: AXErrorCode.cannotComplete
			))
		}
	}

	// MARK: - Action Execution

	/// Executes a single plan action.
	private static func executeAction(_ action: PlanAction, allowIgnoredDisplays: Bool) -> WriteResult {
		guard let element = ElementCache.shared.windowElement(action.window) else {
			let target = targetRect(for: action.kind, observed: action.observed)
			return WriteResult(
				window: action.window,
				pid: action.pid,
				kind: writeKind(for: action.kind),
				target: target,
				result: nil,
				error: AXErrorCode.invalidUIElement
			)
		}

		let timeoutErr = AXUIElementSetMessagingTimeout(element, messagingTimeout)
		if timeoutErr == .cannotComplete {
			let target = targetRect(for: action.kind, observed: action.observed)
			return WriteResult(
				window: action.window,
				pid: action.pid,
				kind: writeKind(for: action.kind),
				target: target,
				result: nil,
				error: AXErrorCode.cannotComplete
			)
		}

		// Last-line guard against races where a window moved onto an ignored display right before
		// execution (or before screen-change notifications settled).
		if !allowIgnoredDisplays, !IgnoredDisplaysStore.shared.names.isEmpty {
			let (liveFrame, readErr) = getFrame(from: element)
			if readErr == .cannotComplete {
				let target = targetRect(for: action.kind, observed: action.observed)
				return WriteResult(
					window: action.window,
					pid: action.pid,
					kind: writeKind(for: action.kind),
					target: target,
					result: nil,
					error: AXErrorCode.cannotComplete
				)
			}
			if let checkFrame = liveFrame ?? action.observed,
			   IgnoredDisplaysStore.shared.isAXRectOnIgnoredScreen(checkFrame) {
				let skip: Bool
				switch action.kind {
				case .setFrame:
					skip = true
				case .park:
					// Allow relocating a parked window that was already sitting at `action.observed`
					// overlapping the ignored display; skip if it moved there after planning.
					skip = action.observed.map { !isCloseEnough(checkFrame, $0) } ?? true
				case .minimize, .unminimize:
					skip = true
				}
				if skip {
					let target = targetRect(for: action.kind, observed: action.observed)
					return WriteResult(
						window: action.window,
						pid: action.pid,
						kind: writeKind(for: action.kind),
						target: target,
						result: checkFrame,
						error: nil
					)
				}
			}
		}

		switch action.kind {
		case .setFrame(let newFrame):
			return setFrame(newFrame, on: element, action: action)
		case .park(let origin):
			return park(origin, on: element, action: action)
		case .minimize:
			return minimize(on: element, action: action)
		case .unminimize:
			return unminimize(on: element, action: action)
		}
	}

	// MARK: - Window Operations

	/// Sets a window's position and size with read-back verification and retries.
	static func setFrame(_ newFrame: CGRect, on element: AXUIElement, action: PlanAction) -> WriteResult {
		logAction(action, target: newFrame, currentFrame: action.observed)

		let currentFrame = action.observed ?? .zero
		let isGrowing = newFrame.width > currentFrame.width + frameTolerance
			|| newFrame.height > currentFrame.height + frameTolerance

		var previousFrame: CGRect?
		var lastReadBack: CGRect?

		for attempt in 0..<frameMaxAttempts {
			var writeErr: AXError = .success
			let writes: [() -> AXError] = isGrowing ? [
				{ applyPosition(newFrame.origin, to: element) },
				{ setSize(newFrame.size, to: element) },
				{ applyPosition(newFrame.origin, to: element) }
			] : [
				{ setSize(newFrame.size, to: element) },
				{ applyPosition(newFrame.origin, to: element) },
				{ setSize(newFrame.size, to: element) }
			]

			for write in writes {
				let err = write()
				if err == .cannotComplete {
					return WriteResult(window: action.window, pid: action.pid, kind: .frame, target: newFrame, result: lastReadBack, error: AXErrorCode.cannotComplete)
				}
				if err == .invalidUIElement {
					return WriteResult(window: action.window, pid: action.pid, kind: .frame, target: newFrame, result: lastReadBack, error: AXErrorCode.invalidUIElement)
				}
				if err != .success && writeErr == .success {
					writeErr = err
				}
			}

			let (actual, readErr) = getFrame(from: element)
			if readErr == .cannotComplete {
				return WriteResult(window: action.window, pid: action.pid, kind: .frame, target: newFrame, result: lastReadBack, error: AXErrorCode.cannotComplete)
			}
			guard let actual else {
				let errCode = readErr != .success ? readErr.rawValue : (writeErr != .success ? writeErr.rawValue : nil)
				return WriteResult(window: action.window, pid: action.pid, kind: .frame, target: newFrame, result: lastReadBack, error: errCode)
			}
			lastReadBack = actual

			if isCloseEnough(actual, newFrame) {
				return WriteResult(window: action.window, pid: action.pid, kind: .frame, target: newFrame, result: actual, error: nil)
			}

			let minSize: CGSize = cachedMinSizes[action.window] ?? {
				let queried = getMinSize(from: element)
				if let queried { cachedMinSizes[action.window] = queried }
				return queried ?? CGSize(width: 200, height: 200)
			}()

			if newFrame.width < minSize.width - frameTolerance || newFrame.height < minSize.height - frameTolerance {
				return WriteResult(window: action.window, pid: action.pid, kind: .frame, target: newFrame, result: actual, error: nil)
			}

			if let previous = previousFrame, isCloseEnough(actual, previous) {
				return WriteResult(window: action.window, pid: action.pid, kind: .frame, target: newFrame, result: actual, error: nil)
			}
			previousFrame = actual

			if attempt < frameMaxAttempts - 1 {
				usleep(relayoutWaitMicroseconds)
			}
		}

		return WriteResult(window: action.window, pid: action.pid, kind: .frame, target: newFrame, result: lastReadBack, error: nil)
	}

	/// Parks a window at a given screen coordinate by updating its position.
	static func park(_ origin: CGPoint, on element: AXUIElement, action: PlanAction) -> WriteResult {
		let size = action.observed?.size ?? .zero
		let target = CGRect(origin: origin, size: size)

		logAction(action, target: target, currentFrame: action.observed)

		let err = applyPosition(origin, to: element)
		if err == .cannotComplete {
			return WriteResult(window: action.window, pid: action.pid, kind: .park, target: target, result: nil, error: AXErrorCode.cannotComplete)
		}

		let (actualFrame, readErr) = getFrame(from: element)
		if readErr == .cannotComplete {
			return WriteResult(window: action.window, pid: action.pid, kind: .park, target: target, result: nil, error: AXErrorCode.cannotComplete)
		}

		let finalError: Int32? = (err != .success) ? err.rawValue : (readErr != .success ? readErr.rawValue : nil)
		return WriteResult(window: action.window, pid: action.pid, kind: .park, target: target, result: actualFrame, error: finalError)
	}

	/// Minimizes a window.
	static func minimize(on element: AXUIElement, action: PlanAction) -> WriteResult {
		let target = action.observed ?? .zero

		let err = AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
		if err == .cannotComplete {
			return WriteResult(window: action.window, pid: action.pid, kind: .minimize, target: target, result: nil, error: AXErrorCode.cannotComplete)
		}

		let (actualFrame, readErr) = getFrame(from: element)
		if readErr == .cannotComplete {
			return WriteResult(window: action.window, pid: action.pid, kind: .minimize, target: target, result: nil, error: AXErrorCode.cannotComplete)
		}

		let finalError: Int32? = (err != .success) ? err.rawValue : (readErr != .success ? readErr.rawValue : nil)
		return WriteResult(window: action.window, pid: action.pid, kind: .minimize, target: target, result: actualFrame, error: finalError)
	}

	/// Unminimizes a window.
	static func unminimize(on element: AXUIElement, action: PlanAction) -> WriteResult {
		let target = action.observed ?? .zero

		let err = AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
		if err == .cannotComplete {
			return WriteResult(window: action.window, pid: action.pid, kind: .unminimize, target: target, result: nil, error: AXErrorCode.cannotComplete)
		}

		let (actualFrame, readErr) = getFrame(from: element)
		if readErr == .cannotComplete {
			return WriteResult(window: action.window, pid: action.pid, kind: .unminimize, target: target, result: nil, error: AXErrorCode.cannotComplete)
		}

		let finalError: Int32? = (err != .success) ? err.rawValue : (readErr != .success ? readErr.rawValue : nil)
		return WriteResult(window: action.window, pid: action.pid, kind: .unminimize, target: target, result: actualFrame, error: finalError)
	}

	// MARK: - Rescue

	/// Moves windows whose centre is off every screen back inside the nearest screen's visible area,
	/// with the same writes (animations off per app, read-back) and log lines as a plan. A minimized
	/// or fullscreen window has no frame to rescue, so the caller leaves those out.
	static func rescueOffScreenWindows(windows: [WindowInfo]) {
		guard let mainScreenHeight = ScreenFlip.primaryHeight else { return }

		var groups: [PlanGroup] = []
		for window in windows {
			guard window.frame.width > 0 && window.frame.height > 0 else { continue }

			let centerInNS = ScreenFlip.point(CGPoint(x: window.frame.midX, y: window.frame.midY), primaryHeight: mainScreenHeight)

			let isOnScreen = NSScreen.screens.contains { $0.frame.contains(centerInNS) }
			if !isOnScreen {
				guard let targetScreen = closestScreen(to: centerInNS) else { continue }
				let visibleFrame = targetScreen.visibleFrame

				let visibleInAX = ScreenFlip.rect(visibleFrame, primaryHeight: mainScreenHeight)
				let screenTopInAX = visibleInAX.minY
				let screenBottomInAX = visibleInAX.maxY

				// Clamped fully inside the visible area: a window left parked keeps a sliver on
				// screen, so it does not lie fully outside and still needs moving.
				let newX = max(visibleFrame.minX, min(window.frame.origin.x, visibleFrame.maxX - window.frame.width))
				let newY = max(screenTopInAX, min(window.frame.origin.y, screenBottomInAX - window.frame.height))

				let target = CGRect(origin: CGPoint(x: newX, y: newY), size: window.frame.size)
				let action = PlanAction(window: window.id, pid: window.app.processIdentifier, kind: .setFrame(target),
					reason: .rescue, observed: window.frame, label: PerfLog.describe(window))
				if let index = groups.firstIndex(where: { $0.pid == action.pid }) {
					groups[index].actions.append(action)
				} else {
					groups.append(PlanGroup(pid: action.pid, actions: [action]))
				}
			}
		}
		if !groups.isEmpty {
			execute(Plan(show: groups))
		}
	}

	/// Finds the managed screen whose center is closest to a given point in screen coordinates.
	private static func closestScreen(to point: CGPoint) -> NSScreen? {
		let managed = IgnoredDisplaysStore.shared.managedScreens()
		let candidates = managed.isEmpty ? NSScreen.screens : managed
		return candidates.min(by: { screen1, screen2 in
			let center1 = CGPoint(x: screen1.frame.midX, y: screen1.frame.midY)
			let center2 = CGPoint(x: screen2.frame.midX, y: screen2.frame.midY)
			let dist1 = hypot(point.x - center1.x, point.y - center1.y)
			let dist2 = hypot(point.x - center2.x, point.y - center2.y)
			return dist1 < dist2
		})
	}

	// MARK: - Logging

	/// Logs an action using PerfLog in the standard format.
	private static func logAction(_ action: PlanAction, target: CGRect, currentFrame: CGRect? = nil) {
		let label = action.label.isEmpty ? "#\(action.window)" : action.label
		let fromFrame = action.observed ?? currentFrame
		let fromStr = fromFrame.map { BorderManager.describe($0) } ?? "?"

		switch action.kind {
		case .setFrame:
			if case .unpark = action.reason {
				PerfLog.event("unpark: \(label) -> \(BorderManager.describe(target))")
			} else {
				PerfLog.event("frame: \(label) \(fromStr) -> \(BorderManager.describe(target))")
			}
		case .park(let origin):
			let originStr = String(format: "%.0f,%.0f", origin.x, origin.y)
			PerfLog.event("park: \(label) \(fromStr) -> \(originStr) (\(action.reason.logText))")
		case .minimize, .unminimize:
			break
		}
	}

	// MARK: - Low-level AX Helpers

	private static func applyPosition(_ position: CGPoint, to element: AXUIElement) -> AXError {
		guard position.x.isFinite && position.y.isFinite else { return .failure }
		var pos = position
		guard let value = AXValueCreate(.cgPoint, &pos) else { return .failure }
		return AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value)
	}

	private static func setSize(_ size: CGSize, to element: AXUIElement) -> AXError {
		guard size.width.isFinite && size.height.isFinite else { return .failure }
		var sz = size
		guard let value = AXValueCreate(.cgSize, &sz) else { return .failure }
		return AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value)
	}

	private static func getFrame(from element: AXUIElement) -> (frame: CGRect?, error: AXError) {
		let (pos, posErr) = getPosition(from: element)
		if posErr != .success {
			return (nil, posErr)
		}
		let (sz, sizeErr) = getSize(from: element)
		if sizeErr != .success {
			return (nil, sizeErr)
		}
		guard let pos, let sz else {
			return (nil, .noValue)
		}
		return (CGRect(origin: pos, size: sz), .success)
	}

	private static func getPosition(from element: AXUIElement) -> (point: CGPoint?, error: AXError) {
		var ref: CFTypeRef?
		let err = AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &ref)
		guard err == .success, let value = ref else {
			return (nil, err)
		}
		guard CFGetTypeID(value) == AXValueGetTypeID() else {
			return (nil, .failure)
		}
		let axValue = unsafeDowncast(value, to: AXValue.self)
		var pt = CGPoint.zero
		if AXValueGetType(axValue) == .cgPoint, AXValueGetValue(axValue, .cgPoint, &pt) {
			return (pt, .success)
		}
		return (nil, .failure)
	}

	private static func getSize(from element: AXUIElement) -> (size: CGSize?, error: AXError) {
		var ref: CFTypeRef?
		let err = AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &ref)
		guard err == .success, let value = ref else {
			return (nil, err)
		}
		guard CFGetTypeID(value) == AXValueGetTypeID() else {
			return (nil, .failure)
		}
		let axValue = unsafeDowncast(value, to: AXValue.self)
		var sz = CGSize.zero
		if AXValueGetType(axValue) == .cgSize, AXValueGetValue(axValue, .cgSize, &sz) {
			return (sz, .success)
		}
		return (nil, .failure)
	}

	private static func getMinSize(from element: AXUIElement) -> CGSize? {
		var ref: CFTypeRef?
		let err = AXUIElementCopyAttributeValue(element, "AXMinimumSize" as CFString, &ref)
		guard err == .success, let value = ref else {
			return nil
		}
		guard CFGetTypeID(value) == AXValueGetTypeID() else {
			return nil
		}
		let axValue = unsafeDowncast(value, to: AXValue.self)
		var sz = CGSize.zero
		if AXValueGetType(axValue) == .cgSize, AXValueGetValue(axValue, .cgSize, &sz) {
			return sz
		}
		return nil
	}

	private static func isCloseEnough(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
		abs(lhs.origin.x - rhs.origin.x) <= frameTolerance
			&& abs(lhs.origin.y - rhs.origin.y) <= frameTolerance
			&& abs(lhs.width - rhs.width) <= frameTolerance
			&& abs(lhs.height - rhs.height) <= frameTolerance
	}

	private static func writeKind(for kind: PlanAction.Kind) -> WriteKind {
		switch kind {
		case .setFrame: return .frame
		case .park: return .park
		case .minimize: return .minimize
		case .unminimize: return .unminimize
		}
	}

	private static func targetRect(for kind: PlanAction.Kind, observed: CGRect?) -> CGRect {
		switch kind {
		case .setFrame(let frame): return frame
		case .park(let origin): return CGRect(origin: origin, size: observed?.size ?? .zero)
		case .minimize, .unminimize: return observed ?? .zero
		}
	}
}
