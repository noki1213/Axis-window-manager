//
//  FocusFollowsMouseManager.swift
//  Axis
//
//  Automatically focuses and raises the window under the mouse (focus follows mouse).
//  Handled in-process so it can auto-pause based on Axis's own state (mid Space-switch, mid selection mode, etc.).
//

import AppKit
import Combine

class FocusFollowsMouseManager: ObservableObject {
	static let shared = FocusFollowsMouseManager()

	// MARK: - Settings (settings.json)

	/// Whether the feature is on or off
	@Published var isEnabled: Bool {
		didSet { SettingsStore.shared.set("focusFollowsMouse", isEnabled) }
	}

	/// The delay from the mouse landing on it to focusing (milliseconds)
	@Published var delayMs: Double {
		didSet { SettingsStore.shared.set("focusFollowsMouseDelayMs", delayMs) }
	}

	private var settingsObserver: AnyCancellable?

	// MARK: - Internal state

	private var globalMonitor: Any?
	/// The delayed focus task (recreated every time the mouse moves)
	private var pendingWork: DispatchWorkItem?

	/// A hover reads the focused window off the main thread first; this says whether the answer
	/// still belongs to where the pointer rests, with focus not moved by anything else since
	private var readGate = HoverReadGate()

	/// For measurement: the reason for the most recent early return (logging is suppressed while the reason stays the same)
	private var lastSkipReason: String?

	/// For measurement: why the last hit test gave up, when that was for a reason more specific than
	/// "nothing under the mouse". Cleared at the start of every hit test
	private var hitTestSkipReason: String?

	private init() {
		let settings = SettingsStore.shared
		// Default: enabled, 50ms
		isEnabled = settings.bool("focusFollowsMouse", default: true)
		delayMs = settings.number("focusFollowsMouseDelayMs", default: 50, in: 0...500)
		settingsObserver = settings.externalChange.sink { [weak self] in self?.reloadSettings() }
	}

	/// Take over the values of an edited settings file
	private func reloadSettings() {
		let settings = SettingsStore.shared
		let enabled = settings.bool("focusFollowsMouse", default: true)
		if enabled != isEnabled { isEnabled = enabled }
		let delay = settings.number("focusFollowsMouseDelayMs", default: 50, in: 0...500)
		if delay != delayMs { delayMs = delay }
	}

	// MARK: - Starting monitoring

	/// Start monitoring mouse movement (called once from AppDelegate)
	func start() {
		guard globalMonitor == nil else { return }
		// Global monitor: receives mouse movement over other apps
		// (.mouseMoved only fires for movement without a button held; it doesn't fire during a drag)
		globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
			self?.onMouseMoved()
		}
	}

	// MARK: - Main body

	private func onMouseMoved() {
		guard isEnabled else { return }

		// Every time the mouse moves, cancel the previous delayed focus and schedule a new one
		// (Only fires once the cursor has been still for delayMs = same debounce behavior as AutoRaise)
		pendingWork?.cancel()
		readGate.pointerMoved()

		// For measurement: record the scheduled time and the configured delay, and check the drift against the actual measured delay until it fires
		let perfScheduledAt = CFAbsoluteTimeGetCurrent()
		let perfExpectedDelay = delayMs / 1000.0

		let work = DispatchWorkItem { [weak self] in
			if PerfLog.enabled {
				let actualDelay = CFAbsoluteTimeGetCurrent() - perfScheduledAt
				let drift = actualDelay - perfExpectedDelay
				// A congested main thread should show up as a bigger drift, so just watch the drift
				if drift >= 0.005 {
					PerfLog.logf("FFM onMouseMoved delay: expected %.1fms actual %.1fms (drift +%.1fms)",
						  perfExpectedDelay * 1000, actualDelay * 1000, drift * 1000)
				}
			}
			self?.focusWindowUnderMouse()
		}
		pendingWork = work
		DispatchQueue.main.asyncAfter(deadline: .now() + perfExpectedDelay, execute: work)
	}

	/// For measurement: suppress logging while the early-return reason stays the same, and print one line only when the reason changes
	private func logSkipReason(_ reason: String) {
		guard PerfLog.enabled else { return }
		guard lastSkipReason != reason else { return }
		lastSkipReason = reason
		PerfLog.logf("FFM skip: %@", reason)
	}

	/// Whether Axis's own state keeps hover focus off right now (prevents mis-focus specific to the built-in display)
	private func isHoverSuspended() -> Bool {
		// Do nothing while a workspace switch settles (the switch logic focuses the correct window)
		guard !TrackingCoordinator.shared.isInTransition else {
			logSkipReason("workspace switch")
			return true
		}

		// Do nothing while in gap selection mode
		guard !GapSelectManager.shared.isActive else {
			logSkipReason("gapSelectMode")
			return true
		}

		// Do nothing while Mission Control is showing
		guard !TrackingCoordinator.shared.isMissionControlActive else {
			logSkipReason("missionControl")
			return true
		}
		return false
	}

	/// What the hit test found under the pointer.
	private enum Hit {
		/// A tracked window: it is known without asking its app
		case known(WindowInfo)
		/// A window the tracking does not know: its app is asked for it
		case unknown(id: CGWindowID, pid: pid_t)
	}

	/// The window a hover may focus, with what was read on the way to it.
	private struct HoverTarget {
		let window: WindowInfo
		/// The window that had focus when the hover started
		let focusedID: CGWindowID?
		let mouseLocation: CGPoint
	}

	/// The pointer came to rest: find the window under it and focus it. What that takes from other
	/// apps (which window has focus, a window the tracking does not know, whether a panel holds
	/// the keyboard) is read off the main thread, since an app can be slow to answer
	private func focusWindowUnderMouse() {
		guard !isHoverSuspended() else { return }

		// One hover at a time; a rest that comes while it reads is served when it is done
		guard let ticket = readGate.pointerRested(focusMoves: FocusMoves.count) else { return }
		findHoverTarget(ticket) { [weak self] target in
			guard let self else { return }
			// A key or a command that moved focus during the reads came after the pointer's rest:
			// focus stays where it put it
			switch self.readGate.readFinished(ticket, focusMoves: FocusMoves.count) {
			case .startOver:
				self.focusWindowUnderMouse()
			case .drop:
				break
			case .proceed:
				if let target {
					self.focus(target)
				}
			}
		}
	}

	/// Find the window under the pointer that hover focus may go to. `completion` runs exactly
	/// once, on the main thread, with nil when there is none
	private func findHoverTarget(_ ticket: HoverReadGate.Ticket, completion: @escaping (HoverTarget?) -> Void) {
		AccessibilityManager.shared.readFocusedWindowID("FFM") { [weak self] read in
			// The read took a moment: the pointer may have moved on, focus may have been moved by a
			// key, and a workspace switch, gap mode or Mission Control may have begun
			guard let self, self.isEnabled, self.readGate.isCurrent(ticket, focusMoves: FocusMoves.count),
			      !self.isHoverSuspended() else {
				completion(nil)
				return
			}
			var focusedID: CGWindowID?
			if case .window(let id) = read {
				focusedID = id
			}

			// --- Identify the window directly under the mouse ---

			let mouseLocation = NSEvent.mouseLocation
			if IgnoredDisplaysStore.shared.isPointOnIgnoredScreen(mouseLocation) {
				self.logSkipReason("ignored display")
				completion(nil)
				return
			}
			guard let hit = self.topmostWindowAt(mouseLocation, focusedID: focusedID) else {
				self.logSkipReason(self.hitTestSkipReason ?? "no hit")
				completion(nil)
				return
			}
			self.resolve(hit) { window in
				completion(window.map { HoverTarget(window: $0, focusedID: focusedID, mouseLocation: mouseLocation) })
			}
		}
	}

	/// Turn what the hit test found into the window hover focus may go to. `completion` runs
	/// exactly once, on the main thread, with nil when focus stays where it is
	private func resolve(_ hit: Hit, completion: @escaping (WindowInfo?) -> Void) {
		switch hit {
		case .known(let window):
			rejectPassivePanel(window, completion: completion)

		case .unknown(let id, let pid):
			// Not in its app's window list means it's a panel outside AX management (e.g. a CleanShot X
			// preview), so the hover ends here without searching further back. Silencing
			// focus-follows-mouse while the mouse is over it is correct, and searching further back
			// would let focus jump to the tile underneath
			AccessibilityManager.shared.readWindow(id, ofPID: pid, "FFM") { [weak self] window in
				guard let self, let window else {
					self?.logSkipReason("no hit")
					completion(nil)
					return
				}
				self.rejectPassivePanel(window, completion: completion)
			}
		}
	}

	/// Hand `window` on unless it is a panel that cannot take keyboard focus.
	/// A background app's HUD/toast panel (non-activating, so it can never become the focused window)
	/// must not be focused: activating its app only makes focus fetching fail until the user
	/// clicks elsewhere, and the border disappears meanwhile.
	/// The hover stays silent while the mouse is on it, the same as for a panel outside AX management.
	/// Passing through to the tile beneath instead would take focus off a panel the mouse is
	/// sitting on, and a non-activating panel never gets it back: clicking one doesn't front its
	/// app, so the next mouse move takes focus straight back to the tile and the panel can no
	/// longer be used at all
	private func rejectPassivePanel(_ window: WindowInfo, completion: @escaping (WindowInfo?) -> Void) {
		guard Self.looksLikePanel(window) else {
			completion(window)
			return
		}
		// A panel that holds focus has already proved it can take it, so it counts as focusable
		// whatever its subrole says
		AccessibilityManager.shared.readIsFocusedInApp(window, "FFM") { [weak self] isFocused in
			if !isFocused, PerfLog.enabled {
				self?.logSkipReason("non-focusable panel under the mouse \(PerfLog.describe(window))")
			}
			completion(isFocused ? window : nil)
		}
	}

	/// Focus the window a hover found and bring it to the front
	private func focus(_ target: HoverTarget) {
		let perfStart = CFAbsoluteTimeGetCurrent()
		defer {
			if PerfLog.enabled {
				let elapsed = CFAbsoluteTimeGetCurrent() - perfStart
				if elapsed >= 0.005 {
					PerfLog.logf("FFM.focus: %.1fms", elapsed * 1000)
				}
			}
		}

		// The reads took a moment: a workspace switch, gap mode or Mission Control may have begun
		guard !isHoverSuspended() else { return }

		let window = target.window

		// Never focus windows on an ignored display
		if IgnoredDisplaysStore.shared.isPointOnIgnoredScreen(target.mouseLocation)
			|| IgnoredDisplaysStore.shared.isAXRectOnIgnoredScreen(window.frame) {
			logSkipReason("ignored display")
			return
		}

		// Excludes Axis's own windows (border overlay, palette) other than the laid-out ones (settings screen)
		guard window.app.processIdentifier != OwnWindows.pid || OwnWindows.shared.ids.contains(window.id) else {
			logSkipReason("Axis itself")
			return
		}

		// Windows currently stashed in a hidden corner (another workspace, Zen mode, the palette) are excluded
		// (Prevents focus from jumping when the mouse touches the 1px sliver of a hidden window)
		if let visibility = TrackingCoordinator.shared.state.visibility(window.id), visibility.isHiddenByAxis {
			logSkipReason("hidden window (\(visibility.logName))")
			return
		}

		// Do nothing if the window is already focused
		if target.focusedID == window.id {
			logSkipReason("already focused")
			return
		}

		// Since it proceeds to actual focus handling, it's fine to log a line again on the next early return
		lastSkipReason = nil

		// --- Focus + bring to front ---

		// focus() bundles together activating the app, setting AXFocused, and raising the window
		window.focus()

		// If what got focused is a tiled window (not floating),
		// Because raise buries the floating window behind the tiles,
		// Re-raise that screen's floating windows to the front (without stealing focus).
		// Without this, a floating window gets buried just from the mouse passing over a tile, and
		// After this, hovering can no longer reach the floating window
		if TrackingCoordinator.shared.state.placement(window.id) == .tiled,
		   let screen = IgnoredDisplaysStore.shared.managedScreens().first(where: { $0.frame.contains(target.mouseLocation) }) {
			PerfLog.measure("FFM.raiseFloatingWindows", threshold: 0.005) {
				TilingEngine.shared.raiseFloatingWindows(on: screen)
			}
		}

		// Update the border only after focus has actually taken effect (same mechanism as JKLI movement)
		BorderManager.shared.updateBorderExpecting(windowID: window.id)
	}

	/// The upper bound on window layers subject to hit testing (anything at or above this is ignored)
	/// Windows the user actually focuses fall roughly within 0 to 103
	/// (normal 0 / floating panel 3 / status 25 / popup 103, etc.)
	/// 1000 and above is the layer for screen savers, shields, and desktop widgets, and
	/// In particular, while showing a screenshot preview CleanShot X uses a layer-2147483628
	/// Place an overlay covering the whole screen. Letting this get hit means anywhere on screen
	/// That overlay becomes frontmost, and focus-follows-mouse stops responding entirely
	private static let maxHitTestLayer = 1000

	/// A cache from pid to bundle id. Since focus-follows-mouse runs on every mouse move,
	/// Avoid querying NSRunningApplication every single time.
	/// Since the system UI process stays resident and its pid never changes, there's no risk of mixing it up
	private var bundleIdCache: [pid_t: String] = [:]

	private func bundleIdentifier(forPID pid: pid_t) -> String? {
		if let cached = bundleIdCache[pid] { return cached }
		guard let bundleId = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return nil }
		bundleIdCache[pid] = bundleId
		return bundleId
	}

	/// Return the frontmost window at the given coordinates (screen coordinates, bottom-left origin)
	/// Hit-testing frames in app order can't pick the frontmost window when a floating window overlaps a tile.
	/// Here, identifying the window ID via CGWindowList (Z-order: front to back)
	/// ensures it always picks the visible window directly under the mouse.
	///
	/// A "genuine floating window" like a CleanShot X screenshot preview
	/// It appears as a floating-level NSPanel rather than the normal layer (layer == 0).
	/// If only the normal layer is considered, hits pass straight through that panel and land on the tile behind it, and
	/// Focus jumps to the tile underneath even while touching the panel. So a negative layer
	/// Everything except things like the desktop is subject to hit testing.
	///
	/// Reaching the focused window under the point before any hit means the pointer is on it,
	/// so the result is nil whatever layer it sits on. A panel above menu-bar level that holds
	/// the keyboard would otherwise be skipped by the layer bound, and the window behind it
	/// would take focus every time the pointer moves on the panel.
	private func topmostWindowAt(_ point: CGPoint, focusedID: CGWindowID?) -> Hit? {
		hitTestSkipReason = nil
		return PerfLog.measure("FFM.topmostWindowAt", threshold: 0.005) {
			// CGWindowList uses a top-left origin, so convert it
			let cgPoint = ScreenFlip.point(point)

			let windowList = PerfLog.measure("FFM.topmostWindowAt/CGWindowListCopyWindowInfo", threshold: 0.005) {
				CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
			}
			let ownPID = ProcessInfo.processInfo.processIdentifier

			// Hit-test from front to back
			for entry in windowList {
				guard let layer = entry[kCGWindowLayer as String] as? Int,
					  let boundsDict = entry[kCGWindowBounds as String] as? [String: CGFloat],
					  let windowID = entry[kCGWindowNumber as String] as? CGWindowID,
					  let pid = entry[kCGWindowOwnerPID as String] as? pid_t else { continue }

				if windowID == focusedID {
					let bounds = CGRect(x: boundsDict["X"] ?? 0, y: boundsDict["Y"] ?? 0,
										width: boundsDict["Width"] ?? 0, height: boundsDict["Height"] ?? 0)
					if bounds.contains(cgPoint) {
						hitTestSkipReason = "pointer on the focused window"
						return nil
					}
				}

				guard layer >= 0, layer < Self.maxHitTestLayer else { continue }

				// A fully transparent window is "invisible", so let it pass through.
				// This is the case for full-screen catch-all windows created by things like notification banners
				if let alpha = entry[kCGWindowAlpha as String] as? Double, alpha <= 0.01 { continue }

				// Let Axis's own windows (border overlay, palette) pass through; the laid-out ones
				// (settings screen) are hit like any app's.
				// The border overlay always sits in front of the focused window, so
				// If we don't reject it here, every hit gets absorbed by the overlay and focus-follows-mouse stops working
				// The menu bar panel sits at menu level above everything; the pointer on it is not
				// on any window behind it, and focusing one would take the keyboard from the panel
				if pid == ownPID && !OwnWindows.shared.ids.contains(windowID) {
					let bounds = CGRect(x: boundsDict["X"] ?? 0, y: boundsDict["Y"] ?? 0,
										width: boundsDict["Width"] ?? 0, height: boundsDict["Height"] ?? 0)
					if layer >= Int(CGWindowLevelForKey(.popUpMenuWindow)), bounds.contains(cgPoint) {
						hitTestSkipReason = "Axis menu panel"
						return nil
					}
					continue
				}

				let bounds = CGRect(x: boundsDict["X"] ?? 0, y: boundsDict["Y"] ?? 0,
									width: boundsDict["Width"] ?? 0, height: boundsDict["Height"] ?? 0)
				guard bounds.contains(cgPoint) else { continue }

				// Let system overlays like notification banners and Control Center pass through too.
				// These have a catch-all window covering the entire screen, so letting them get hit
				// focus and the border end up moving to the full-screen-sized window.
				// Only resolve bundle IDs for hit candidates, so we don't add scanning overhead
				if let bundleId = bundleIdentifier(forPID: pid),
				   AccessibilityManager.transientOverlayBundleIds.contains(bundleId) { continue }

				// A tracked window is already known: its app is not asked, so an app that is busy
				// does not hold up the hover just because the pointer came to rest on it. Any
				// other window is looked up in its app's window list
				if let known = TrackingCoordinator.shared.windowInfo(windowID) {
					return .known(known)
				}
				return .unknown(id: windowID, pid: pid)
			}
			return nil
		}
	}

	/// A window that may be unable to take keyboard focus: not a standard window, not a dialog,
	/// without a close button.
	/// Borderless NSPanels report AXSystemDialog / AXFloatingWindow / AXUnknown here, so the subrole alone
	/// cannot tell a passive HUD from a panel the user types into (a launcher, a file picker); whether
	/// it holds focus in its own app right now tells them apart
	private static func looksLikePanel(_ window: WindowInfo) -> Bool {
		if window.subrole == kAXStandardWindowSubrole as String { return false }
		if window.subrole == kAXDialogSubrole as String { return false }
		if window.hasCloseButton { return false }
		return true
	}
}
