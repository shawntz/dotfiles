import Foundation
import XCTest
import ShawnLLM

/// `GET /state` as exo 1.0.71 sends it: camelCase keys, and each instance and runner status inside an object named
/// after its class.
enum ExoFixture {
    static func node(_ name: String, chip: String, memoryGB: Int64, os: String = "26.2", build: String = "25C56", speed: String? = "Up to 120 Gb/s", rdma: Bool? = true) -> [String: Any] {
        var node: [String: Any] = [
            "identity": ["modelId": "Mac Studio", "chipId": chip, "friendlyName": name, "osVersion": os, "osBuildVersion": build],
            "memory": ["ramTotal": ["inBytes": memoryGB << 30], "ramAvailable": ["inBytes": (memoryGB - 8) << 30],
                       "swapTotal": ["inBytes": 0], "swapAvailable": ["inBytes": 0]],
        ]
        if let speed { node["thunderbolt"] = ["interfaces": [["rdmaInterface": "rdma_en2", "domainUuid": "d-\(name)", "linkSpeed": speed]]] }
        if let rdma { node["rdma"] = ["enabled": rdma] }
        return node
    }

    /// `nodes` by id; `links` as [source, sink, "rdma" | "tcp"]; `instances` as (id, model, kind, [node: runner state]).
    static func state(nodes: [String: [String: Any]], links: [[String]] = [], instances: [(String, String, String, [String: String])] = []) -> Data {
        var connections: [String: [String: [[String: Any]]]] = [:]
        for link in links {
            let edge: [String: Any] = link[2] == "rdma" ? ["sourceRdmaIface": "rdma_en2", "sinkRdmaIface": "rdma_en3"]
                : ["sinkMultiaddr": ["address": "/ip4/10.0.0.2/tcp/5000"]]
            connections[link[0], default: [:]][link[1], default: []].append(edge)
        }
        var instanceMap: [String: Any] = [:], runners: [String: Any] = [:]
        for (id, model, kind, states) in instances {
            var nodeToRunner: [String: String] = [:], runnerToShard: [String: Any] = [:]
            for (index, (node, state)) in states.sorted(by: { $0.key < $1.key }).enumerated() {
                let runner = "\(id)-runner-\(index)"
                nodeToRunner[node] = runner
                runners[runner] = ["Runner\(state)": state == "Loading" ? ["layersLoaded": 3, "totalLayers": 30] : [:]]
                runnerToShard[runner] = ["PipelineShardMetadata": [
                    "modelCard": ["modelId": model, "storageSize": ["inBytes": 1], "nLayers": 61, "hiddenSize": 7168, "supportsTensor": true,
                                  "tasks": ["TextGeneration"], "contextLength": 262_144],
                    "deviceRank": index, "worldSize": states.count, "startLayer": 0, "endLayer": 30, "nLayers": 61,
                ]]
            }
            instanceMap[id] = [kind: ["instanceId": id, "shardAssignments": ["modelId": model, "runnerToShard": runnerToShard, "nodeToRunner": nodeToRunner],
                                      "hostsByNode": [:], "ephemeralPort": 52_416]]
        }
        let state: [String: Any] = [
            "instances": instanceMap, "runners": runners, "downloads": [:], "tasks": [:], "lastSeen": [:],
            "topology": ["nodes": nodes.keys.sorted(), "connections": connections],
            "lastEventAppliedIdx": 42,
            "nodeIdentities": nodes.mapValues { $0["identity"]! },
            "nodeMemory": nodes.mapValues { $0["memory"]! },
            "nodeDisk": [:], "nodeSystem": [:], "nodeNetwork": [:],
            "nodeThunderbolt": nodes.compactMapValues { $0["thunderbolt"] },
            "nodeThunderboltBridge": [:],
            "nodeRdmaCtl": nodes.compactMapValues { $0["rdma"] },
            "thunderboltBridgeCycles": [],
        ]
        return try! JSONSerialization.data(withJSONObject: state, options: [.sortedKeys])
    }
}

final class ExoClusterTests: XCTestCase {
    func testReadsNodesLinksAndInstances() throws {
        let data = ExoFixture.state(
            nodes: ["n1": ExoFixture.node("studio", chip: "Apple M3 Ultra", memoryGB: 512), "n2": ExoFixture.node("mini", chip: "Apple M4 Pro", memoryGB: 64, speed: "Up to 80 Gb/s")],
            links: [["n1", "n2", "tcp"], ["n1", "n2", "rdma"], ["n2", "n1", "rdma"]],
            instances: [("i1", "mlx-community/Kimi-K2.5", "MlxJacclInstance", ["n1": "Ready", "n2": "Loading"])])
        let cluster = try XCTUnwrap(ExoCluster.parse(data))
        XCTAssertEqual(cluster.nodes.map(\.label), ["studio", "mini"])
        XCTAssertEqual(cluster.nodes[0], ExoCluster.Node(id: "n1", name: "studio", model: "Mac Studio", chip: "Apple M3 Ultra", osVersion: "26.2", osBuild: "25C56",
                                                         memoryBytes: 512 << 30, availableBytes: 504 << 30, thunderboltGbps: 120, rdmaEnabled: true))
        XCTAssertEqual(cluster.nodes[1].thunderboltGbps, 80)
        XCTAssertEqual(cluster.links, [["n1", "n2"]])
        XCTAssertEqual(cluster.rdmaLinks, [["n1", "n2"]])
        XCTAssertEqual(cluster.instances, [ExoCluster.Instance(id: "i1", model: "mlx-community/Kimi-K2.5", kind: "MlxJaccl", nodes: ["n1", "n2"],
                                                              states: ["n1": "Ready", "n2": "Loading"], contextLength: 262_144)])
        XCTAssertFalse(cluster.instances[0].isReady)
        XCTAssertEqual(cluster.findings, [])
        XCTAssertTrue(cluster.canUseRDMA)
        XCTAssertEqual(cluster.totalMemory, 576 << 30)
    }

    func testFlagsWhatKeepsTheClusterOffRDMA() throws {
        let data = ExoFixture.state(nodes: [
            "a": ExoFixture.node("studio", chip: "Apple M3 Ultra", memoryGB: 512),
            "b": ExoFixture.node("laptop", chip: "Apple M5", memoryGB: 24, os: "27.3", build: "27D60", speed: "Up to 40 Gb/s", rdma: false),
            "c": ExoFixture.node("mini", chip: "Apple M4 Pro", memoryGB: 64, speed: "Up to 80 Gb/s", rdma: false),
            "d": ExoFixture.node("other", chip: "Apple M4 Max", memoryGB: 128, speed: nil, rdma: nil),
        ], links: [["a", "c", "tcp"]])
        let cluster = try XCTUnwrap(ExoCluster.parse(data))
        XCTAssertEqual(cluster.findings, [
            .macOSDiffers(["26.2 25C56": ["studio", "mini", "other"], "27.3 27D60": ["laptop"]]),
            .noThunderbolt5(node: "laptop", gigabits: 40),
            .rdmaOff(node: "mini"),
            .noThunderbolt5(node: "other", gigabits: nil),
        ])
        XCTAssertFalse(cluster.canUseRDMA)
    }

    func testAsksForACableBetweenEveryPair() throws {
        let data = ExoFixture.state(nodes: [
            "a": ExoFixture.node("one", chip: "Apple M3 Ultra", memoryGB: 512),
            "b": ExoFixture.node("two", chip: "Apple M3 Ultra", memoryGB: 512),
            "c": ExoFixture.node("three", chip: "Apple M3 Ultra", memoryGB: 512),
        ], links: [["a", "b", "rdma"], ["b", "c", "rdma"]])
        let cluster = try XCTUnwrap(ExoCluster.parse(data))
        XCTAssertEqual(cluster.findings, [.notFullyConnected(missing: [["one", "three"]])])
        XCTAssertFalse(cluster.canUseRDMA)
    }

    func testOneMacIsNoRDMACluster() throws {
        let cluster = try XCTUnwrap(ExoCluster.parse(ExoFixture.state(nodes: ["a": ExoFixture.node("studio", chip: "Apple M3 Ultra", memoryGB: 512)])))
        XCTAssertEqual(cluster.findings, [])
        XCTAssertFalse(cluster.canUseRDMA)
        XCTAssertNil(ExoCluster.parse(Data("[]".utf8)))
        XCTAssertEqual(ExoCluster.gigabits("Up to 40 Gb/s x1"), 40)
        XCTAssertNil(ExoCluster.gigabits(""))
    }

    func testUnknownPlaceholdersAreEmpty() throws {
        let data = ExoFixture.state(nodes: ["abcdef123456": ["identity": ["modelId": "Unknown", "chipId": "Unknown", "friendlyName": "Unknown", "osVersion": "Unknown", "osBuildVersion": "Unknown"],
                                                             "memory": ["ramTotal": ["inBytes": 1]]]])
        let node = try XCTUnwrap(ExoCluster.parse(data)?.nodes.first)
        XCTAssertEqual(node.label, "abcdef12")
        XCTAssertEqual(node.chip, "")
    }
}
