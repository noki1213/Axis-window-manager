//
//  AccessibilityManager.swift
//  Axis
//
//  Created on 2026/01/27.
//

import AppKit
import ApplicationServices
import Combine

/// Handles Accessibility permission management and window access
class AccessibilityManager: ObservableObject {
    static let shared = AccessibilityManager()

    /// System UI that temporarily steals the frontmost position but has no focus window of its own.
    /// Notification banners and Control Center, in order to catch clicks outside the banner,
    /// Create a transparent catch-all window covering the whole screen. Treating this as a normal window
    /// treating it that way causes problems like the border expanding to fill the whole screen, or wrongly concluding focus was lost
    /// causes problems, so both BorderManager and Focus Follows Mouse reference this list to exclude them
    static let transientOverlayBundleIds: Set<String> = [
        "com.apple.notificationcenterui",
        "com.apple.controlcenter",
        "com.apple.Spotlight",
        "com.apple.dock"
    ]

    @Published var isAccessibilityEnabled: Bool = false

    private var pollTimer: Timer?

    private init() {
        _ = checkAccessibility()
    }
    
    // MARK: - Accessibility Permission
    
    /// Check the Accessibility permission
    func checkAccessibility() -> Bool {
        let trusted = AXIsProcessTrusted()
    DispatchQueue.main.async {
            self.isAccessibilityEnabled = trusted
        }
        return trusted
    }
    
    /// Request the Accessibility permission (opens System Settings)
    func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        AXIsProcessTrustedWithOptions(options)
        startPollingAccessibility()
    }
    
    /// Poll until the permission is granted
    private func startPollingAccessibility() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] timer in
            if self?.checkAccessibility() == true {
                timer.invalidate()
                self?.pollTimer = nil
                // Initialization run after permission is granted
                NotificationCenter.default.post(name: .accessibilityPermissionGranted, object: nil)
            }
        }
    }
    
    // MARK: - Focused window

    /// Where the focused window is read off the main thread.
    private static let readQueue = DispatchQueue(label: "com.noki.Axis.focused-window", qos: .userInitiated, attributes: .concurrent)

    /// What a read of the focused window found.
    struct FocusedWindowRead {
        /// The focused window with the facts its app reports; nil when there is none or it could
        /// not be read.
        var window: WindowInfo?
        /// The error of the focused-window call when it failed (`.cannotComplete`: the app did not
        /// answer in time, so nothing is known about its focus).
        var error: AXError?
        /// The frontmost app when the read started: the app that was asked.
        var frontApp: NSRunningApplication?
    }

    /// Get the focused window. The calling thread, the main one, waits for the frontmost app to
    /// answer, so this is for the commands that act on the focused window right away; whatever
    /// can go on later uses `readFocusedWindow`.
    /// Which window has focus is always asked of the app. The other facts of a window the tracking
    /// knows come from there (as its app last reported them), with the frame the window server has
    /// for it now; only a window the tracking does not know is asked for them.
    /// - Parameter site: who asks, for the performance log
    func getFocusedWindow(_ site: String) -> WindowInfo? {
        guard isAccessibilityEnabled else { return nil }
        guard let frontApp = NSWorkspace.shared.frontmostApplication else {
            PerfLog.reportFocusLost(reason: "no frontmost app", app: "-")
            return nil
        }
        let start = CFAbsoluteTimeGetCurrent()
        defer { Self.logMainThreadRead("AX.getFocusedWindow", site, since: start) }

        var read = FocusedWindowAXRead.read(pid: frontApp.processIdentifier, withFacts: false)
        if case .window(let element, let id) = read.outcome {
            if let facts = TrackingCoordinator.shared.windowFacts(id) {
                PerfLog.reportFocusRecovered(app: frontApp.bundleIdentifier ?? frontApp.localizedName ?? "?")
                return WindowInfo(facts: facts, element: element, app: frontApp)
            }
            read.facts = WindowAXFacts.read(element, knownID: id)
        }
        return finishFocusedWindowRead(read, frontApp: frontApp).window
    }

    /// Reads the focused window off the main thread, so a frontmost app that answers slowly holds
    /// nothing else up. Every fact of the window is asked of its app. `completion` runs on the
    /// main thread, always after this call has returned.
    /// - Parameter site: who asks, for the performance log
    func readFocusedWindow(_ site: String, completion: @escaping (FocusedWindowRead) -> Void) {
        guard isAccessibilityEnabled else {
            DispatchQueue.main.async { completion(FocusedWindowRead()) }
            return
        }
        guard let frontApp = NSWorkspace.shared.frontmostApplication else {
            PerfLog.reportFocusLost(reason: "no frontmost app", app: "-")
            DispatchQueue.main.async { completion(FocusedWindowRead()) }
            return
        }
        let pid = frontApp.processIdentifier
        // Axis's own process answers on the asking thread: its windows are read on the main thread.
        (pid == OwnWindows.pid ? DispatchQueue.main : Self.readQueue).async {
            let start = CFAbsoluteTimeGetCurrent()
            let read = FocusedWindowAXRead.read(pid: pid, withFacts: true)
            let elapsed = CFAbsoluteTimeGetCurrent() - start
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    Self.logBackgroundRead("focusedWindow", site, elapsed: elapsed)
                    completion(self.finishFocusedWindowRead(read, frontApp: frontApp))
                }
            }
        }
    }

    /// The main-thread end of a focused-window read: the window handle, and the lines that track
    /// a focus that cannot be read.
    private func finishFocusedWindowRead(_ read: FocusedWindowAXRead, frontApp: NSRunningApplication) -> FocusedWindowRead {
        let appName = frontApp.bundleIdentifier ?? frontApp.localizedName ?? "?"
        switch read.outcome {
        case .callFailed(let error):
            // For tracking down the border-disappearing issue. Records the AX error code and elapsed time
            // (around 0.3 seconds means a timeout; -25204 is no response, -25212 is no such attribute)
            PerfLog.reportFocusLost(
                reason: String(format: "AX error %d (%.0fms)", error.rawValue, read.callElapsed * 1000),
                app: appName
            )
            return FocusedWindowRead(window: nil, error: error, frontApp: frontApp)
        case .notAnElement:
            PerfLog.reportFocusLost(reason: "focused window is not an element", app: appName)
            return FocusedWindowRead(window: nil, error: nil, frontApp: frontApp)
        case .noWindowID:
            // When AX returned a window but its window ID couldn't be obtained
            PerfLog.reportFocusLost(reason: "could not get window ID", app: appName)
            return FocusedWindowRead(window: nil, error: nil, frontApp: frontApp)
        case .window:
            guard let facts = read.facts else {
                return FocusedWindowRead(window: nil, error: nil, frontApp: frontApp)
            }
            PerfLog.reportFocusRecovered(app: appName)
            return FocusedWindowRead(window: WindowInfo(axFacts: facts, app: frontApp), error: nil, frontApp: frontApp)
        }
    }

    /// Get just the ID of the focused window, for the commands that only need to know which
    /// window has focus. The calling thread, the main one, waits for the frontmost app to answer
    /// - Parameter site: who asks, for the performance log
    func getFocusedWindowID(_ site: String) -> CGWindowID? {
        if case .window(let id) = readFocusedWindowID(site) {
            return id
        }
        return nil
    }

    /// Read the focused window's ID on the calling thread, the main one, saying whether the app answered
    /// - Parameters:
    ///   - site: who asks, for the performance log
    ///   - timeout: the longest the read may block (in seconds)
    func readFocusedWindowID(_ site: String, timeout: TimeInterval = 0.3) -> FocusedWindowIDRead {
        guard isAccessibilityEnabled,
              let frontApp = NSWorkspace.shared.frontmostApplication else {
            return .noWindow
        }
        let start = CFAbsoluteTimeGetCurrent()
        defer { Self.logMainThreadRead("AX.getFocusedWindowID", site, since: start) }
        return FocusedWindowAXRead.readID(pid: frontApp.processIdentifier, timeout: timeout)
    }

    /// Reads the focused window's ID off the main thread; it finds what the read on the main
    /// thread finds. `completion` runs on the main thread, always after this call has returned.
    /// - Parameters:
    ///   - site: who asks, for the performance log
    ///   - timeout: the longest a call may block (in seconds)
    func readFocusedWindowID(_ site: String, timeout: TimeInterval = 0.3,
                             completion: @escaping (FocusedWindowIDRead) -> Void) {
        guard isAccessibilityEnabled,
              let frontApp = NSWorkspace.shared.frontmostApplication else {
            DispatchQueue.main.async { completion(.noWindow) }
            return
        }
        let pid = frontApp.processIdentifier
        (pid == OwnWindows.pid ? DispatchQueue.main : Self.readQueue).async {
            let start = CFAbsoluteTimeGetCurrent()
            let read = FocusedWindowAXRead.readID(pid: pid, timeout: timeout)
            let elapsed = CFAbsoluteTimeGetCurrent() - start
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    Self.logBackgroundRead("focusedWindowID", site, elapsed: elapsed)
                    completion(read)
                }
            }
        }
    }

    /// Reads the IDs of an app's windows, in the order the app lists them, off the main thread
    /// (an app that can't be read is reported as having no windows). `completion` runs on the
    /// main thread, always after this call has returned.
    func readWindowIDs(forPID pid: pid_t, _ site: String, completion: @escaping ([CGWindowID]) -> Void) {
        guard isAccessibilityEnabled else {
            DispatchQueue.main.async { completion([]) }
            return
        }
        (pid == OwnWindows.pid ? DispatchQueue.main : Self.readQueue).async {
            let start = CFAbsoluteTimeGetCurrent()
            let ids = FocusedWindowAXRead.windowIDs(pid: pid)
            let elapsed = CFAbsoluteTimeGetCurrent() - start
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    Self.logBackgroundRead("windowIDs", site, elapsed: elapsed)
                    completion(ids)
                }
            }
        }
    }

    /// Reads the facts of one window of an app off the main thread, finding it in the list of
    /// windows the app hands out (nil when it is not there, or the app can't be read).
    /// `completion` runs on the main thread, always after this call has returned.
    func readWindow(_ id: CGWindowID, ofPID pid: pid_t, _ site: String, completion: @escaping (WindowInfo?) -> Void) {
        guard isAccessibilityEnabled, let app = NSRunningApplication(processIdentifier: pid) else {
            DispatchQueue.main.async { completion(nil) }
            return
        }
        (pid == OwnWindows.pid ? DispatchQueue.main : Self.readQueue).async {
            let start = CFAbsoluteTimeGetCurrent()
            let facts = WindowAXFacts.read(window: id, ofPID: pid)
            let elapsed = CFAbsoluteTimeGetCurrent() - start
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    Self.logBackgroundRead("window", site, elapsed: elapsed)
                    completion(facts.map { WindowInfo(axFacts: $0, app: app) })
                }
            }
        }
    }

    /// Reads off the main thread whether a window holds keyboard focus within its own app.
    /// It changes on every click, with nothing about the window list changing along with it, so
    /// it is asked each time. A panel that can never become key reads false at all times.
    /// `completion` runs on the main thread, always after this call has returned.
    func readIsFocusedInApp(_ window: WindowInfo, _ site: String, completion: @escaping (Bool) -> Void) {
        let box = WindowElementBox(element: window.axElement)
        (window.app.processIdentifier == OwnWindows.pid ? DispatchQueue.main : Self.readQueue).async {
            let start = CFAbsoluteTimeGetCurrent()
            let isFocused = WindowAXFacts.bool(of: box.element, kAXFocusedAttribute) ?? false
            let elapsed = CFAbsoluteTimeGetCurrent() - start
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    Self.logBackgroundRead("focusedInApp", site, elapsed: elapsed)
                    completion(isFocused)
                }
            }
        }
    }

    /// Reads a window's frame from its app off the main thread. `completion` runs on the main
    /// thread, always after this call has returned.
    func readFrame(of window: WindowInfo, _ site: String, completion: @escaping (WindowFrameAXRead) -> Void) {
        let box = WindowElementBox(element: window.axElement)
        (window.app.processIdentifier == OwnWindows.pid ? DispatchQueue.main : Self.readQueue).async {
            let start = CFAbsoluteTimeGetCurrent()
            let read = WindowFrameAXRead.read(box.element)
            let elapsed = CFAbsoluteTimeGetCurrent() - start
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    Self.logBackgroundRead("windowFrame", site, elapsed: elapsed)
                    completion(read)
                }
            }
        }
    }

    // MARK: - Read timings

    /// A read the main thread waited for, logged from 5 ms. These lines are what is left to move
    /// off the main thread.
    private static func logMainThreadRead(_ name: String, _ site: String, since start: CFAbsoluteTime) {
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        if PerfLog.enabled && elapsed >= 0.005 {
            PerfLog.logf("%@(%@): %.1fms", name, site, elapsed * 1000)
        }
    }

    /// A read made off the main thread, logged from 50 ms: nothing waited for it but its own
    /// caller, so only the slow ones say something (which app was slow, and when).
    private static func logBackgroundRead(_ name: String, _ site: String, elapsed: TimeInterval) {
        if PerfLog.enabled && elapsed >= 0.05 {
            PerfLog.logf("AX.background.%@(%@): %.1fms", name, site, elapsed * 1000)
        }
    }
}

// MARK: - Notification Names

extension Notification.Name {
    static let accessibilityPermissionGranted = Notification.Name("accessibilityPermissionGranted")
}
