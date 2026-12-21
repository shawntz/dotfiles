import Foundation

/// What exo's `GET /state` says about the cluster, read leniently: exo 1.0.71 sends camelCase keys, wraps each kind
/// of instance and runner status in an object named after its class, and adds fields from release to release.
public struct ExoCluster: Equatable, Sendable {
    public struct Node: Equatable, Sendable {
        public var id: String
        /// The Mac's name, as in Sharing settings.
        public var name: String
        /// Such as "Mac Studio".
        public var model: String
        /// Such as "Apple M3 Ultra".
        public var chip: String
        public var osVersion: String
        public var osBuild: String
        public var memoryBytes: Int64?
        public var availableBytes: Int64?
        /// The fastest Thunderbolt port exo found, in Gb/s. Nil when exo listed none.
        public var thunderboltGbps: Int?
        /// Nil when exo did not say.
        public var rdmaEnabled: Bool?

        public init(id: String, name: String = "", model: String = "", chip: String = "", osVersion: String = "", osBuild: String = "",
                    memoryBytes: Int64? = nil, availableBytes: Int64? = nil, thunderboltGbps: Int? = nil, rdmaEnabled: Bool? = nil) {
            self.id = id
            self.name = name
            self.model = model
            self.chip = chip
            self.osVersion = osVersion
            self.osBuild = osBuild
            self.memoryBytes = memoryBytes
            self.availableBytes = availableBytes
            self.thunderboltGbps = thunderboltGbps
            self.rdmaEnabled = rdmaEnabled
        }

        public var label: String { name.isEmpty ? String(id.prefix(8)) : name }
        public var hasThunderbolt5: Bool? { thunderboltGbps.map { $0 >= ExoCluster.thunderbolt5 } }
    }

    public struct Instance: Equatable, Sendable {
        public var id: String
        /// The Hugging Face repository, which is also what a request names.
        public var model: String
        /// `MlxRing` (TCP) or `MlxJaccl` (RDMA).
        public var kind: String
        public var nodes: [String]
        /// Each node's runner state without the `Runner` prefix, such as `Loading` or `Ready`.
        public var states: [String: String]
        public var contextLength: Int?

        public init(id: String, model: String, kind: String, nodes: [String], states: [String: String], contextLength: Int? = nil) {
            self.id = id
            self.model = model
            self.kind = kind
            self.nodes = nodes
            self.states = states
            self.contextLength = contextLength
        }

        /// Every node has loaded its part and can answer.
        public var isReady: Bool { !nodes.isEmpty && nodes.allSatisfy { ["Ready", "Running"].contains(states[$0] ?? "") } }
        public var failed: Bool { states.values.contains("Failed") }
    }

    public var nodes: [Node]
    /// Pairs of node ids with an RDMA link between them, smaller id first.
    public var rdmaLinks: Set<[String]>
    /// Pairs with any link at all.
    public var links: Set<[String]>
    public var instances: [Instance]

    public init(nodes: [Node], links: Set<[String]> = [], rdmaLinks: Set<[String]> = [], instances: [Instance] = []) {
        self.nodes = nodes
        self.links = links
        self.rdmaLinks = rdmaLinks
        self.instances = instances
    }

    /// Thunderbolt 5 runs at 80 Gb/s or more.
    public static let thunderbolt5 = 80

    /// The largest number before "Gb/s", as in "Up to 80 Gb/s x2".
    public static func gigabits(_ text: String) -> Int? {
        text.matches(of: #/([0-9]+)\s*Gb/s/#).compactMap { Int($0.1) }.max()
    }

    public static func parse(_ data: Data) -> ExoCluster? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        func object(_ value: Any?) -> [String: Any] { value as? [String: Any] ?? [:] }
        func string(_ value: Any?) -> String { value as? String ?? "" }
        /// exo fills in "Unknown" for what it could not find out.
        func known(_ value: Any?) -> String { string(value) == "Unknown" ? "" : string(value) }
        func bytes(_ value: Any?) -> Int64? { (object(value)["inBytes"] as? NSNumber)?.int64Value }
        /// `{"RunnerReady": {...}}` is ("RunnerReady", {...}).
        func tagged(_ value: Any?) -> (tag: String, body: [String: Any])? {
            guard let wrapper = value as? [String: Any], wrapper.count == 1, let (tag, body) = wrapper.first else { return nil }
            return (tag, object(body))
        }

        let identities = object(root["nodeIdentities"]), memory = object(root["nodeMemory"])
        let thunderbolt = object(root["nodeThunderbolt"]), rdma = object(root["nodeRdmaCtl"])
        let topology = object(root["topology"])
        var ids = (topology["nodes"] as? [String]) ?? []
        for id in identities.keys.sorted() where !ids.contains(id) { ids.append(id) }

        let nodes = ids.map { id -> Node in
            let identity = object(identities[id]), usage = object(memory[id])
            let speeds = (object(thunderbolt[id])["interfaces"] as? [[String: Any]] ?? []).compactMap { gigabits(string($0["linkSpeed"])) }
            return Node(id: id, name: known(identity["friendlyName"]), model: known(identity["modelId"]), chip: known(identity["chipId"]),
                        osVersion: known(identity["osVersion"]), osBuild: known(identity["osBuildVersion"]),
                        memoryBytes: bytes(usage["ramTotal"]), availableBytes: bytes(usage["ramAvailable"]),
                        thunderboltGbps: speeds.max(), rdmaEnabled: object(rdma[id])["enabled"] as? Bool)
        }

        var links = Set<[String]>(), rdmaLinks = Set<[String]>()
        for (source, sinks) in object(topology["connections"]) {
            for (sink, edges) in object(sinks) {
                let pair = [source, sink].sorted()
                links.insert(pair)
                if (edges as? [[String: Any]] ?? []).contains(where: { $0["sourceRdmaIface"] != nil }) { rdmaLinks.insert(pair) }
            }
        }

        let runners = object(root["runners"])
        let instances = object(root["instances"]).keys.sorted().compactMap { key -> Instance? in
            guard let (kind, body) = tagged(object(root["instances"])[key]) else { return nil }
            let assignments = object(body["shardAssignments"])
            let nodeToRunner = object(assignments["nodeToRunner"]).compactMapValues { $0 as? String }
            var states: [String: String] = [:]
            for (node, runner) in nodeToRunner {
                if let (tag, _) = tagged(runners[runner]) { states[node] = tag.hasPrefix("Runner") ? String(tag.dropFirst(6)) : tag }
            }
            let shards = object(assignments["runnerToShard"]).values.compactMap { tagged($0)?.body }
            let context = shards.compactMap { (object($0["modelCard"])["contextLength"] as? NSNumber)?.intValue }.first { $0 > 0 }
            return Instance(id: string(body["instanceId"]).isEmpty ? key : string(body["instanceId"]),
                            model: string(assignments["modelId"]), kind: kind.replacingOccurrences(of: "Instance", with: ""),
                            nodes: nodeToRunner.keys.sorted(), states: states, contextLength: context)
        }
        return ExoCluster(nodes: nodes, links: links, rdmaLinks: rdmaLinks, instances: instances)
    }

    // MARK: What to fix

    public enum Finding: Equatable, Sendable {
        /// RDMA needs every Mac on the same macOS build, beta numbers included.
        case macOSDiffers([String: [String]])
        /// The node's ports run at this speed, or exo listed none (nil).
        case noThunderbolt5(node: String, gigabits: Int?)
        /// Thunderbolt 5, but RDMA is off.
        case rdmaOff(node: String)
        /// RDMA needs a cable from every Mac to every other one.
        case notFullyConnected(missing: [[String]])
    }

    public var findings: [Finding] {
        var found: [Finding] = []
        let builds = Dictionary(grouping: nodes, by: { [$0.osVersion, $0.osBuild].filter { !$0.isEmpty }.joined(separator: " ") })
        if nodes.count > 1, builds.count > 1 {
            found.append(.macOSDiffers(builds.mapValues { $0.map(\.label) }))
        }
        for node in nodes {
            if node.hasThunderbolt5 != true {
                found.append(.noThunderbolt5(node: node.label, gigabits: node.thunderboltGbps))
            } else if node.rdmaEnabled == false {
                found.append(.rdmaOff(node: node.label))
            }
        }
        let rdmaReady = nodes.filter { $0.hasThunderbolt5 == true && $0.rdmaEnabled == true }
        if rdmaReady.count > 1 {
            var missing: [[String]] = []
            for (index, first) in rdmaReady.enumerated() {
                for second in rdmaReady.dropFirst(index + 1) where !rdmaLinks.contains([first.id, second.id].sorted()) {
                    missing.append([first.label, second.label])
                }
            }
            if !missing.isEmpty { found.append(.notFullyConnected(missing: missing)) }
        }
        return found
    }

    /// RDMA can be used: more than one Mac, all on Thunderbolt 5 with RDMA on, cabled each to each.
    public var canUseRDMA: Bool {
        nodes.count > 1 && nodes.allSatisfy { $0.hasThunderbolt5 == true && $0.rdmaEnabled == true }
            && !findings.contains { if case .notFullyConnected = $0 { return true } else { return false } }
    }

    public var totalMemory: Int64 { nodes.compactMap(\.memoryBytes).reduce(0, +) }
}
