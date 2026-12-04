//
//  ScreenArea.swift
//  Axis
//
//  The part of a screen that windows may fill.
//

import Foundation
import CoreGraphics

nonisolated enum ScreenArea {
	/// The area windows may fill on a screen, from the screen's frame and the visible frame the
	/// system reports for it (both top-left based).
	///
	/// A Dock that hides itself takes no room, yet the reported visible frame can keep the Dock's
	/// strip for minutes: the Dock stays on screen while Mission Control is open, and a visible
	/// frame read then is not always refreshed once it hides again. With such a Dock only the top
	/// edge (the menu bar) comes from the visible frame and the other three from the screen frame.
	static func usable(frame: CGRect, visibleFrame: CGRect, dockHidesItself: Bool) -> CGRect {
		guard dockHidesItself, frame.width > 1, frame.height > 1,
			visibleFrame.width > 1, visibleFrame.height > 1,
			visibleFrame.minY >= frame.minY, visibleFrame.minY < frame.maxY
		else { return visibleFrame }
		return CGRect(x: frame.minX, y: visibleFrame.minY, width: frame.width, height: frame.maxY - visibleFrame.minY)
	}
}
