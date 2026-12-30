import Foundation

/// Scans history, with git doing the reading.
///
/// git's pickaxe (`-G`) finds the commits whose diff touches a matching line and prints only their hashes, so the
/// matched text never reaches this process. Patterns that need an exact answer (an address, a `.local` name) are then
/// refined on the lines each candidate commit *added*, by the same functions the tree scan uses.
public enum HistoryScanner {

    /// What the scan found.
    public struct Result: Sendable {
        /// Commits examined.
        public var commitsScanned = 0
        /// For each class, the commits carrying it, oldest first.
        public var commitsByClass: [DisclosureClass: [String]] = [:]
        /// Private-address lines added in some commit under a `// Justification:` comment, counted once per commit that
        /// added them. They are not in `commitsByClass`.
        public var justifiedAddresses = 0

        /// Whether any git question failed, so a clean answer cannot be trusted.
        public var incomplete: [String] = []

        /// Commits per class.
        public var counts: ClassCounts {
            ClassCounts(commitsByClass.mapValues(\.count))
        }

        /// The first commit that introduced each class.
        public var firstIntroduced: [String: String] {
            Dictionary(uniqueKeysWithValues: commitsByClass.compactMap { key, value in value.first.map { (key.rawValue, String($0.prefix(12))) } })
        }
    }

    private static let companionPathspecs = ["project", "HANDOFF.md", "MIGRATION_REPORT.md", "CLAUDE.local.md", ".claude/settings.local.json"]

    /// Cheap patterns that every address and `.local` name matches as a superset. git's regex engine is slow on a precise
    /// alternation (about 3 s on a 330-commit repository for the exact address pattern, 0.2 s for this), so the exact
    /// answer is given afterwards by `LineMatcher` on the added lines of each candidate.
    private static let structuralCandidate = "[0-9]\\.[0-9]+\\.[0-9]+\\.[0-9]|\\.local"

    /// Commits per `git show` batch.
    private static let batchSize = 40

    /// How many slices of history are scanned at once. git's regex pass is single-threaded and linear in the diff volume
    /// (19 s on a 2,464-commit history), so slicing it is what brings the wall time down; the answer does not depend on
    /// the number of slices.
    private static let slices = 8

    /// Scans every ref's history.
    public static func scan(
        repository: GitRepository, matcher: LineMatcher, forbiddenTrailers: [String], allowed: [String]
    ) -> Result {
        var result = Result()
        guard let commits = repository.allCommits() else {
            result.incomplete.append("history could not be listed")
            return result
        }
        result.commitsScanned = commits.count
        let order = CommitOrder(commits)

        // companion-content
        if let adding = repository.commitsAdding(pathspecs: companionPathspecs) {
            if !adding.isEmpty { result.commitsByClass[.companionContent] = order.sorted(adding) }
        } else { result.incomplete.append("companion-content") }

        // Paths whose lines are not scanned: companion content (reported as such) and reviewed exceptions.
        let excluded = companionPathspecs + allowed
        let allowedSet = Set(allowed)
        let skip: @Sendable (String) -> Bool = { StructuralRules.isCompanionContent(path: $0) || allowedSet.contains($0) }

        // One candidate pass in git, then the exact rules on the lines each candidate added: the same function the tree
        // scan uses, so the two cannot disagree about what a finding is.
        let candidates = candidateCommits(
            commits, repository: repository, matcher: matcher, excluding: excluded, into: &result)
        refine(order.sorted(candidates), repository: repository, matcher: matcher, skip: skip, order: order, into: &result)
        scanTrailers(repository: repository, forbiddenTrailers: forbiddenTrailers, order: order, into: &result)
        scanCommitters(repository: repository, order: order, into: &result)
        return result
    }

    /// Orders commit hashes as history lists them, oldest first, without duplicates.
    private struct CommitOrder {
        private let order: [String: Int]

        init(_ commits: [String]) {
            order = Dictionary(uniqueKeysWithValues: commits.enumerated().map { ($1, $0) })
        }

        func sorted(_ hashes: some Sequence<String>) -> [String] {
            Set(hashes).sorted { (order[$0] ?? 0) < (order[$1] ?? 0) }
        }
    }

    /// The commits git's pickaxe says touch a line matching any cheap candidate pattern, slice by slice in parallel.
    private static func candidateCommits(
        _ commits: [String], repository: GitRepository, matcher: LineMatcher, excluding excluded: [String],
        into result: inout Result
    ) -> Set<String> {
        var patterns = [structuralCandidate]
        patterns += matcher.derived.pickaxePatterns()
        if let terms = matcher.terms { patterns += DerivedTerms.alternations(terms.terms.map(\.needle), maxPerPattern: 150) }
        let union = patterns.joined(separator: "|")
        let size = max(1, (commits.count + slices - 1) / slices)
        let sliceList = stride(from: 0, to: commits.count, by: size).map { Array(commits[$0..<min($0 + size, commits.count)]) }
        let found = Parallel.map(sliceList) { slice in
            repository.commitsTouching(pattern: union, ignoreCase: true, excluding: excluded, among: slice)
        }
        var candidates = Set<String>()
        for hit in found {
            guard let hit else { result.incomplete.append("candidate scan"); continue }
            candidates.formUnion(hit)
        }
        return candidates
    }

    /// Applies the exact rules to the lines each candidate commit added, in parallel batches.
    private static func refine(
        _ ordered: [String], repository: GitRepository, matcher: LineMatcher, skip: @escaping @Sendable (String) -> Bool,
        order: CommitOrder, into result: inout Result
    ) {
        let batches = stride(from: 0, to: ordered.count, by: batchSize).map { Array(ordered[$0..<min($0 + batchSize, ordered.count)]) }
        let refined = Parallel.map(batches) { batch -> (hits: [(DisclosureClass, String)], justified: Int)? in
            guard let added = repository.addedLines(in: batch) else { return nil }
            return classifyAdded(added, matcher: matcher, skip: skip)
        }
        var byClass: [DisclosureClass: Set<String>] = [:]
        for batch in refined {
            guard let batch else { result.incomplete.append("candidate refinement"); continue }
            result.justifiedAddresses += batch.justified
            for (klass, commit) in batch.hits { byClass[klass, default: []].insert(commit) }
        }
        for (klass, hashes) in byClass { result.commitsByClass[klass] = order.sorted(hashes) }
    }

    /// The classes each added line carries, with the commit that added it, and how many lines were justified.
    private static func classifyAdded(
        _ added: [(commit: String, path: String, line: String, previous: String?)], matcher: LineMatcher,
        skip: (String) -> Bool
    ) -> (hits: [(DisclosureClass, String)], justified: Int) {
        var hits: [(DisclosureClass, String)] = []
        var justified = 0
        for entry in added where !skip(entry.path) {
            let classified = matcher.classify(entry.line, path: entry.path, previous: entry.previous)
            if classified.justified != nil { justified += 1 }
            for hit in classified.hits { hits.append((hit.disclosureClass, entry.commit)) }
        }
        return (hits, justified)
    }

    /// Commits whose message carries a forbidden trailer.
    private static func scanTrailers(
        repository: GitRepository, forbiddenTrailers: [String], order: CommitOrder, into result: inout Result
    ) {
        let forbidden = Set(forbiddenTrailers.map { $0.lowercased() })
        guard !forbidden.isEmpty else { return }
        guard let messages = repository.commitMessages() else {
            result.incomplete.append("trailer")
            return
        }
        let hits = messages.filter { !forbidden.isDisjoint(with: StructuralRules.trailerKeys(in: $0.message)) }.map(\.hash)
        if !hits.isEmpty { result.commitsByClass[.trailer] = order.sorted(hits) }
    }

    /// Commits authored or committed under an address that is not a no-reply address.
    private static func scanCommitters(repository: GitRepository, order: CommitOrder, into result: inout Result) {
        guard let addresses = repository.commitAddresses() else {
            result.incomplete.append("committer")
            return
        }
        let hits = addresses.filter { entry in
            [entry.author, entry.committer].contains { !$0.isEmpty && !StructuralRules.isNoReply($0) }
        }.map(\.hash)
        if !hits.isEmpty { result.commitsByClass[.committer] = order.sorted(hits) }
    }
}
