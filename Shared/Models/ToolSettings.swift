import Foundation

/// The per-tool switches in Settings.
///
/// Every tool starts on, except the ones a service lists in `toolsOffByDefault`,
/// which start off until the person turns them on.
/// The switches apply on top of the service's "Allow tools that make changes" setting (see `ServiceWrites`).
enum ToolSettings {
    /// The tools that the person turned off.
    static let disabledKey = "disabledTools"
    /// The tools that start off and that the person turned on.
    static let turnedOnKey = "toolsTurnedOn"

    /// The tools that are off: the ones turned off, and the ones that start off and weren't turned on.
    static func disabledTools(stored: Set<String>, offByDefault: Set<String>, turnedOn: Set<String>) -> Set<String> {
        stored.union(offByDefault.subtracting(turnedOn))
    }

    /// What to store for a set of tools that are off.
    static func storage(
        forDisabled disabled: Set<String>,
        offByDefault: Set<String>
    ) -> (stored: Set<String>, turnedOn: Set<String>) {
        (disabled, offByDefault.subtracting(disabled))
    }

    static func load(offByDefault: Set<String>, defaults: UserDefaults = .standard) -> Set<String> {
        let stored = defaults.data(forKey: disabledKey).flatMap {
            try? JSONDecoder().decode(Set<String>.self, from: $0)
        }
        let turnedOn = Set(defaults.stringArray(forKey: turnedOnKey) ?? [])
        return disabledTools(stored: stored ?? [], offByDefault: offByDefault, turnedOn: turnedOn)
    }

    static func save(_ disabled: Set<String>, offByDefault: Set<String>, defaults: UserDefaults = .standard) {
        let storage = storage(forDisabled: disabled, offByDefault: offByDefault)
        defaults.set(try? JSONEncoder().encode(storage.stored), forKey: disabledKey)
        // Keep the tools of services that aren't loaded now.
        let kept = Set(defaults.stringArray(forKey: turnedOnKey) ?? []).subtracting(offByDefault)
        defaults.set(Array(kept.union(storage.turnedOn)).sorted(), forKey: turnedOnKey)
    }

    /// Throws unless a client may use a service's write tool now.
    /// A tool checks again right before it changes anything,
    /// in case the person turned it off while the call was under way.
    static func checkWrite(_ tool: String, of service: any Service, defaults: UserDefaults = .standard) throws {
        guard service.areWritesEnabled(defaults: defaults) else { throw WritesDisabledError(tool: tool) }
        guard !load(offByDefault: service.toolsOffByDefault, defaults: defaults).contains(tool) else {
            throw ToolOffError(tool: tool)
        }
    }
}

/// A tool was called while its own switch in Settings is off.
struct ToolOffError: LocalizedError, CustomStringConvertible, Equatable {
    let tool: String

    var description: String {
        "\(tool) is turned off in iMCP's settings, so nothing was changed. Ask the person to turn it on in the service's settings if they want this."
    }

    var errorDescription: String? { description }
}
