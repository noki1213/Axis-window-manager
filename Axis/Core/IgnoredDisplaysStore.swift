//
//  IgnoredDisplaysStore.swift
//  Axis
//
//  The display names Axis ignores completely (Settings > Displays), saved in settings.json.
//  Displays whose localizedName matches an entry get no workspaces, tiling, border, or focus routing.
//

import AppKit
import Combine

/// A singleton that keeps the list of ignored display names and hands it to the tracking state.
final class IgnoredDisplaysStore: ObservableObject {
	static let shared = IgnoredDisplaysStore()

	/// Display names in the order they were added (trimmed, non-empty, deduplicated).
	@Published private(set) var names: [String]

	/// The display names as a set for fast lookup.
	var nameSet: Set<String> {
		Set(names)
	}

	static let settingsKey = "ignoredDisplays"
	private static let defaultNames: [String] = []

	private var settingsObserver: AnyCancellable?

	private init() {
		names = Self.savedNames()
		settingsObserver = SettingsStore.shared.externalChange.sink { [weak self] in
			guard let self else { return }
			let updated = Self.savedNames()
			guard updated != self.names else { return }
			self.names = updated
			self.applyToTracking()
		}
	}

	private static func savedNames() -> [String] {
		let raw = SettingsStore.shared.strings(settingsKey, default: defaultNames)
		return SettingsValue.normalizedStrings(raw)
	}

	// MARK: - Queries

	func isIgnored(_ screen: NSScreen) -> Bool {
		nameSet.contains(screen.localizedName)
	}

	func isIgnored(displayName: String) -> Bool {
		nameSet.contains(displayName)
	}

	/// Connected screens not on the ignored list.
	func managedScreens() -> [NSScreen] {
		let ignored = nameSet
		guard !ignored.isEmpty else { return NSScreen.screens }
		return NSScreen.screens.filter { !ignored.contains($0.localizedName) }
	}

	/// Whether a point in AppKit screen coordinates (bottom-left origin) lies on an ignored screen.
	func isPointOnIgnoredScreen(_ nsPoint: CGPoint) -> Bool {
		let ignored = nameSet
		guard !ignored.isEmpty else { return false }
		return NSScreen.screens.contains { ignored.contains($0.localizedName) && $0.frame.contains(nsPoint) }
	}

	/// Whether a frame in Accessibility coordinates (top-left origin) has its centre on an ignored screen.
	func isAXRectOnIgnoredScreen(_ axRect: CGRect) -> Bool {
		guard axRect.width > 0, axRect.height > 0 else { return false }
		let ignored = nameSet
		guard !ignored.isEmpty else { return false }
		let centerNS = ScreenFlip.point(CGPoint(x: axRect.midX, y: axRect.midY))
		return NSScreen.screens.contains { ignored.contains($0.localizedName) && $0.frame.contains(centerNS) }
	}

	// MARK: - Editing

	/// Adds a display name after trimming whitespace; ignores empty or duplicate entries.
	func add(_ name: String) {
		let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty, !names.contains(trimmed) else { return }
		names.append(trimmed)
		listChanged()
	}

	func remove(_ name: String) {
		guard names.contains(name) else { return }
		names.removeAll { $0 == name }
		listChanged()
	}

	private func listChanged() {
		SettingsStore.shared.set(Self.settingsKey, names)
		applyToTracking()
	}

	private func applyToTracking() {
		DispatchQueue.main.async { [weak self] in
			guard let self else { return }
			WorkspaceManager.shared.setIgnoredDisplays(self.nameSet)
		}
	}
}
