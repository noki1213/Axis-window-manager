//
//  WorkspacePeekManager.swift
//  Axis
//
//  Created on 2026/08/05.
//

import AppKit
import SwiftUI

/// The class that manages the neighboring-workspace peek
/// Holding Ctrl+Option (modifier keys alone), while there's a focused window,
/// Displays two cards side by side at the center of the monitor, representing the neighboring workspaces to the left and right.
/// Dismiss it immediately when the modifier keys are released or another key is pressed.
class WorkspacePeekManager {
	static let shared = WorkspacePeekManager()

	/// The delay before it's shown. Adjusted to taste, so only this needs to change.
	/// Since Ctrl+Option is the prefix for every shortcut, if it's too short, within the same space
	/// The peek preview would show up every time, even for a plain focus move.
	/// Set longer than the interval for typing a normal shortcut, so it's deliberately treated as being held down
	/// Set up to only appear when that happens
	static let showDelay: TimeInterval = 0.4

	/// Whether exactly Ctrl+Option is currently held
	private var isModifierHeld = false

	/// Whether to stop showing the peek preview for the rest of this key-hold
	/// Used so that once a shortcut has been used, it isn't shown again until the modifier key is released
	private var isSuppressedUntilRelease = false

	/// The delayed task waiting to show it
	private var pendingShowWorkItem: DispatchWorkItem?

	/// The currently displayed overlay window
	private var overlayWindow: WorkspacePeekOverlayWindow?

	/// The display content gathered in advance at the moment the modifier key was pressed
	/// Since scanning windows at the moment of display makes it feel slow to appear,
	/// Gather it right after the press, so only drawing remains after the delay
	private var preparedContent: PeekContent?

	private init() {}

	// MARK: - Display content

	/// Info for a single window shown in the peek preview (same content as a window palette card)
	struct PeekItem {
		let icon: NSImage?
		let appName: String
		let windowTitle: String
	}

	/// The content shown in the peek preview
	private struct PeekContent {
		let screen: NSScreen
		let leftWorkspace: Int
		let leftItems: [PeekItem]
		let rightWorkspace: Int
		let rightItems: [PeekItem]

		/// There's no point showing it if both sides are empty
		var isEmpty: Bool {
			return leftItems.isEmpty && rightItems.isEmpty
		}
	}

	/// Whether the peek believes Ctrl+Option is held or a card is on screen. Read-only; lets a
	/// periodic resync skip all work while idle.
	var needsModifierResync: Bool {
		return isModifierHeld || (overlayWindow?.isVisible ?? false)
	}

	// MARK: - Input from flagsChanged

	/// Called from a flagsChanged event. Passes whether exactly Ctrl+Option is held
	/// - Parameter isExactlyCtrlOption: whether exactly Ctrl+Option is held (no other modifier keys)
	func handleModifiersChanged(isExactlyCtrlOption: Bool) {
		if isExactlyCtrlOption {
			// Do nothing if it's already recognized as being held down
			guard !isModifierHeld else { return }
			isModifierHeld = true
			isSuppressedUntilRelease = false
			prepareContent()
			scheduleShow()
		} else {
			isModifierHeld = false
			isSuppressedUntilRelease = false
			cancelPendingShow()
			preparedContent = nil
			hide()
		}
	}

	/// Called when a normal key input (i.e. a shortcut operation) occurs
	/// Cancel the scheduled peek preview, and dismiss it immediately if it's currently showing.
	/// Furthermore, don't show it again until the modifier key is released.
	/// With a usage pattern of holding down the modifier key (for example a layer key on a programmable keyboard) while continuing to operate,
	/// Because the peek preview popping up every time your hand pauses gets in the way
	func cancelDueToKeyPress() {
		cancelPendingShow()
		hide()
		isSuppressedUntilRelease = true
	}

	// MARK: - Display control

	private func scheduleShow() {
		cancelPendingShow()

		let workItem = DispatchWorkItem { [weak self] in
			self?.show()
		}
		pendingShowWorkItem = workItem
		DispatchQueue.main.asyncAfter(deadline: .now() + Self.showDelay, execute: workItem)
	}

	private func cancelPendingShow() {
		pendingShowWorkItem?.cancel()
		pendingShowWorkItem = nil
	}

	/// Gather and cache the display content: the neighboring workspaces' windows as the tracking
	/// state lists them
	private func prepareContent() {
		guard let screen = targetScreen(), let monitor = WorkspaceManager.shared.monitorKey(for: screen) else {
			preparedContent = nil
			return
		}

		let state = TrackingCoordinator.shared.state
		let currentWS = WorkspaceManager.shared.currentWorkspace(on: screen)
		let leftWS = currentWS - 1
		let rightWS = currentWS + 1

		preparedContent = PeekContent(
			screen: screen,
			leftWorkspace: leftWS,
			leftItems: peekItems(in: state.workspace(number: leftWS, on: monitor), state: state),
			rightWorkspace: rightWS,
			rightItems: peekItems(in: state.workspace(number: rightWS, on: monitor), state: state)
		)
	}

	/// Show the gathered content centered on the monitor
	private func show() {
		// Do nothing if the modifier key was released before it got shown (a just-in-case double check)
		guard isModifierHeld else { return }

		// Don't show it if a shortcut was used even once during this key-hold
		guard !isSuppressedUntilRelease else { return }

		// Don't show it while another overlay, like the window palette or gap mode, is up, since they'd overlap.
		// Ctrl+Option stays held down even after opening the palette, so without this check
		// After 400ms the peek preview ends up overlapping the palette
		guard HotkeyManager.shared.currentMode == .normal else { return }

		guard let content = preparedContent, !content.isEmpty else { return }

		if overlayWindow == nil {
			overlayWindow = WorkspacePeekOverlayWindow()
		}
		overlayWindow?.show(
			on: content.screen,
			leftWorkspace: content.leftWorkspace,
			leftItems: content.leftItems,
			rightWorkspace: content.rightWorkspace,
			rightItems: content.rightItems
		)
	}

	/// Decide which monitor to show the peek preview on
	/// Shown, as a rule, on the monitor the focused window is on.
	/// The empty monitor the cursor was moved to (TilingEngine.cursorMonitor) can keep lingering, and
	/// Since preferring it as-is would make it show up on a different monitor,
	/// Only use it when the mouse is actually on that monitor right now
	private func targetScreen() -> NSScreen? {
		if let cursorScreen = TilingEngine.shared.cursorScreen,
		   !IgnoredDisplaysStore.shared.isIgnored(cursorScreen) {
			let mouseLocation = NSEvent.mouseLocation
			if cursorScreen.frame.contains(mouseLocation) {
				return cursorScreen
			}
		}
		return WorkspaceManager.shared.focusedScreen()
	}

	/// Hide the overlay
	private func hide() {
		overlayWindow?.hide()
	}

	// MARK: - Fetching display items

	/// Return the windows of the given workspace, one at a time, in tiling order
	/// Emit one entry per window, so it's clear how many windows are next to it
	/// (If the same app has multiple windows open, the same icon appears that many times)
	private func peekItems(in workspace: WorkspaceID?, state: TrackingState) -> [PeekItem] {
		guard let workspace else { return [] }
		return state.orderedWindows(workspace).compactMap { windowID in
			guard let record = state.record(windowID) else { return nil }
			let app = TrackingCoordinator.shared.runningApp(record.pid)
			return PeekItem(
				icon: app?.icon,
				appName: app?.localizedName ?? record.appName,
				windowTitle: record.title
			)
		}
	}
}

// MARK: - WorkspacePeekOverlayWindow

/// The overlay window responsible for the peek display
/// To never steal focus, it ignores mouse events and never becomes the key window
private class WorkspacePeekOverlayWindow: NSWindow {

	private let peekView = WorkspacePeekView()

	init() {
		super.init(
			contentRect: .zero,
			styleMask: .borderless,
			backing: .buffered,
			defer: false
		)

		self.isOpaque = false
		self.backgroundColor = .clear
		self.level = .floating
		self.ignoresMouseEvents = true
		self.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
		self.hasShadow = false

		self.contentView = peekView
	}

	/// Doesn't become the key window (doesn't steal focus)
	override var canBecomeKey: Bool { return false }
	override var canBecomeMain: Bool { return false }

	/// AppKit asks the window for these two values when it decides how to draw glass; answering
	/// the same in every focus state keeps the glass dense instead of washing out.
	@objc func hasKeyAppearance() -> Bool { true }
	@objc func hasMainAppearance() -> Bool { true }

	/// Show the peek preview centered on the given monitor (with an appearance animation)
	func show(on screen: NSScreen, leftWorkspace: Int, leftItems: [WorkspacePeekManager.PeekItem], rightWorkspace: Int, rightItems: [WorkspacePeekManager.PeekItem]) {
		self.setFrame(screen.frame, display: true)
		peekView.update(
			leftWorkspace: leftWorkspace,
			leftItems: leftItems,
			rightWorkspace: rightWorkspace,
			rightItems: rightItems,
			screenSize: screen.frame.size
		)

		PopupAppearance.show(self, blurring: peekView.contentViews) { [weak self] in
			self?.orderFront(nil)
		}
	}

	/// Hide the overlay (dismiss it immediately, without animation)
	func hide() {
		PopupAppearance.hide(self)
	}
}

// MARK: - WorkspacePeekView

/// A view that draws the two left/right cards at the center of the screen
private class WorkspacePeekView: NSView {

	// MARK: Layout constants

	/// The spacing between individual window cards
	private static let itemSpacing: CGFloat = 8
	/// The padding inside the panel
	private static let cardPadding: CGFloat = 14
	/// The spacing between the label and the card row
	private static let labelGap: CGFloat = 10
	/// The label's height
	private static let labelHeight: CGFloat = 16
	/// The panel's minimum width
	private static let cardMinWidth: CGFloat = 132
	/// The gap between the left and right panels (this space indicates the left/right direction)
	private static let centerGap: CGFloat = 72
	/// The minimum margin to leave at the screen's left and right edges
	private static let screenMargin: CGFloat = 24

	// MARK: Color scheme

	/// Label text
	private static let labelColor = NSPalette.secondaryText
	/// The direction arrow
	private static let arrowColor = NSPalette.cyan

	private var leftCard: NSView?
	private var rightCard: NSView?

	/// The views holding each card's label and windows, which blur in while the glass behind stays unfiltered
	private(set) var contentViews: [NSView] = []

	/// Update the display content and reposition it
	func update(leftWorkspace: Int, leftItems: [WorkspacePeekManager.PeekItem], rightWorkspace: Int, rightItems: [WorkspacePeekManager.PeekItem], screenSize: CGSize) {
		subviews.forEach { $0.removeFromSuperview() }
		leftCard = nil
		rightCard = nil
		contentViews = []

		// The width available on one side (half the screen, minus the center gap and the screen-edge margin)
		let availableWidth = screenSize.width / 2 - Self.centerGap / 2 - Self.screenMargin

		if !leftItems.isEmpty {
			let card = Self.makeCard(workspace: leftWorkspace, items: leftItems, isLeft: true, maxWidth: availableWidth)
			addSubview(card)
			leftCard = card
			contentViews.append(card.subviews[1])
		}
		if !rightItems.isEmpty {
			let card = Self.makeCard(workspace: rightWorkspace, items: rightItems, isLeft: false, maxWidth: availableWidth)
			addSubview(card)
			rightCard = card
			contentViews.append(card.subviews[1])
		}

		layoutCards(screenSize: screenSize)
	}

	/// Build the panel for a single workspace
	/// Lay out cards inside identical to the window palette's (icon + app name + window title), side by side
	/// - Parameters:
	///   - workspace: the workspace number (shown in the label)
	///   - items: the windows to lay out (in tiling order)
	///   - isLeft: true for the panel on the left (changes the arrow direction and alignment)
	///   - maxWidth: the max width available to this panel. Cards beyond it aren't laid out
	private static func makeCard(workspace: Int, items: [WorkspacePeekManager.PeekItem], isLeft: Bool, maxWidth: CGFloat) -> NSView {
		let itemWidth = WindowPaletteItemView.cardWidth
		let itemHeight = WindowPaletteItemView.cardHeight(forTitles: items.map(\.windowTitle))

		// Lay out only as many as fit within the width (drop whatever doesn't fit)
		let usableWidth = max(itemWidth, maxWidth - cardPadding * 2)
		let maxCount = max(1, Int((usableWidth + itemSpacing) / (itemWidth + itemSpacing)))
		let shownItems = Array(items.prefix(maxCount))

		let count = shownItems.count
		let itemsWidth = CGFloat(count) * itemWidth + CGFloat(max(0, count - 1)) * itemSpacing
		let width = max(cardMinWidth, itemsWidth + cardPadding * 2)
		let height = cardPadding * 2 + labelHeight + labelGap + itemHeight

		let card = NSView(frame: CGRect(x: 0, y: 0, width: width, height: height))
		PopupAppearance.styleGlassBackground(card)
		let glass = NSHostingView(
			rootView: GlassBackground(shape: RoundedRectangle(cornerRadius: PopupAppearance.cornerRadius, style: .continuous))
		)
		glass.sizingOptions = []
		glass.frame = card.bounds
		glass.autoresizingMask = [.width, .height]
		card.addSubview(glass)

		// Everything but the glass lives in one container so the appear blur can skip the glass
		let content = NSView(frame: card.bounds)
		content.autoresizingMask = [.width, .height]
		card.addSubview(content)

		// Label (left reads "‹ Space N", right reads "Space N ›").
		// If some cards didn't fit, append "+N" at the end
		let hiddenCount = items.count - count
		let label = NSTextField(labelWithAttributedString: makeLabelText(workspace: workspace, isLeft: isLeft, hiddenCount: hiddenCount))
		label.frame = CGRect(
			x: cardPadding,
			y: height - cardPadding - labelHeight,
			width: width - cardPadding * 2,
			height: labelHeight
		)
		label.alignment = isLeft ? .left : .right
		content.addSubview(label)

		// The row of window cards (centered within the panel)
		let itemsStartX = (width - itemsWidth) / 2
		for (index, item) in shownItems.enumerated() {
			let x = itemsStartX + CGFloat(index) * (itemWidth + itemSpacing)
			let itemView = WindowPaletteItemView(frame: CGRect(x: x, y: cardPadding, width: itemWidth, height: itemHeight))
			itemView.configure(icon: item.icon, appName: item.appName, windowTitle: item.windowTitle)
			content.addSubview(itemView)
		}

		return card
	}

	/// Build the label's decorated string. Color just the arrow cyan to make the direction stand out
	/// - Parameter hiddenCount: the number of windows that didn't fit and weren't laid out (nothing is appended if 0)
	private static func makeLabelText(workspace: Int, isLeft: Bool, hiddenCount: Int) -> NSAttributedString {
		let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
		let arrowFont = NSFont.systemFont(ofSize: 13, weight: .bold)

		let result = NSMutableAttributedString()
		let arrow = NSAttributedString(
			string: isLeft ? "\u{2039}  " : "  \u{203A}",
			attributes: [.font: arrowFont, .foregroundColor: arrowColor]
		)
		var nameText = "Space \(workspace)"
		if hiddenCount > 0 {
			nameText += "  +\(hiddenCount)"
		}
		let name = NSAttributedString(
			string: nameText,
			attributes: [.font: font, .foregroundColor: labelColor]
		)

		if isLeft {
			result.append(arrow)
			result.append(name)
		} else {
			result.append(name)
			result.append(arrow)
		}
		return result
	}

	/// Place the two cards at the center of the screen, spaced apart on either side
	/// Even when only one side exists, show it at that side's fixed position so the direction is still readable
	private func layoutCards(screenSize: CGSize) {
		let centerX = screenSize.width / 2
		let centerY = screenSize.height / 2

		if let card = leftCard {
			var frame = card.frame
			frame.origin = CGPoint(
				x: centerX - Self.centerGap / 2 - frame.width,
				y: centerY - frame.height / 2
			)
			card.frame = frame
		}
		if let card = rightCard {
			var frame = card.frame
			frame.origin = CGPoint(
				x: centerX + Self.centerGap / 2,
				y: centerY - frame.height / 2
			)
			card.frame = frame
		}
	}
}
