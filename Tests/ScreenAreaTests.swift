//
//  ScreenAreaTests.swift
//  Axis core tests
//
//  The area of a screen that windows may fill, given the Dock's setting.
//

import Foundation
import CoreGraphics

/// A 1710 x 1112 pt screen with a 38 pt menu bar, in top-left coordinates.
private let screen = CGRect(x: 0, y: 0, width: 1710, height: 1112)
private let belowMenuBar = CGRect(x: 0, y: 38, width: 1710, height: 1074)

let screenAreaTests: [TestCase] = [
	TestCase("a Dock that stays on screen keeps the room the visible frame leaves for it") {
		let withDock = CGRect(x: 0, y: 38, width: 1710, height: 978)
		expectEqual(ScreenArea.usable(frame: screen, visibleFrame: withDock, dockHidesItself: false), withDock, accuracy: 0.001, "area")
	},
	TestCase("a Dock that hides itself takes no room when the visible frame still leaves its strip at the bottom") {
		let stale = CGRect(x: 0, y: 38, width: 1710, height: 978)
		expectEqual(ScreenArea.usable(frame: screen, visibleFrame: stale, dockHidesItself: true), belowMenuBar, accuracy: 0.001, "area")
	},
	TestCase("a Dock that hides itself takes no room at the left or right edge either") {
		let left = CGRect(x: 96, y: 38, width: 1614, height: 1074)
		let right = CGRect(x: 0, y: 38, width: 1614, height: 1074)
		expectEqual(ScreenArea.usable(frame: screen, visibleFrame: left, dockHidesItself: true), belowMenuBar, accuracy: 0.001, "left")
		expectEqual(ScreenArea.usable(frame: screen, visibleFrame: right, dockHidesItself: true), belowMenuBar, accuracy: 0.001, "right")
	},
	TestCase("a visible frame without a Dock strip is unchanged") {
		expectEqual(ScreenArea.usable(frame: screen, visibleFrame: belowMenuBar, dockHidesItself: true), belowMenuBar, accuracy: 0.001, "area")
	},
	TestCase("a screen without a menu bar is filled whole") {
		// A second display below the primary one, its Dock strip still reported.
		let second = CGRect(x: 0, y: 1112, width: 1920, height: 1080)
		let stale = CGRect(x: 0, y: 1112, width: 1920, height: 984)
		expectEqual(ScreenArea.usable(frame: second, visibleFrame: stale, dockHidesItself: true), second, accuracy: 0.001, "area")
	},
	TestCase("a degenerate visible frame is passed on as it is") {
		let empty = CGRect(x: 0, y: 0, width: 0, height: 0)
		expectEqual(ScreenArea.usable(frame: screen, visibleFrame: empty, dockHidesItself: true), empty, accuracy: 0.001, "empty")
		let outside = CGRect(x: 0, y: 2000, width: 1710, height: 500)
		expectEqual(ScreenArea.usable(frame: screen, visibleFrame: outside, dockHidesItself: true), outside, accuracy: 0.001, "outside")
	},
]
