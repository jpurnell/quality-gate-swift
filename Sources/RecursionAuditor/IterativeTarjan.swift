/// Tarjan's strongly-connected-components algorithm over an adjacency list, run with an
/// explicit work stack rather than recursion so a deep graph — a 1000-node call chain —
/// cannot overflow the stack.
///
/// O(V+E): every node is discovered once and every edge is advanced past once. Shared by
/// the syntactic pass (`RecursionAuditor`) and the index pass (`USRCallGraph`), which
/// carried two copies of this loop until they were extracted here.
struct IterativeTarjan {
    /// One suspended visit: the node, how far through its neighbours the visit has got, and
    /// the node that discovered it.
    private struct Frame {
        let node: Int
        var neighborIndex: Int
        let parent: Int?
    }

    private let adjacency: [[Int]]
    private var nextIndex = 0
    private var sccStack: [Int] = []
    private var indices: [Int?]
    private var lowlinks: [Int]
    private var onStack: [Bool]
    private var components: [[Int]] = []

    private init(adjacency: [[Int]]) {
        self.adjacency = adjacency
        self.indices = Array(repeating: nil, count: adjacency.count)
        self.lowlinks = Array(repeating: 0, count: adjacency.count)
        self.onStack = Array(repeating: false, count: adjacency.count)
    }

    /// The strongly connected components of the graph whose node `i` has the out-edges
    /// `adjacency[i]`.
    ///
    /// Components are returned in the order Tarjan completes them, and each component's
    /// members in the order they are popped from the SCC stack — the order both callers
    /// have always reported in.
    static func components(of adjacency: [[Int]]) -> [[Int]] {
        var state = IterativeTarjan(adjacency: adjacency)
        for startNode in 0..<adjacency.count where state.indices[startNode] == nil {
            state.search(from: startNode)
        }
        return state.components
    }

    /// Assigns `node` the next discovery index and pushes it on the SCC stack.
    private mutating func discover(_ node: Int) {
        indices[node] = nextIndex
        lowlinks[node] = nextIndex
        nextIndex += 1
        sccStack.append(node)
        onStack[node] = true
    }

    /// The depth-first search from one undiscovered root.
    private mutating func search(from startNode: Int) {
        var workStack = [Frame(node: startNode, neighborIndex: 0, parent: nil)]
        discover(startNode)

        while let frame = workStack.last {
            let v = frame.node
            let neighbors = adjacency[v]

            guard frame.neighborIndex < neighbors.count else {
                // Every neighbour visited: close the node, then report its lowlink upward.
                closeComponentIfRoot(v)
                workStack.removeLast()
                if let parent = frame.parent {
                    lowlinks[parent] = min(lowlinks[parent], lowlinks[v])
                }
                continue
            }

            let w = neighbors[frame.neighborIndex]
            workStack[workStack.count - 1].neighborIndex += 1

            if indices[w] == nil {
                discover(w)
                workStack.append(Frame(node: w, neighborIndex: 0, parent: v))
            } else if onStack[w], let wIdx = indices[w] {
                lowlinks[v] = min(lowlinks[v], wIdx)
            }
        }
    }

    /// Pops `v`'s component off the SCC stack when `v` is the root of one.
    private mutating func closeComponentIfRoot(_ v: Int) {
        guard let vIdx = indices[v], lowlinks[v] == vIdx else { return }
        var component: [Int] = []
        while let w = sccStack.popLast() {
            onStack[w] = false
            component.append(w)
            if w == v { break }
        }
        components.append(component)
    }
}
