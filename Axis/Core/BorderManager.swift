//
//  BorderManager.swift
//  Axis
//
//  Created on 2026/01/27.
//

import AppKit
import Combine

class BorderManager: ObservableObject {
    static let shared = BorderManager()

    private var borderWindow: NSWindow?
    private var borderView: SelectionBorderView?
    private var currentWindow: WindowInfo?
    private var currentWindowID: CGWindowID?
    private var cancellables = Set<AnyCancellable>()
    private var updateTimer: Timer?

    /// A request to put the border on the focused window.
    private enum UpdateRequest: Equatable {
        /// Put it there now (at the requested frame instead of the window's own, when one is given
        /// and the focused window is the one it was worked out for).
        case update(requested: BorderRules.RequestedFrame?)
        /// Put it there once focus has reached `windowID` (see `updateBorderExpecting`).
        case expecting(windowID: CGWindowID, retryCount: Int)
    }

    /// The requests in the order they came. Each one reads the focused window off the main thread,
    /// so a frontmost app that answers slowly holds up the border only, and takes effect when its
    /// read is back, before the next one starts: one after the other, as they were asked for.
    private var updateRequests = SerialRequests<UpdateRequest>()

    private var isInMissionControl = false // True while Mission Control is showing
    private var isAnimating = false // True while the focus border slide animation is running

    // Settings
    private let padding: CGFloat = 10.0 // Border padding
    private let animationDuration: TimeInterval = 0.24 // Slide animation duration

    /// Apps that don't get a border.
    /// Empty, so popups get a border too. Add an app's bundle ID here to leave its windows without one.
    private let borderExcludedBundleIds: Set<String> = []

    /// System overlays, like notification banners and Control Center, that temporarily steal the frontmost position but have no focus window of their own.
    /// Even when these come to the front, don't hide the border — keep showing the previous window's border.
    /// Actually lives on the AccessibilityManager side (Focus Follows Mouse's hit test uses the same list too)
    private var transientOverlayBundleIds: Set<String> { AccessibilityManager.transientOverlayBundleIds }

    /// The frontmost app's pid seen on the last tick. Compared against it every tick in checkWindowFrame(), and
    /// Acts as a fallback for cases where the didActivateApplicationNotification notification doesn't fire or is delayed
    private var lastFrontmostPID: pid_t?

    /// The frame of the bordered window isn't read before this time (system uptime). Set when its
    /// app did not answer a read
    private var frameCheckPausedUntil: TimeInterval = 0
    private static let busyAppRecheckInterval: TimeInterval = 2

    /// The bordered window's bounds on the window server when its frame was last read from its
    /// app and the border matched it. While they stay the same the window has not moved, so the
    /// app is not asked again: a read of a busy app makes the main thread wait, 20 times a second.
    /// Nil after the border was placed anew, so every placement is checked against the app once
    private var checkedServerBounds: CGRect?

    /// The frame of the bordered window is being read from its app (off the main thread)
    private var isReadingFrame = false
    /// Goes up whenever the border is placed or hidden: a frame read that was under way belongs
    /// to the placement before, and is dropped when it comes back
    private var placementCount = 0
    private struct PendingVisibility {
        let windowID: CGWindowID
        let pid: pid_t
        let deadline: TimeInterval
    }
    private var pendingVisibility: PendingVisibility?
    private static let visibilityWaitDuration: TimeInterval = 2

    /// Whether to draw the border dashed. Since the border window is recreated on every focus move,
    /// State is held here and reflected in the view both at creation and on switches
    private var isDashed = false

    /// Toggle the border's dashed display (dashed only while waiting for a placement reservation)
    func setDashed(_ dashed: Bool) {
        guard isDashed != dashed else { return }
        isDashed = dashed
        borderView?.isDashed = dashed
    }

    private init() {
        lastFrontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        setupNotifications()
    }
    
    private func setupNotifications() {
        // Receive all notifications on the main thread to serialize them
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didActivateApplicationNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleUpdateBorder() }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .modeChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleUpdateBorder() }
            .store(in: &cancellables)
            
        updateTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            self?.checkWindowFrame()
        }
    }
    
    /// Ask for the border to be put on the focused window
    private func scheduleUpdateBorder() {
        enqueue(.update(requested: nil))
    }

    private func enqueue(_ request: UpdateRequest) {
        updateRequests.add(request)
        serveNextRequest()
    }

    /// Start the read of the next request, unless one is under way
    private func serveNextRequest() {
        while let (request, ticket) = updateRequests.next() {
            // Don't show the border while Mission Control is active
            if case .update = request, isInMissionControl {
                _ = updateRequests.finish(ticket)
                continue
            }

            AccessibilityManager.shared.readFocusedWindow("border") { [weak self] read in
                guard let self else { return }
                // A border hidden from outside meanwhile stays hidden: the request was asked for before that
                if self.updateRequests.finish(ticket) {
                    self.finish(request, with: read)
                }
                self.serveNextRequest()
            }
        }
    }

    private func finish(_ request: UpdateRequest, with read: AccessibilityManager.FocusedWindowRead) {
        switch request {
        case .update(let requested):
            applyUpdate(read, requested: requested)

        case .expecting(let windowID, let retryCount):
            // An app that does not answer is not asked again: the update below keeps the border where
            // it is for such an app
            if BorderRules.waitsForFocus(focused: read.window?.id, expected: windowID, retryCount: retryCount,
                                         appAnswered: read.error != .cannotComplete) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    self.updateBorderExpecting(windowID: windowID, retryCount: retryCount + 1)
                }
                return
            }
            applyUpdate(read, requested: nil)
        }
    }

    // A reusable helper method for creating the window
    private func createBorderWindow(for frame: CGRect) -> (NSWindow, SelectionBorderView) {
        let overlay = UnconstrainedOverlayWindow(
            contentRect: frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        
        overlay.isOpaque = false
        overlay.backgroundColor = .clear
        overlay.level = .floating
        overlay.ignoresMouseEvents = true
        overlay.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        overlay.isReleasedWhenClosed = false // Keep alive until explicitly closed
        
        let view = SelectionBorderView(frame: overlay.contentView!.bounds)
        view.wantsLayer = true
        view.showsFill = false // No fill in normal mode
        view.isDashed = isDashed // Keep the dashed style even if the border is rebuilt while waiting
        view.autoresizingMask = [.width, .height]
        overlay.contentView?.addSubview(view)
        
        return (overlay, view)
    }
    
    /// After a focus move, retry until focus actually reaches the target window, then update the border
    /// Works around macOS sometimes taking a while to update focus state
    func updateBorderExpecting(windowID: CGWindowID, retryCount: Int = 0) {
        enqueue(.expecting(windowID: windowID, retryCount: retryCount))
    }

    /// Put the border on the focused window, once that has been read (hide it when there is none)
    func updateBorder() {
        enqueue(.update(requested: nil))
    }

    /// Put the border on the focused window at `explicitTarget` instead of its own frame: the
    /// window is on its way there. The frame is worked out for `windowID`; when the read finds
    /// another window focused, that one gets the border at its own frame.
    func updateBorder(withExplicitTarget explicitTarget: CGRect, of windowID: CGWindowID) {
        enqueue(.update(requested: BorderRules.RequestedFrame(window: windowID, frame: explicitTarget)))
    }

    /// Put the border where a read of the focused window says
    private func applyUpdate(_ read: AccessibilityManager.FocusedWindowRead, requested: BorderRules.RequestedFrame?) {
        // Don't show the border while Mission Control is active
        if isInMissionControl {
            return
        }

        guard let focusedWindow = read.window else {
            // Keep the border in place during transient system overlays or when the frontmost app is slow to respond (.cannotComplete)
            if let bundleId = read.frontApp?.bundleIdentifier,
               transientOverlayBundleIds.contains(bundleId) {
                return
            }
            if read.error == .cannotComplete {
                return
            }

            // Only log the moment a visible border disappears (not while it stays gone)
            if borderWindow != nil {
                let front = read.frontApp?.bundleIdentifier ?? "-"
                PerfLog.log("Border hidden: failed to get focus front=\(front)")
            }
            hide(reason: "no focused window")
            return
        }

        if GapSelectManager.shared.isActive {
            hide(reason: "gap select mode")
            return
        }

        // Don't show the border on windows of excluded apps
        if let bundleId = focusedWindow.app.bundleIdentifier,
           borderExcludedBundleIds.contains(bundleId) {
            hide(reason: "excluded app \(bundleId)")
            return
        }

        // Don't show the border on windows on ignored displays
        if IgnoredDisplaysStore.shared.isAXRectOnIgnoredScreen(focusedWindow.frame) {
            hide(reason: "focused window on ignored display #\(focusedWindow.id)")
            return
        }

        // Don't show the border on windows Axis keeps out of sight (another workspace, Zen mode, the palette, hidden)
        if let visibility = TrackingCoordinator.shared.state.visibility(focusedWindow.id), visibility.isHiddenByAxis {
            hide(reason: "focused window is \(visibility.logName) #\(focusedWindow.id)")
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        let deadline = pendingVisibility.flatMap { $0.windowID == focusedWindow.id ? $0.deadline : nil }
            ?? now + Self.visibilityWaitDuration
        guard isWindowVisible(focusedWindow.id) else {
            hide(reason: "focused window is not visible")
            pendingVisibility = PendingVisibility(
                windowID: focusedWindow.id,
                pid: focusedWindow.app.processIdentifier,
                deadline: deadline)
            return
        }
        pendingVisibility = nil
        
        let windowChanged = (currentWindowID != focusedWindow.id)
        let rawFrame = BorderRules.frame(forFocused: focusedWindow.id, ownFrame: focusedWindow.frame, requested: requested)
        let targetRect = calculateBorderRect(for: rawFrame)
        if windowChanged || borderWindow?.isVisible != true {
            PerfLog.event("border: show on \(PerfLog.describe(focusedWindow)) at \(Self.describe(rawFrame))")
        }

        self.currentWindow = focusedWindow
        self.currentWindowID = focusedWindow.id
        checkedServerBounds = nil
        placementCount += 1

        // The focused window changed = it left the empty monitor
        if windowChanged {
            TilingEngine.shared.cursorMonitor = nil
            frameCheckPausedUntil = 0
        }

        if let existingWindow = borderWindow, existingWindow.isVisible {
            // If the border is already showing: slide-animate it if the position or size changed
            let oldFrame = existingWindow.frame
            let frameChanged = abs(oldFrame.origin.x - targetRect.origin.x) > 2 ||
                               abs(oldFrame.origin.y - targetRect.origin.y) > 2 ||
                               abs(oldFrame.width - targetRect.width) > 2 ||
                               abs(oldFrame.height - targetRect.height) > 2

            if frameChanged {
                let centerDistance = hypot(targetRect.midX - oldFrame.midX, targetRect.midY - oldFrame.midY)
                let isSameScreen = (centerDistance < 3000)

                if isSameScreen {
                    self.isAnimating = true
                    NSAnimationContext.runAnimationGroup({ context in
                        context.duration = self.animationDuration
                        context.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.3, 1.0)
                        existingWindow.animator().setFrame(targetRect, display: true)
                    }, completionHandler: { [weak self] in
                        self?.isAnimating = false
                    })
                } else {
                    existingWindow.setFrame(targetRect, display: true)
                }
            }
            existingWindow.orderFront(nil)
        } else {
            // Returning from hidden: show it instantly, with no animation
            if let existingWindow = borderWindow {
                existingWindow.setFrame(targetRect, display: true)
                existingWindow.orderFront(nil)
            } else {
                let (newWindow, newView) = createBorderWindow(for: targetRect)
                self.borderWindow = newWindow
                self.borderView = newView
                newWindow.orderFront(nil)
            }
        }
    }
    
    private func checkWindowFrame() {
        // Mission Control's state, as the window tracking's watcher last saw it
        let missionControlActive = TrackingCoordinator.shared.isMissionControlActive

        if missionControlActive != isInMissionControl {
            isInMissionControl = missionControlActive
            if isInMissionControl {
                pendingVisibility = nil
                // Mission Control starts → hide the border
                PerfLog.event("border: hidden (mission control started)")
                borderWindow?.orderOut(nil)
                return
            } else {
                // Mission Control ends → show the border again
                PerfLog.event("border: re-shown (mission control ended)")
                // Only a border that was on a window comes back; one hidden before (an empty
                // workspace, gap mode) would show where no window is
                if currentWindow != nil {
                    borderWindow?.orderFront(nil)
                }
            }
        }

        // Don't update while Mission Control is active
        if isInMissionControl { return }

        // Skip position correction while a slide animation is running, to avoid interfering with it
        if isAnimating { return }

        // Check whether the frontmost app's pid is unchanged from the last tick. Just a property read, so
        // This doesn't trigger any AX query, so it's safe to check every tick regardless of the exclusion flag.
        // Cases like launching via an external tool, where didActivateApplicationNotification doesn't arrive or is delayed, or
        // A safety net for when an excluded app closes and focus returns to the original app (only updates when a change is detected)
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if frontmostPID != lastFrontmostPID {
            lastFrontmostPID = frontmostPID
            scheduleUpdateBorder()
            return
        }

        if let pending = pendingVisibility {
            let now = ProcessInfo.processInfo.systemUptime
            guard now < pending.deadline, frontmostPID == pending.pid else {
                pendingVisibility = nil
                return
            }
            guard !updateRequests.isServing, updateRequests.waiting.isEmpty else { return }
            if isWindowVisible(pending.windowID) {
                pendingVisibility = nil
                scheduleUpdateBorder()
            }
            return
        }

        guard let currentWindow = currentWindow,
              let borderWindow = borderWindow,
              borderWindow.isVisible else { return }
        // An update on its way places the border anew; its frame is checked after that
        guard !updateRequests.isServing, updateRequests.waiting.isEmpty else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now >= frameCheckPausedUntil else { return }

        // The window list the tracking already reads says whether the window moved, without the
        // app. When it has nothing on the window (tracking paused, the window off screen) the app
        // is asked on every check
        let serverBounds = TrackingCoordinator.shared.onScreenBounds(of: currentWindow.id)
        if let serverBounds, serverBounds == checkedServerBounds { return }

        // The app is asked off the main thread, one read at a time: while it is busy the checks
        // wait for its answer instead of making the main thread wait for it
        guard !isReadingFrame else { return }
        isReadingFrame = true
        let placement = placementCount
        AccessibilityManager.shared.readFrame(of: currentWindow, "border") { [weak self] read in
            guard let self else { return }
            self.isReadingFrame = false
            guard placement == self.placementCount else { return }
            self.applyFrameCheck(read, serverBounds: serverBounds)
        }
    }

    /// Bring the border in line with the frame its window's app reports
    /// - Parameter serverBounds: where the window server showed the window when the read started
    private func applyFrameCheck(_ read: WindowFrameAXRead, serverBounds: CGRect?) {
        // The border may have left the screen since the read started (Mission Control)
        guard !isInMissionControl, currentWindow != nil,
              let borderWindow = borderWindow, borderWindow.isVisible else { return }

        let newFrame: CGRect
        switch read {
        case .busy:
            // The app is busy, not gone: the border stays where it is, and such an app is not asked
            // again for a while
            frameCheckPausedUntil = ProcessInfo.processInfo.systemUptime + Self.busyAppRecheckInterval
            return
        case .unreadable:
            // If a tracked window is torn down by the app quitting or a close, an AX error comes back here
            // (the pid check can't catch it, since the foreground app itself doesn't change).
            // Left alone, the border would keep sitting at a position with no window there, so clear it first, then
            // Re-fetch the current focus
            hide(reason: "checkWindowFrame()")
            scheduleUpdateBorder()
            return
        case .frame(let frame):
            if IgnoredDisplaysStore.shared.isAXRectOnIgnoredScreen(frame) {
                hide(reason: "window moved to ignored display")
                return
            }
            newFrame = frame
        }

        let expectedBorderRect = calculateBorderRect(for: newFrame)

        switch BorderRules.correction(borderFrame: borderWindow.frame, expected: expectedBorderRect) {
        case .follow:
            // Large position/size changes (window moves, resizes) are followed with a slide animation
            scheduleUpdateBorder()
            return
        case .snap:
            // Correct small position drift immediately
            borderWindow.setFrame(expectedBorderRect, display: true)
            borderView?.frame = NSRect(origin: .zero, size: expectedBorderRect.size)
        case .none:
            break
        }
        // The border is on the window as its app reports it. Nothing to read until the window
        // moves, unless the app has not caught up with the window server yet: then the next
        // check reads it again
        if let serverBounds, BorderRules.appAgrees(frame: newFrame, withServer: serverBounds) {
            checkedServerBounds = serverBounds
        } else {
            checkedServerBounds = nil
        }
    }
    
    private func calculateBorderRect(for windowFrame: CGRect) -> CGRect {
        // Convert Accessibility coordinates (top-left origin) to Cocoa coordinates (bottom-left origin)
        let cocoaFrame = ScreenFlip.rect(windowFrame)
        
        return CGRect(
            x: cocoaFrame.origin.x - padding,
            y: cocoaFrame.origin.y - padding,
            width: cocoaFrame.width + (padding * 2),
            height: cocoaFrame.height + (padding * 2)
        )
    }

    private func isWindowVisible(_ id: CGWindowID) -> Bool {
        let snapshot = ServerProbe.onScreen(now: ProcessInfo.processInfo.systemUptime)
        guard let window = snapshot.windows[id] else { return false }
        return BorderRules.isVisible(alpha: window.alpha, isOnScreen: window.isOnScreen)
    }
    
    /// Called when the focused window changed without the frontmost app changing (another window
    /// of the same app), which the activation notification and the frontmost check miss.
    /// For a focus move that involves a workspace switch, switchWorkspace itself is the last to
    /// call updateBorder(), so the caller shouldn't call this in that case.
    func notifyFocusedWindowChanged() {
        scheduleUpdateBorder()
    }

    /// Hide the border. The requests still waiting were asked for before this, so they go too.
    /// - Parameter reason: why it was hidden. Only logged when the border was actually showing
    func hideBorder(reason: String = #function) {
        updateRequests.cancelAll()
        hide(reason: reason)
    }

    private func hide(reason: String) {
        pendingVisibility = nil
        if borderWindow?.isVisible == true {
            PerfLog.event("border: hidden (\(reason), was on #\(currentWindowID.map(String.init) ?? "-"))")
        }
        isAnimating = false
        borderWindow?.orderOut(nil)
        currentWindow = nil
        currentWindowID = nil
        checkedServerBounds = nil
        placementCount += 1
    }

    /// "x,y w×h" with integer values, for log lines
    static func describe(_ rect: CGRect) -> String {
        String(format: "%.0f,%.0f %.0fx%.0f", rect.origin.x, rect.origin.y, rect.width, rect.height)
    }
}

// MARK: - Selection Border View

/// The view that draws the border around the focused window
/// AppKit moves a window that sticks out above the top of a screen down below the menu bar when it is
/// ordered front. The border has to follow windows that touch or cross the top edge exactly, so it keeps
/// the frame it is given.
private class UnconstrainedOverlayWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

class SelectionBorderView: NSView {

    var showsFill: Bool = true {
        didSet { self.setNeedsDisplay(bounds) }
    }

    var borderColor: NSColor = NSPalette.pureWhite {
        didSet { self.setNeedsDisplay(bounds) }
    }

    var fillColor: NSColor = NSPalette.pureWhite.withAlphaComponent(0.15) {
        didSet { self.setNeedsDisplay(bounds) }
    }

    /// Whether to draw the border dashed (set true only while waiting for a placement reservation, as the signal that the mode was entered)
    var isDashed: Bool = false {
        didSet { self.setNeedsDisplay(bounds) }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        // The border is drawn a bit thicker (4pt), so draw with room for that plus an 8pt margin
        // As a result, the border ends up drawn about 2pt outside the actual window (Padding 10 - Inset 8 = 2)
        let inset: CGFloat = 8
        let cornerRadius: CGFloat = 12

        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: inset, dy: inset), xRadius: cornerRadius, yRadius: cornerRadius)

        // The background fill (only when showsFill is true)
        if showsFill {
            fillColor.setFill()
            path.fill()
        }

        // Draw the border
        borderColor.setStroke()
        path.lineWidth = 4
        if isDashed {
            path.setLineDash([6, 5], count: 2, phase: 0)
        }
        path.stroke()
    }
}
