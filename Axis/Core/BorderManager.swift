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

    private var isUpdating = false // Guards against concurrent updates
    private var pendingUpdate = false // Whether a new request arrived during an update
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
    
    /// Schedule an update (to prevent races)
    private func scheduleUpdateBorder() {
        if isUpdating {
            pendingUpdate = true
            return
        }
        performUpdateBorder()
    }
    
    private func performUpdateBorder() {
        isUpdating = true
        updateBorder()
        isUpdating = false
        
        // If a new request comes in during an update, update again
        if pendingUpdate {
            pendingUpdate = false
            performUpdateBorder()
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
        let focused = AccessibilityManager.shared.getFocusedWindow()

        // An app that does not answer is not retried: each read of it makes the main thread wait out the
        // timeout, and the update below keeps the border where it is for such an app
        let appAnswers = AccessibilityManager.shared.lastFocusedWindowError != .cannotComplete
        if focused?.id != windowID, retryCount < 6, appAnswers {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                self.updateBorderExpecting(windowID: windowID, retryCount: retryCount + 1)
            }
            return
        }

        scheduleUpdateBorder()
    }

    func updateBorder(withExplicitTarget explicitTarget: CGRect? = nil) {
        // Don't show the border while Mission Control is active
        if isInMissionControl {
            return
        }

        guard let focusedWindow = AccessibilityManager.shared.getFocusedWindow() else {
            // Keep the border in place during transient system overlays or when the frontmost app is slow to respond (.cannotComplete)
            if let bundleId = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
               transientOverlayBundleIds.contains(bundleId) {
                return
            }
            if AccessibilityManager.shared.lastFocusedWindowError == .cannotComplete {
                return
            }

            // Only log the moment a visible border disappears (not while it stays gone)
            if borderWindow != nil {
                let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "-"
                PerfLog.log("Border hidden: failed to get focus front=\(front)")
            }
            hideBorder(reason: "no focused window")
            return
        }

        if GapSelectManager.shared.isActive {
            hideBorder(reason: "gap select mode")
            return
        }

        // Don't show the border on windows of excluded apps
        if let bundleId = focusedWindow.app.bundleIdentifier,
           borderExcludedBundleIds.contains(bundleId) {
            hideBorder(reason: "excluded app \(bundleId)")
            return
        }

        // Don't show the border on windows Axis keeps out of sight (another workspace, Zen mode, the palette, hidden)
        if let visibility = TrackingCoordinator.shared.state.visibility(focusedWindow.id), visibility.isHiddenByAxis {
            hideBorder(reason: "focused window is \(visibility.logName) #\(focusedWindow.id)")
            return
        }
        
        let windowChanged = (currentWindowID != focusedWindow.id)
        let rawFrame = explicitTarget ?? focusedWindow.frame
        let targetRect = calculateBorderRect(for: rawFrame)
        if windowChanged || borderWindow?.isVisible != true {
            PerfLog.event("border: show on \(PerfLog.describe(focusedWindow)) at \(Self.describe(rawFrame))")
        }

        self.currentWindow = focusedWindow
        self.currentWindowID = focusedWindow.id
        checkedServerBounds = nil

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

        guard let currentWindow = currentWindow,
              let borderWindow = borderWindow,
              borderWindow.isVisible else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now >= frameCheckPausedUntil else { return }

        // The window list the tracking already reads says whether the window moved, without the
        // app. When it has nothing on the window (tracking paused, the window off screen) the app
        // is read as before
        let serverBounds = TrackingCoordinator.shared.onScreenBounds(of: currentWindow.id)
        if let serverBounds, serverBounds == checkedServerBounds { return }

        var positionRef: CFTypeRef?
        var sizeRef: CFTypeRef?

        let axElement = currentWindow.axElement

        let readStart = CFAbsoluteTimeGetCurrent()
        defer {
            let readElapsed = CFAbsoluteTimeGetCurrent() - readStart
            if PerfLog.enabled && readElapsed >= 0.005 {
                PerfLog.logf("Border.checkWindowFrame: %.1fms", readElapsed * 1000)
            }
        }

        let posResult = AXUIElementCopyAttributeValue(axElement, kAXPositionAttribute as CFString, &positionRef)
        // The app is busy, not gone: the border stays where it is. Each read of such an app makes the
        // main thread wait out the timeout, so the next one is a while away
        if posResult == .cannotComplete {
            frameCheckPausedUntil = ProcessInfo.processInfo.systemUptime + Self.busyAppRecheckInterval
            return
        }
        let sizeResult = AXUIElementCopyAttributeValue(axElement, kAXSizeAttribute as CFString, &sizeRef)
        if sizeResult == .cannotComplete {
            frameCheckPausedUntil = ProcessInfo.processInfo.systemUptime + Self.busyAppRecheckInterval
            return
        }

        // Extract the value from an AXValue (it can't be cast directly; a value of another type counts
        // as unreadable).
        // If a tracked window is torn down by the app quitting or a close, an AX error comes back here
        // (the pid check above can't catch it, since the foreground app itself doesn't change).
        // Left alone, the border would keep sitting at a position with no window there, so clear it first, then
        // Re-fetch the current focus
        guard posResult == .success, sizeResult == .success,
              let posValue = positionRef, let szValue = sizeRef,
              CFGetTypeID(posValue) == AXValueGetTypeID(), CFGetTypeID(szValue) == AXValueGetTypeID() else {
            hideBorder()
            scheduleUpdateBorder()
            return
        }

        var position = CGPoint.zero
        var size = CGSize.zero

        AXValueGetValue(unsafeDowncast(posValue, to: AXValue.self), .cgPoint, &position)
        AXValueGetValue(unsafeDowncast(szValue, to: AXValue.self), .cgSize, &size)

        let newFrame = CGRect(origin: position, size: size)
        let expectedBorderRect = calculateBorderRect(for: newFrame)

        let dx = abs(borderWindow.frame.origin.x - expectedBorderRect.origin.x)
        let dy = abs(borderWindow.frame.origin.y - expectedBorderRect.origin.y)
        let dw = abs(borderWindow.frame.width - expectedBorderRect.width)
        let dh = abs(borderWindow.frame.height - expectedBorderRect.height)

        if dx > 15 || dy > 15 || dw > 15 || dh > 15 {
            // Large position/size changes (window moves, resizes) are followed with a slide animation
            scheduleUpdateBorder()
            return
        } else if dx > 1 || dy > 1 || dw > 1 || dh > 1 {
            // Correct small position drift (1-14px) immediately
            borderWindow.setFrame(expectedBorderRect, display: true)
            borderView?.frame = NSRect(origin: .zero, size: expectedBorderRect.size)
        }
        // The border is on the window as its app reports it. Nothing to read until the window
        // moves, unless the app has not caught up with the window server yet: then the next
        // check reads it again
        if let serverBounds,
           abs(newFrame.minX - serverBounds.minX) <= 1, abs(newFrame.minY - serverBounds.minY) <= 1,
           abs(newFrame.width - serverBounds.width) <= 1, abs(newFrame.height - serverBounds.height) <= 1 {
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
    
    /// Called when the focused window changed without the frontmost app changing (another window
    /// of the same app), which the activation notification and the frontmost check miss.
    /// For a focus move that involves a workspace switch, switchWorkspace itself is the last to
    /// call updateBorder(), so the caller shouldn't call this in that case.
    func notifyFocusedWindowChanged() {
        scheduleUpdateBorder()
    }

    /// - Parameter reason: why it was hidden. Only logged when the border was actually showing
    func hideBorder(reason: String = #function) {
        if borderWindow?.isVisible == true {
            PerfLog.event("border: hidden (\(reason), was on #\(currentWindowID.map(String.init) ?? "-"))")
        }
        isAnimating = false
        borderWindow?.orderOut(nil)
        currentWindow = nil
        currentWindowID = nil
        checkedServerBounds = nil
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
