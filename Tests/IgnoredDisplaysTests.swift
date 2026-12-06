//
//  IgnoredDisplaysTests.swift
//  Axis core tests
//
//  Settings persistence and tracking/tiling behavior for ignoredDisplays.
//

import Foundation
import CoreGraphics

private func withTempDirectory(_ body: (URL) throws -> Void) throws {
	let base = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath()
	let directory = base.appendingPathComponent("axis-ignored-displays-\(UUID().uuidString)")
	try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
	defer { try? FileManager.default.removeItem(at: directory) }
	try body(directory)
}

let ignoredDisplaysTests: [TestCase] = settingsTests + trackingTests

// MARK: - Settings persistence

private let settingsTests: [TestCase] = [
	TestCase("normalizedStrings trims whitespace, drops empties and deduplicates in order") {
		let input = ["  Virtual Display  ", "", "   \n", "Side Monitor", "Virtual Display", "\tSide Monitor\n", "Third"]
		expectEqual(SettingsValue.normalizedStrings(input), ["Virtual Display", "Side Monitor", "Third"])
	},

	TestCase("settings.json defaults ignoredDisplays to empty when missing") {
		try withTempDirectory { dir in
			let file = dir.appendingPathComponent("settings.json")
			let store = SettingsStore(saveURL: file, watch: false)
			expectEqual(store.strings("ignoredDisplays", default: []), [])
			expectEqual(store.problems, [])
		}
	},

	TestCase("settings.json writes and reads ignoredDisplays while preserving unknown keys") {
		try withTempDirectory { dir in
			let file = dir.appendingPathComponent("settings.json")
			try Data("{\"customKey\": 42, \"windowGap\": 16}\n".utf8).write(to: file)

			let store = SettingsStore(saveURL: file, watch: false)
			expectEqual(store.strings("ignoredDisplays", default: []), [])

			store.set("ignoredDisplays", ["Virtual Display", "External"])
			let reloaded = SettingsStore(saveURL: file, watch: false)
			expectEqual(reloaded.strings("ignoredDisplays", default: []), ["Virtual Display", "External"])

			let data = try Data(contentsOf: file)
			let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
			expectEqual(json?["customKey"] as? Int, 42)
			expectEqual(json?["windowGap"] as? Int, 16)
			expectEqual(json?["ignoredDisplays"] as? [String], ["Virtual Display", "External"])
		}
	},

	TestCase("settings.json writes ignoredDisplays through a symlink and reloads external edits") {
		try withTempDirectory { dir in
			let target = dir.appendingPathComponent("dotfiles-settings.json")
			let link = dir.appendingPathComponent("settings.json")
			try Data("{\"ignoredDisplays\": [\"Virtual Display\"]}\n".utf8).write(to: target)
			try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: target.path)

			let store = SettingsStore(saveURL: link, watch: false)
			expectEqual(store.strings("ignoredDisplays", default: []), ["Virtual Display"])

			store.set("ignoredDisplays", ["Virtual Display", "Second Virtual"])
			// The symlink itself must still be a symlink, not replaced with a plain file.
			let dest = try FileManager.default.destinationOfSymbolicLink(atPath: link.path)
			expectEqual(dest, target.path)

			// External edit to target file is picked up on reload.
			try Data("{\"ignoredDisplays\": [\"  Other Display  \", \"\", \"Other Display\"]}\n".utf8).write(to: target)
			try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 10)], ofItemAtPath: target.path)
			expect(store.reloadIfChangedOnDisk(), "should reload changed file")
			let normalized = SettingsValue.normalizedStrings(store.strings("ignoredDisplays", default: []))
			expectEqual(normalized, ["Other Display"])
		}
	},

	TestCase("invalid ignoredDisplays value falls back to empty list") {
		let bad: [Any] = ["Virtual Display", [1, 2], true, 123]
		for value in bad {
			let checked = SettingsValue.strings(value, key: "ignoredDisplays", default: [])
			expectEqual(checked.value, [])
			expectEqual(checked.problem, "\"ignoredDisplays\": expected a list of strings. Using the default.")
		}
	},
]

// MARK: - Tracking and tiling behavior

private let trackingTests: [TestCase] = [
	TestCase("ignored virtual display gets no workspaces and window moved onto it is not pulled back or resized, then rejoins cleanly") {
		let mainDisplay = testDisplay("Main", x: 0, width: 1440, height: 900, primary: true, displayID: 1)
		let virtualDisplay = testDisplay("Virtual Display", x: 1440, width: 1920, height: 1080, primary: false, displayID: 2)

		var world = ScenarioWorld(displays: [mainDisplay])
		world.state.ignoredDisplays = ["Virtual Display"]
		world.addApp(pid: 100, bundleID: "com.test.app", name: "App")
		world.addWindow(id: 1, pid: 100, title: "Left", frame: CGRect(x: 100, y: 100, width: 600, height: 600))
		world.addWindow(id: 2, pid: 100, title: "Right", frame: CGRect(x: 800, y: 100, width: 600, height: 600))
		world.runPass()

		let ws1 = world.state.testActive("Main")
		world.expectColumns(ws1, [[1], [2]])

		// Connect ignored virtual display B.
		world.advanceTime(by: 0.5)
		world.displays = [mainDisplay, virtualDisplay]
		world.state.reconcileTopology(world.displays, now: world.currentTime)
		expectEqual(world.state.monitorOrder, [testKey("Main")])
		expectEqual(world.state.monitors[testKey("Virtual Display")], nil)
		expectEqual(world.state.ignoredConnectedDisplays.map(\.name), ["Virtual Display"])
		expectEqual(world.state.workspaces.count, 1)

		// Another tool moves window L (#1) onto virtual display B and resizes it there.
		let virtualFrame = CGRect(x: 1500, y: 100, width: 1000, height: 800)
		world.advanceTime(by: 0.5)
		world.updateWindow(id: 1, frame: virtualFrame)
		let planAfterMove = world.runPass(planOptions: PlanOptions(), executePlan: true)

		// L must NOT be pulled back or resized, and must be excluded from tracking and columns.
		expect(planAfterMove != nil, "plan should be produced")
		expect((planAfterMove?.actions ?? []).allSatisfy { $0.window != 1 }, "L must receive zero plan actions while on ignored display")
		expectEqual(world.windows[1]?.frame, virtualFrame)
		world.expectTracked(1, false)
		expect(!world.state.tombstones.contains(1), "L must not be tombstoned when moving to an ignored display")
		world.expectTracked(2, true)
		world.expectColumns(ws1, [[2]])

		// Resizing L again on virtual display B keeps it excluded with zero tug-of-war.
		let resizedVirtualFrame = CGRect(x: 1600, y: 150, width: 1200, height: 900)
		world.advanceTime(by: 0.5)
		world.updateWindow(id: 1, frame: resizedVirtualFrame)
		let planAfterResize = world.runPass(planOptions: PlanOptions(), executePlan: true)
		expect(planAfterResize != nil, "plan should be produced")
		expect((planAfterResize?.actions ?? []).allSatisfy { $0.window != 1 }, "L must receive zero writes after resize on ignored display")
		expectEqual(world.windows[1]?.frame, resizedVirtualFrame)
		world.expectTracked(1, false)

		// The external tool moves L back onto managed display A and removes virtual display B.
		world.advanceTime(by: 0.5)
		world.updateWindow(id: 1, frame: CGRect(x: 100, y: 100, width: 600, height: 600))
		world.displays = [mainDisplay]
		world.state.reconcileTopology(world.displays, now: world.currentTime)
		expectEqual(world.state.ignoredConnectedDisplays, [])

		world.advanceTime(by: 0.2)
		world.runPass()

		// L cleanly rejoins display A alongside R.
		world.expectTracked(1, true)
		world.expectTracked(2, true)
		expectEqual(world.state.records[1]?.workspace, ws1)
		expectEqual(world.state.records[2]?.workspace, ws1)
		expectEqual(Set(world.state.testColumns(ws1).flatMap { $0 }), [1, 2])
		expectInvariants(world.state)
	},

	TestCase("window created on an ignored display is excluded until moved to a managed display") {
		let mainDisplay = testDisplay("Main", x: 0, width: 1440, height: 900, primary: true, displayID: 1)
		let virtualDisplay = testDisplay("Virtual Display", x: 1440, width: 1920, height: 1080, primary: false, displayID: 2)

		var world = ScenarioWorld(displays: [mainDisplay])
		world.state.ignoredDisplays = ["Virtual Display"]
		world.displays = [mainDisplay, virtualDisplay]
		world.state.reconcileTopology(world.displays, now: world.currentTime)

		world.addApp(pid: 100, bundleID: "com.test.app", name: "App")
		let frameOnVirtual = CGRect(x: 1500, y: 100, width: 900, height: 700)
		world.addWindow(id: 10, pid: 100, title: "On Virtual", frame: frameOnVirtual)
		let plan1 = world.runPass(planOptions: PlanOptions(), executePlan: true)

		expect(plan1 != nil, "plan should be produced")
		expect((plan1?.actions ?? []).isEmpty, "no writes for window created on ignored display")
		world.expectTracked(10, false)
		expectEqual(world.windows[10]?.frame, frameOnVirtual)

		// Moving it onto the managed display admits and tiles it.
		world.advanceTime(by: 0.5)
		world.updateWindow(id: 10, frame: CGRect(x: 100, y: 100, width: 600, height: 600))
		world.runPass()
		world.expectTracked(10, true)
		expectEqual(world.state.records[10]?.placement, .tiled)
		expectInvariants(world.state)
	},

	TestCase("parked windows on managed display avoid spilling onto an adjacent ignored display") {
		let mainDisplay = testDisplay("Main", x: 0, width: 1440, height: 900, primary: true, displayID: 1)
		let virtualDisplay = testDisplay("Virtual Display", x: 1440, width: 1920, height: 1080, primary: false, displayID: 2)

		var world = ScenarioWorld(displays: [mainDisplay])
		world.state.ignoredDisplays = ["Virtual Display"]
		world.displays = [mainDisplay, virtualDisplay]
		world.state.reconcileTopology(world.displays, now: world.currentTime)

		world.addApp(pid: 100, bundleID: "com.test.app", name: "App")
		world.addWindow(id: 1, pid: 100, title: "Win1", frame: CGRect(x: 100, y: 100, width: 600, height: 600))
		world.runPass()

		// Switch to next workspace so window #1 parks. Because Virtual Display is to the right of Main,
		// window #1 must park at Main's bottom-left corner (x < 0) instead of spilling onto Virtual Display.
		world.advanceTime(by: 0.2)
		world.switchWorkspace(on: testKey("Main"), to: .next)
		let parkPlan = world.runPass(planOptions: PlanOptions(), executePlan: true)

		world.expectTracked(1, true)
		world.expectVisibility(1, .parked(.workspaceInactive))
		let parkAction = parkPlan?.actions.first { $0.window == 1 }
		if case .park(let origin) = parkAction?.kind {
			expect(origin.x < 0, "parked window should use bottom-left corner away from ignored display on right, got \(origin)")
			let parkedFrame = CGRect(origin: origin, size: CGSize(width: 600, height: 600))
			expect(!world.state.isOnIgnoredDisplay(parkedFrame), "parked window must not land on ignored display")
			world.updateWindow(id: 1, frame: parkedFrame)
		} else {
			fail("expected park action for window #1, got \(String(describing: parkAction))")
		}

		// Subsequent passes keep the parked window tracked and parked.
		world.advanceTime(by: 0.5)
		world.runPass()
		world.expectTracked(1, true)
		world.expectVisibility(1, .parked(.workspaceInactive))
		expectInvariants(world.state)
	},

	TestCase("adding a managed display to ignoredDisplays releases its windows without migrating workspaces") {
		let mainDisplay = testDisplay("Main", x: 0, width: 1440, height: 900, primary: true, displayID: 1)
		let secondDisplay = testDisplay("Second", x: 1440, width: 1440, height: 900, primary: false, displayID: 2)

		var world = ScenarioWorld(displays: [mainDisplay, secondDisplay])
		world.addApp(pid: 100, bundleID: "com.test.app", name: "App")
		world.addWindow(id: 1, pid: 100, title: "On Main", frame: CGRect(x: 100, y: 100, width: 600, height: 600))
		world.addWindow(id: 2, pid: 100, title: "On Second", frame: CGRect(x: 1600, y: 100, width: 600, height: 600))
		world.runPass()

		world.expectTracked(1, true)
		world.expectTracked(2, true)
		expectEqual(world.state.monitorOrder.count, 2)

		// Add "Second" to ignoredDisplays while it is connected.
		world.advanceTime(by: 0.5)
		world.state.setIgnoredDisplays(["Second"], displays: [mainDisplay, secondDisplay], now: world.currentTime)
		expectInvariants(world.state)

		expectEqual(world.state.monitorOrder, [testKey("Main")])
		expectEqual(world.state.monitors[testKey("Second")], nil)
		expectEqual(world.state.memory[testKey("Second")], nil)
		expectEqual(world.state.testRow("Main").count, 1)
		world.expectTracked(1, true)
		world.expectTracked(2, false)
		expect(!world.state.tombstones.contains(2), "released window must not be tombstoned")
	},

	TestCase("persistence restore skips windows currently on an ignored display") {
		let mainDisplay = testDisplay("Main", x: 0, width: 1440, height: 900, primary: true, displayID: 1)
		let virtualDisplay = testDisplay("Virtual Display", x: 1440, width: 1920, height: 1080, primary: false, displayID: 2)

		var state = testState([mainDisplay])
		let ws = state.testActive("Main")
		let app = AppFacts(pid: 100, bundleID: "com.test.app", name: "App")
		state.admit(WindowFacts(id: 1, pid: 100, title: "Left", frame: CGRect(x: 100, y: 100, width: 600, height: 600)), app: app, source: .startup, now: 1)
		state.admit(WindowFacts(id: 2, pid: 100, title: "Right", frame: CGRect(x: 800, y: 100, width: 600, height: 600)), app: app, source: .startup, now: 1)
		let saved = state.snapshot()

		// Fresh launch with Virtual Display ignored and window #1 currently sitting on Virtual Display.
		var fresh = TrackingState(ignoredDisplays: ["Virtual Display"])
		fresh.reconcileTopology([mainDisplay, virtualDisplay], now: 10)
		fresh.applyPersistence(saved, windows: [
			WindowFacts(id: 1, pid: 100, title: "Left", frame: CGRect(x: 1500, y: 100, width: 900, height: 700)),
			WindowFacts(id: 2, pid: 100, title: "Right", frame: CGRect(x: 800, y: 100, width: 600, height: 600)),
		], apps: [app], now: 10)
		fresh.normalize(now: 10)

		expectEqual(fresh.isTracked(1), false)
		expectEqual(fresh.isTracked(2), true)
		expectEqual(fresh.records[2]?.workspace, ws)
		expectInvariants(fresh)
	},

	// MARK: - Review regression tests

	TestCase("activatedAppAction stays put when focused window is on an ignored display instead of falling back") {
		let mainDisplay = testDisplay("Main", x: 0, width: 1440, height: 900, primary: true, displayID: 1)
		let virtualDisplay = testDisplay("Virtual Display", x: 1440, width: 1920, height: 1080, primary: false, displayID: 2)

		var world = ScenarioWorld(displays: [mainDisplay])
		world.state.ignoredDisplays = ["Virtual Display"]
		world.displays = [mainDisplay, virtualDisplay]
		world.state.reconcileTopology(world.displays, now: world.currentTime)

		// App 100 has window #1 in an inactive workspace on Main, and window #2 on Virtual Display (untracked).
		world.addApp(pid: 100, bundleID: "com.test.app", name: "App")
		world.addWindow(id: 1, pid: 100, title: "MainWin", frame: CGRect(x: 100, y: 100, width: 600, height: 600))
		world.addWindow(id: 2, pid: 100, title: "VirtualWin", frame: CGRect(x: 1500, y: 100, width: 900, height: 700))
		world.runPass()
		world.switchWorkspace(on: testKey("Main"), to: .next)

		world.expectTracked(1, true)
		world.expectTracked(2, false)

		// Focused window #2 sits on the ignored display -> must stay put, NOT fall back to #1.
		let onIgnored = FocusRules.activatedAppAction(
			focused: 2,
			focusedFrame: CGRect(x: 1500, y: 100, width: 900, height: 700),
			in: world.state
		)
		expectEqual(onIgnored, .stay)

		// Focused window #1 is tracked in a workspace -> follow #1.
		let onManaged = FocusRules.activatedAppAction(
			focused: 1,
			focusedFrame: CGRect(x: 100, y: 100, width: 600, height: 600),
			in: world.state
		)
		expectEqual(onManaged, .follow(1))

		// Untracked window on a managed display (or nil focused) -> fall back to first window.
		let fallback = FocusRules.activatedAppAction(
			focused: 99,
			focusedFrame: CGRect(x: 200, y: 200, width: 400, height: 400),
			in: world.state
		)
		expectEqual(fallback, .fallbackToFirstWindow)
	},

	TestCase("ignoring all connected displays restores parked windows and clears monitors and workspaces") {
		let mainDisplay = testDisplay("Main", x: 0, width: 1440, height: 900, primary: true, displayID: 1)

		var world = ScenarioWorld(displays: [mainDisplay])
		world.addApp(pid: 100, bundleID: "com.test.app", name: "App")
		world.addWindow(id: 1, pid: 100, title: "Parked", frame: CGRect(x: 100, y: 100, width: 600, height: 600))
		world.runPass(planOptions: PlanOptions(), executePlan: true)

		// Switch to an empty workspace so window #1 is parked off-screen.
		world.advanceTime(by: 0.2)
		world.switchWorkspace(on: testKey("Main"), to: .next)
		world.runPass(planOptions: PlanOptions(), executePlan: true)
		world.expectVisibility(1, .parked(.workspaceInactive))

		// Unpark plan before releasing the only display must restore window #1 to a visible frame on Main.
		let restore = world.state.unparkPlan(forMonitors: [testKey("Main")])
		let restoreAction = restore.actions.first { $0.window == 1 }
		if case .setFrame(let target) = restoreAction?.kind {
			expect(mainDisplay.visibleFrame.contains(CGPoint(x: target.midX, y: target.midY)),
				"unpark target must be visible on Main, got \(target)")
		} else {
			fail("expected setFrame restore action for parked window #1, got \(String(describing: restoreAction))")
		}

		// Reconciling when every connected display is ignored clears monitors, workspaces, and records.
		let change = world.state.setIgnoredDisplays(["Main"], displays: [mainDisplay], now: world.currentTime)
		expectEqual(change.ignored, false)
		expectEqual(change.removed, [testKey("Main")])
		expectEqual(world.state.monitors, [:])
		expectEqual(world.state.monitorOrder, [])
		expectEqual(world.state.workspaces, [:])
		expectEqual(world.state.records, [:])
		expectEqual(world.state.ignoredConnectedDisplays.map(\.name), ["Main"])
		expectInvariants(world.state)

		// Empty raw display list is still ignored as degenerate.
		let degenerate = world.state.reconcileTopology([], now: world.currentTime + 1)
		expectEqual(degenerate.ignored, true)
	},

	TestCase("syncIgnoredConnectedDisplays and planner guard prevent snap-back before topology reconcile and during missionControl") {
		let mainDisplay = testDisplay("Main", x: 0, width: 1440, height: 900, primary: true, displayID: 1)
		let virtualDisplay = testDisplay("Virtual Display", x: 1440, width: 1920, height: 1080, primary: false, displayID: 2)

		var world = ScenarioWorld(displays: [mainDisplay])
		world.state.ignoredDisplays = ["Virtual Display"]
		world.addApp(pid: 100, bundleID: "com.test.app", name: "App")
		world.addWindow(id: 1, pid: 100, title: "Left", frame: CGRect(x: 100, y: 100, width: 600, height: 600))
		world.addWindow(id: 2, pid: 100, title: "Right", frame: CGRect(x: 800, y: 100, width: 600, height: 600))
		world.runPass(planOptions: PlanOptions(), executePlan: true)

		// Case A: Virtual display appears and window #1 moves onto it before reconcileTopology runs.
		// Refreshing ignored display bounds from live displays prevents any snap-back.
		let virtualFrame = CGRect(x: 1500, y: 100, width: 1000, height: 800)
		world.advanceTime(by: 0.1)
		world.state.syncIgnoredConnectedDisplays([mainDisplay, virtualDisplay])
		world.updateWindow(id: 1, frame: virtualFrame)
		let planA = world.runPass(planOptions: PlanOptions(), executePlan: true)
		expect((planA?.actions ?? []).allSatisfy { $0.window != 1 }, "window #1 must not snap back before topology reconcile")
		world.expectTracked(1, false)

		// Case B: While barrier == [.missionControl], ingest does not retire window #2, yet a command
		// still runs plan(isCommand: true). Planner must not write a frame to window #2 once its live
		// frame sits on the ignored display.
		world.advanceTime(by: 0.1)
		world.setBarrier(.missionControl, active: true)
		world.updateWindow(id: 2, frame: CGRect(x: 1600, y: 120, width: 900, height: 700))
		let snapshot = ServerSnapshot(Array(world.serverWindows.values), takenAt: world.currentTime)
		let cmdPlan = world.state.plan(snapshot: snapshot, options: PlanOptions(isCommand: true), now: world.currentTime)
		expect(cmdPlan.actions.allSatisfy { $0.window != 2 }, "command plan during missionControl must not write to window on ignored display")
		expectInvariants(world.state)
	},

	TestCase("already-parked window overlapping a newly connected ignored display relocates to another corner") {
		let mainDisplay = testDisplay("Main", x: 0, width: 1440, height: 900, primary: true, displayID: 1)
		// Virtual display to the right of Main, tall enough to overlap Main's bottom-right park corner.
		let virtualDisplay = testDisplay("Virtual Display", x: 1440, y: 0, width: 1920, height: 1400, primary: false, displayID: 2)

		var world = ScenarioWorld(displays: [mainDisplay])
		world.state.ignoredDisplays = ["Virtual Display"]
		world.addApp(pid: 100, bundleID: "com.test.app", name: "App")
		world.addWindow(id: 1, pid: 100, title: "Win1", frame: CGRect(x: 100, y: 100, width: 600, height: 300))
		world.runPass(planOptions: PlanOptions(), executePlan: true)

		// Park window #1 while only Main is connected -> parks at bottom-right (x = 1439, y = 899).
		world.advanceTime(by: 0.2)
		world.switchWorkspace(on: testKey("Main"), to: .next)
		let initialPark = world.runPass(planOptions: PlanOptions(), executePlan: true)
		guard case .park(let initialOrigin) = initialPark?.actions.first(where: { $0.window == 1 })?.kind else {
			return fail("expected initial park at bottom-right")
		}
		expect(initialOrigin.x > 1400, "initial park should be at Main's bottom-right, got \(initialOrigin)")
		world.updateWindow(id: 1, frame: CGRect(origin: initialOrigin, size: CGSize(width: 600, height: 300)))

		// Connect Virtual Display to the right of Main. Window #1 is now visible on Virtual Display.
		world.advanceTime(by: 0.5)
		world.displays = [mainDisplay, virtualDisplay]
		world.state.reconcileTopology(world.displays, now: world.currentTime)
		let relocatePlan = world.runPass(planOptions: PlanOptions(), executePlan: true)

		// Window #1 must remain tracked and be relocated to Main's bottom-left corner (x < 0).
		world.expectTracked(1, true)
		world.expectVisibility(1, .parked(.workspaceInactive))
		if case .park(let newOrigin) = relocatePlan?.actions.first(where: { $0.window == 1 })?.kind {
			expect(newOrigin.x < 0, "already-parked window must relocate to bottom-left away from ignored display, got \(newOrigin)")
		} else {
			fail("expected park relocation action for window #1, got \(String(describing: relocatePlan?.actions))")
		}
		expectInvariants(world.state)
	},
]
