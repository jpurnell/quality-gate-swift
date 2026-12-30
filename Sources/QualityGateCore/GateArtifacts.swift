/// The names the gate writes under a project's `.build`.
///
/// A gate run over many projects writes into every one of them, so a file here says the project
/// was looked at, not that anyone is working on it. `quality-gate clean sweep` dates a build by
/// everything except these. Each writer takes its name from here, so the two cannot drift.
///
/// ```swift
/// func countsAsUse(_ entry: String) -> Bool {
///     !GateArtifacts.isGateWritten(entry)
/// }
/// ```
public enum GateArtifacts {

    /// The directory of cached checker results.
    public static let resultCache = "quality-gate-cache"

    /// The legibility analyzer's module map and reading order.
    public static let legibility = "legibility"

    /// Prefix of the file recording how long a piece of work last took.
    public static let durationPrefix = "quality-gate-duration-"

    /// Prefix of the symbol database beside an index store, and of its lock file.
    public static let indexDatabasePrefix = "quality-gate-indexdb-"

    /// The mutation checker's scratch clones, result store, duration history and report.
    public static let mutation = "gate-mutation"

    /// Whether an entry of this name under `.build` is the gate's own.
    ///
    /// - Parameter name: A single path component.
    /// - Returns: `true` when the gate writes it.
    public static func isGateWritten(_ name: String) -> Bool {
        name == resultCache || name == legibility || name == mutation
            || name.hasPrefix(durationPrefix) || name.hasPrefix(indexDatabasePrefix)
    }
}
