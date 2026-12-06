//
//	FocusFollower.swift
//	Axis
//
//	What happens when focus changes on its own: a window focused in another workspace brings that
//	workspace on screen, the focused window closing hands focus to a window next to it, and a
//	window that just opened takes focus. Closing Axis's own last window hands focus back to the
//	windows it manages. Focus changes come from the tracking coordinator;
//	`FocusRules` decides whether to follow, wait or move focus, and this class carries it out.
//

import AppKit

/// Follows focus into other workspaces and hands it on when the focused window closes.
final class FocusFollower {
	private var coordinator: TrackingCoordinator { TrackingCoordinator.shared }

	/// The tracked window that has focus (nil while focus is on a window Axis does not track, or on
	/// none), and the monitor of the last tracked window that had it.
	private var focused: WindowID?
	private var focusedMonitor: MonitorKey?
	/// The last tracked window of another app that had focus, kept while focus is elsewhere: where
	/// focus goes back when Axis's own last window closes.
	private var lastFocused: WindowID?
	/// The focus change waiting to settle before it is acted on.
	private var pending: FollowContext?
	/// The pending change was seen while a workspace switch settled: it belongs to the switch, so
	/// it never takes the screen to another workspace.
	private var pendingDuringTransition = false
	private var decisionWork: DispatchWorkItem?
	/// Counts the times the focus situation changed under a follow (a later focus change, a switch
	/// by a command, an app followed to its workspace). A follow reads the focused window off the
	/// main thread first; when the count moved meanwhile, it was decided for a situation that is over
	private var followCount = 0
	/// The same for an app that came to the front: a later activation or a switch by a command
	/// ends what an earlier one started
	private var activationCount = 0
	/// Windows that just opened, focused a moment later unless they turn out to take the place of
	/// a closed one.
	private var openedWindows: Set<WindowID> = []
	private var activationObserver: (any NSObjectProtocol)?
	private var ownWindowCloseObserver: (any NSObjectProtocol)?

	/// Right after an app comes to the front its focused window can be undetermined.
	private static let activationDelay: TimeInterval = 0.05
	/// A window that just opened gets focus once it has appeared.
	private static let openedWindowFocusDelay: TimeInterval = 0.15

	func start() {
		coordinator.addEventHandler { [weak self] event in
			self?.handle(event)
		}
		let ownPID = ProcessInfo.processInfo.processIdentifier
		activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
			forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
		) { [weak self] notification in
			guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
			      app.processIdentifier != ownPID
			else { return }
			let pid = app.processIdentifier
			let name = app.localizedName ?? app.bundleIdentifier ?? "?"
			MainActor.assumeIsolated {
				self?.appActivated(pid: pid, name: name)
			}
		}
		ownWindowCloseObserver = NotificationCenter.default.addObserver(
			forName: NSWindow.willCloseNotification, object: nil, queue: .main
		) { [weak self] notification in
			guard let window = notification.object as? NSWindow, window.styleMask.contains(.titled) else { return }
			// The window is still on screen while it closes
			DispatchQueue.main.async {
				self?.ownWindowClosed()
			}
		}
	}

	// MARK: - Tracking events

	private func handle(_ event: TrackingEvent) {
		switch event {
		case .focusChanged(let from, let to):
			focusChanged(from: from, to: to)
		case .retired(let id, let reason):
			openedWindows.remove(id)
			if id == focused {
				focused = nil
				if reason == .ignoredDisplay {
					// The window moved onto an ignored display: leave focus with it and hide the border.
					cancelPending()
					BorderManager.shared.notifyFocusedWindowChanged()
				} else {
					// The focused window closed. macOS picks the next one, which can sit out of sight in
					// another workspace, or leaves nothing focused.
					expect(FollowContext(focused: coordinator.state.focus.current, previous: id, changedAt: Self.uptime(),
						previousMonitor: focusedMonitor), duringTransition: false)
				}
			}
		case .admitted(let id):
			noteOpened(id)
		case .rekeyed(let old, let new):
			// The window did not close; it only came back under a new id.
			openedWindows.remove(new)
			if focused == old {
				focused = new
			}
			if lastFocused == old {
				lastFocused = new
			}
			if pending?.previous == old {
				cancelPending()
			}
		case .activeChanged(_, _, _, let cause):
			// A switch by a command takes care of focus itself; a change waiting from before it is stale.
			if cause == .command {
				cancelPending()
				activationCount += 1
			}
		case .zenEnded, .returnFocus:
			break
		}
	}

	private func focusChanged(from: WindowID?, to: WindowID?) {
		let state = coordinator.state
		let previousMonitor = focusedMonitor
		focused = to
		if let to, let record = state.record(to) {
			if record.pid != OwnWindows.pid {
				lastFocused = to
			}
			focusedMonitor = state.location(to)?.monitor ?? record.observed.frame.flatMap { state.monitorKey(for: $0) }
			if record.workspace != nil {
				FocusHistoryManager.shared.focusChanged(to: to)
			}
			// Whenever a tiled window takes focus, macOS raises it over everything, which buries any
			// floating window overlapping it. The floats on its screen come back to the front
			// (raised only, focus untouched).
			if record.placement == .tiled, let screen = WorkspaceManager.shared.screenForWindow(to) {
				PerfLog.measure("focusChange.raiseFloatingWindows", threshold: 0.005) {
					TilingEngine.shared.raiseFloatingWindows(on: screen)
				}
			}
		}

		if var context = pending, let previous = context.previous, !state.isTracked(previous) {
			// A closed window is handing focus on: it now weighs the window macOS picked.
			context.focused = to
			pending = context
			decide()
			return
		}
		expect(FollowContext(focused: to, previous: from, changedAt: Self.uptime(),
			previousMonitor: from.flatMap { state.location($0)?.monitor } ?? previousMonitor),
			duringTransition: coordinator.isInTransition)
	}

	// MARK: - Decisions

	private func expect(_ context: FollowContext, duringTransition: Bool) {
		followCount += 1
		pending = context
		pendingDuringTransition = duringTransition
		decide()
	}

	private func decide() {
		decisionWork?.cancel()
		decisionWork = nil
		guard var context = pending else { return }
		let state = coordinator.state
		if let previous = context.previous, !state.isTracked(previous) {
			context.windowUnderMouse = windowUnderMouse()
		}
		let now = Self.uptime()
		switch FocusRules.followDecision(context, in: state, now: now) {
		case .wait(let until):
			let work = DispatchWorkItem { [weak self] in
				self?.decide()
			}
			decisionWork = work
			DispatchQueue.main.asyncAfter(deadline: .now() + max(0, until - now), execute: work)
		case .stay:
			pending = nil
			BorderManager.shared.notifyFocusedWindowChanged()
		case .follow(let window, let workspace):
			let duringTransition = pendingDuringTransition
			pending = nil
			if duringTransition {
				BorderManager.shared.notifyFocusedWindowChanged()
			} else {
				follow(window, into: workspace)
			}
		case .focus(let window):
			pending = nil
			coordinator.windowInfo(window)?.focus()
		}
	}

	private func cancelPending() {
		followCount += 1
		pending = nil
		decisionWork?.cancel()
		decisionWork = nil
	}

	/// The decision was made on the focus the coordinator last read; it is followed only while the
	/// window still has focus. That is read from the frontmost app off the main thread, and followed
	/// when nothing else happened to focus meanwhile: no later focus change was reported, and Axis
	/// did not move focus itself (a key that focused another window is seen here before the
	/// tracking reports it).
	private func follow(_ windowID: WindowID, into workspace: WorkspaceID) {
		let count = followCount
		let focusMoves = FocusMoves.count
		AccessibilityManager.shared.readFocusedWindowID("follow") { [weak self] read in
			guard let self, count == self.followCount, focusMoves == FocusMoves.count,
			      read == .window(windowID) else { return }
			WorkspaceManager.shared.switchWorkspace(to: workspace, focusWindowID: windowID)
		}
	}

	/// The tracked window under the mouse pointer, the frontmost one where windows overlap.
	private func windowUnderMouse() -> WindowID? {
		guard let primaryHeight = ScreenFlip.primaryHeight,
		      let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
		else { return nil }
		let mouse = NSEvent.mouseLocation
		let point = ScreenFlip.point(mouse, primaryHeight: primaryHeight)
		let state = coordinator.state
		for entry in list {
			guard let id = entry[kCGWindowNumber as String] as? CGWindowID, state.isTracked(id),
			      let bounds = entry[kCGWindowBounds as String] as? [String: CGFloat]
			else { continue }
			let frame = CGRect(x: bounds["X"] ?? 0, y: bounds["Y"] ?? 0,
				width: bounds["Width"] ?? 0, height: bounds["Height"] ?? 0)
			if frame.contains(point) {
				return id
			}
		}
		return nil
	}

	// MARK: - Axis's own windows

	/// Axis's last window (Settings and the like) closed while Axis had focus. Axis stays the active
	/// app with no window, so keystrokes would go nowhere: focus goes back to the window that had it
	/// before, or else to a tile as when a tracked window closes.
	private func ownWindowClosed() {
		guard NSApp.isActive,
		      !NSApp.windows.contains(where: { $0.isVisible && $0.styleMask.contains(.titled) })
		else { return }
		let state = coordinator.state
		var target: WindowID?
		if let lastFocused, state.visibility(lastFocused) == .visible, state.isFocusable(lastFocused) {
			target = lastFocused
		} else {
			target = FocusRules.handoffTarget(in: state, context: FollowContext(
				focused: nil, previous: nil, changedAt: Self.uptime(),
				windowUnderMouse: windowUnderMouse(), previousMonitor: focusedMonitor))
		}
		guard let target, let window = coordinator.windowInfo(target) else { return }
		PerfLog.event("own window closed: focus back to \(PerfLog.describe(window))")
		window.focus()
	}

	// MARK: - Windows that just opened

	/// A window that just opened takes focus, as it does when it opens in front: one that opened
	/// behind another app's window would otherwise wait there unseen. Windows set aside by a launch
	/// and windows out of sight stay where they are.
	private func noteOpened(_ id: WindowID) {
		guard let record = coordinator.state.record(id), record.source == .created, record.visibility == .visible,
		      openedWindows.insert(id).inserted
		else { return }
		DispatchQueue.main.asyncAfter(deadline: .now() + Self.openedWindowFocusDelay) { [weak self] in
			guard let self, self.openedWindows.remove(id) != nil else { return }
			let state = self.coordinator.state
			// An app that stopped answering since the window opened is left alone: focusing it only
			// makes the main thread wait for the app.
			guard state.visibility(id) == .visible, state.focus.current != id, state.isFocusable(id),
			      let window = self.coordinator.windowInfo(id)
			else { return }
			window.focus()
		}
	}

	// MARK: - Apps coming to the front

	/// An app came to the front (Cmd+Tab, a Dock click, a link opening in it). When its focused
	/// window, or failing that one of its windows, is in a workspace out of sight, that workspace
	/// comes on screen right away rather than after the settle delay of other focus changes.
	private func appActivated(pid: PID, name: String) {
		guard !coordinator.isInTransition else { return }
		PerfLog.event("app activated: \(name)")
		DispatchQueue.main.asyncAfter(deadline: .now() + Self.activationDelay) { [weak self] in
			self?.followActivatedApp(pid)
		}
	}

	/// Finds the activated app's window to follow: its focused window when that is in a workspace,
	/// else the first of its windows that is. Both are read from the app off the main thread.
	private func followActivatedApp(_ pid: PID) {
		activationCount += 1
		let count = activationCount
		// Axis moving focus itself during the reads (a key that focused another window) ends this too
		let focusMoves = FocusMoves.count
		let access = AccessibilityManager.shared
		let followFirstWindow = { [weak self] in
			access.readWindowIDs(forPID: pid, "appActivated") { ids in
				guard let self, count == self.activationCount, focusMoves == FocusMoves.count else { return }
				let state = self.coordinator.state
				self.followActivated(ids.first { state.record($0)?.workspace != nil })
			}
		}
		guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
			followFirstWindow()
			return
		}
		access.readFocusedWindowID("appActivated") { [weak self] read in
			guard let self, count == self.activationCount, focusMoves == FocusMoves.count else { return }
			let focused: WindowID?
			if case .window(let id) = read {
				focused = id
			} else {
				focused = nil
			}
			let frame = focused.flatMap { ServerProbe.exists([$0], now: Self.uptime()).windows[$0]?.bounds }
			// If the activated app's focused window sits on an ignored display (even before display
			// notifications settle), stay put rather than falling back to another window in an inactive workspace.
			if let frame, IgnoredDisplaysStore.shared.isAXRectOnIgnoredScreen(frame) {
				return
			}
			switch FocusRules.activatedAppAction(focused: focused, focusedFrame: frame, in: self.coordinator.state) {
			case .follow(let id):
				self.followActivated(id)
			case .stay:
				return
			case .fallbackToFirstWindow:
				followFirstWindow()
			}
		}
	}

	/// Brings the workspace of the activated app's window on screen when it is out of sight.
	private func followActivated(_ target: WindowID?) {
		let state = coordinator.state
		guard let target, let record = state.record(target), let workspace = record.workspace,
		      !state.isActive(workspace)
		else { return }
		// A window just set aside by a launch keeps its distance: focus goes back instead
		if let bundleID = record.bundleID, LaunchAsideManager.shared.holdsFocus(bundleID: bundleID) {
			return
		}
		cancelPending()
		WorkspaceManager.shared.switchWorkspace(to: workspace, focusWindowID: target)
	}

	private static func uptime() -> Time {
		ProcessInfo.processInfo.systemUptime
	}
}
