import Foundation
import ShawnCore

/// Tailscale, for using a model that another Mac serves. `serve` shares a model on the tailnet, `use` finds it from
/// the other Macs, and `stop` stops sharing it.
///
/// `tailscale serve` passes `http://<this Mac's tailnet name>/llm/<alias>/…` on to the model's server on 127.0.0.1,
/// without the `/llm/<alias>` part, and answers `/llm/_models.json` itself with the list of shared models. An alias
/// starts with a letter or digit, so it can never be `_models.json`. Tailscale picks the handlers by the name in the
/// request, so other Macs have to use the name, not the address.
struct Tailnet {
    let context: CLIContext

    /// Plain HTTP, because Tailscale already encrypts the traffic between the Macs. HTTPS would mean a certificate for
    /// each Mac, and certificates are published.
    static let port = 80
    static let listPath = "/llm/_models.json"
    static func path(_ alias: String) -> String { "/llm/\(alias)" }

    /// A model in `/llm/_models.json`.
    struct Shared: Codable, Equatable, Sendable {
        var alias: String
        var backend: String
        var model: String
        var apiModel: String
        var context: Int
        var maxOutput: Int

        enum CodingKeys: String, CodingKey {
            case alias, backend, model, context
            case apiModel = "api_model"
            case maxOutput = "max_output"
        }
    }

    /// A Mac or other device on the tailnet, from `tailscale status --json`.
    struct Device: Decodable, Equatable, Sendable {
        var hostName: String
        /// Without the trailing dot, such as `studio.tail1234.ts.net`. Empty when MagicDNS is off.
        var dnsName: String
        var os: String
        var online: Bool

        /// The first part of the name, such as `studio`.
        var label: String { dnsName.split(separator: ".").first.map(String.init) ?? hostName }

        func url(_ path: String) -> URL? { URL(string: "http://\(dnsName)\(path)") }

        func isCalled(_ name: String) -> Bool {
            let wanted = name.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return [label, dnsName, hostName].contains { $0.lowercased() == wanted }
        }

        enum CodingKeys: String, CodingKey {
            case hostName = "HostName", dnsName = "DNSName", os = "OS", online = "Online"
        }

        init(hostName: String, dnsName: String, os: String, online: Bool) {
            (self.hostName, self.dnsName, self.os, self.online) = (hostName, dnsName, os, online)
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            hostName = try values.decodeIfPresent(String.self, forKey: .hostName) ?? ""
            dnsName = (try values.decodeIfPresent(String.self, forKey: .dnsName) ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "."))
            os = try values.decodeIfPresent(String.self, forKey: .os) ?? ""
            online = try values.decodeIfPresent(Bool.self, forKey: .online) ?? false
        }
    }

    struct Status: Decodable, Equatable {
        /// "Running" once this Mac is connected.
        var state: String
        var me: Device?
        var peers: [Device]
        var suffix: String

        var isConnected: Bool { state == "Running" && me != nil }
        /// The other Macs that are online. Exit nodes and devices shared from other tailnets have names outside it.
        var otherMacs: [Device] {
            peers.filter { $0.online && $0.os == "macOS" && !suffix.isEmpty && $0.dnsName.hasSuffix("." + suffix) }
                .sorted { $0.dnsName < $1.dnsName }
        }

        enum CodingKeys: String, CodingKey {
            case state = "BackendState", me = "Self", peers = "Peer", suffix = "MagicDNSSuffix"
        }

        init(state: String, me: Device?, peers: [Device], suffix: String) {
            (self.state, self.me, self.peers, self.suffix) = (state, me, peers, suffix)
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            state = try values.decodeIfPresent(String.self, forKey: .state) ?? ""
            me = try values.decodeIfPresent(Device.self, forKey: .me)
            peers = Array((try values.decodeIfPresent([String: Device].self, forKey: .peers) ?? [:]).values)
            suffix = try values.decodeIfPresent(String.self, forKey: .suffix) ?? ""
        }
    }

    /// What `tailscale serve status --json` has for one handler.
    struct Handler: Decodable, Equatable {
        var proxy: String?
        var text: String?
        enum CodingKeys: String, CodingKey { case proxy = "Proxy", text = "Text" }
    }

    private struct ServeConfig: Decodable {
        struct Site: Decodable {
            var handlers: [String: Handler]?
            enum CodingKeys: String, CodingKey { case handlers = "Handlers" }
        }
        var web: [String: Site]?
        enum CodingKeys: String, CodingKey { case web = "Web" }
    }

    // MARK: Tailscale

    /// `tailscale` on the PATH or in Homebrew, or else the app's own program, which takes the same arguments. Not
    /// `ToolLocator`, whose fixed list has /usr/local/bin, so tests would find the Tailscale of the Mac they run on.
    var tool: String? {
        let environment = context.environment
        let directories = (environment.baseEnvironment["PATH"] ?? "").split(separator: ":").map(String.init)
            + [environment.brewPrefix.appendingPathComponent("bin").path]
        let candidates = directories.filter { $0.hasPrefix("/") }.map { $0 + "/tailscale" }
            + [environment.applicationsDirectory.appendingPathComponent("Tailscale.app/Contents/MacOS/Tailscale").path]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func request(_ arguments: [String]) -> ProcessRequest? {
        tool.map { ProcessRequest($0, arguments, environment: context.childEnvironment(), timeout: 20) }
    }

    private func decode<Value: Decodable>(_ type: Value.Type, _ arguments: [String]) async -> Value? {
        guard let request = request(arguments) else { return nil }
        let result = await context.launcher.capture(request)
        return result.succeeded ? try? JSONDecoder().decode(type, from: Data(result.stdout.utf8)) : nil
    }

    /// Nil without Tailscale, or when it does not answer.
    func status() async -> Status? { await decode(Status.self, ["status", "--json"]) }

    /// The handlers on port 80 of `device`, which must be this Mac.
    func handlers(on device: Device) async -> [String: Handler] {
        let config = await decode(ServeConfig.self, ["serve", "status", "--json"])
        return config?.web?["\(device.dnsName):\(Self.port)"]?.handlers ?? [:]
    }

    static func list(in handlers: [String: Handler]) -> [Shared] {
        handlers[listPath]?.text.flatMap { try? JSONDecoder().decode([Shared].self, from: Data($0.utf8)) } ?? []
    }

    static func text(of list: [Shared]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(list.sorted { $0.alias < $1.alias })).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
    }

    // MARK: Sharing

    /// Why this Mac cannot share models, or nil when it can. Nil `status` means Tailscale is missing or not answering.
    static func problem(_ status: Status?) -> String? {
        guard let status else { return nil }
        guard status.isConnected else { return "Tailscale is not connected" }
        guard status.me?.dnsName.isEmpty == false else { return "MagicDNS is off for your tailnet, and other Macs need it to reach this one" }
        return nil
    }

    /// The `tailscale` commands that make the handlers for `served` and list it. Empty when they are there already.
    static func shareSteps(_ served: ServedModel, handlers: [String: Handler]) -> [[String]] {
        var steps: [[String]] = []
        let target = "http://127.0.0.1:\(served.port)"
        if handlers[path(served.alias)]?.proxy != target {
            steps.append(["serve", "--bg", "--yes", "--http=\(port)", "--set-path=\(path(served.alias))", target])
        }
        var list = list(in: handlers).filter { $0.alias != served.alias }
        list.append(Shared(alias: served.alias, backend: served.backend, model: served.model, apiModel: served.apiModel,
                           context: served.context, maxOutput: served.maxOutput))
        let text = text(of: list)
        // After the proxy, so the list never names a model that cannot be reached.
        if handlers[listPath]?.text != text {
            steps.append(["serve", "--bg", "--yes", "--http=\(port)", "--set-path=\(listPath)", "text:" + text])
        }
        return steps
    }

    /// The commands that stop sharing `aliases`. Empty when none of them is shared.
    static func unshareSteps(_ aliases: [String], handlers: [String: Handler]) -> [[String]] {
        var steps: [[String]] = []
        let before = list(in: handlers)
        let after = before.filter { !aliases.contains($0.alias) }
        // The list first, so it never names a model that is going away.
        if after != before {
            steps.append(after.isEmpty ? ["serve", "--yes", "--http=\(port)", "--set-path=\(listPath)", "off"]
                                       : ["serve", "--bg", "--yes", "--http=\(port)", "--set-path=\(listPath)", "text:" + text(of: after)])
        }
        for alias in aliases where handlers[path(alias)] != nil {
            steps.append(["serve", "--yes", "--http=\(port)", "--set-path=\(path(alias))", "off"])
        }
        return steps
    }

    /// Runs the steps. Nil when they all worked, or else what went wrong.
    func run(_ steps: [[String]]) async -> String? {
        for step in steps {
            guard let request = request(step) else { return "tailscale is not installed" }
            let result = await context.launcher.capture(request)
            if result.succeeded { continue }
            let output = result.stdout + result.stderr
            // Already gone is what removing it was for.
            if step.last == "off", output.contains("does not exist") { continue }
            return result.timedOut ? "'\(request.displayString)' took too long" : "'\(request.displayString)' failed: \(result.tail())"
        }
        return nil
    }

    // MARK: Finding models on other Macs

    /// Another Mac and the models it shares.
    struct Offer: Equatable, Sendable {
        var device: Device
        var models: [Shared]

        func baseURL(_ alias: String) -> String { "http://\(device.dnsName)\(Tailnet.path(alias))/v1" }
    }

    /// The models each of `macs` shares, asking them all at once. Macs that share nothing are left out.
    func offers(from macs: [Device]) async -> [Offer] {
        let http = context.services.localHTTP
        let found = await withTaskGroup(of: Offer?.self) { group in
            for mac in macs {
                group.addTask {
                    guard let url = mac.url(Tailnet.listPath), let answer = await http.get(url, timeout: 3), answer.status == 200,
                          let models = try? JSONDecoder().decode([Shared].self, from: answer.body), !models.isEmpty else { return nil }
                    return Offer(device: mac, models: models)
                }
            }
            var offers: [Offer] = []
            for await offer in group { if let offer { offers.append(offer) } }
            return offers
        }
        return found.sorted { $0.device.dnsName < $1.device.dnsName }
    }

    /// Whether the server behind a shared model answers. The list stays when a Mac restarts, but the server does not.
    func answers(_ offer: Offer, alias: String) async -> Bool {
        guard let url = URL(string: offer.baseURL(alias) + "/models") else { return false }
        return await context.services.localHTTP.get(url, timeout: 5)?.status == 200
    }
}
