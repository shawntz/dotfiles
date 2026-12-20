import Darwin
import Foundation
import ShawnCore
import ShawnLLM

struct LLMChatCommand: BuiltinCommand {
    let name = "llm chat"
    let section = BuiltinSection.models
    let summary = "Chat with a running model in the browser"
    let usage = "[alias] [--port N] [--no-open] [--dry-run]"
    let details: String? = """
    Serves a chat page on 127.0.0.1 and opens it. The page talks to the model through shawn and loads nothing from \
    the internet. With no alias and exo running, it opens exo's own dashboard instead. Ctrl-C stops the page; the \
    model keeps running.
    """
    let options = [
        OptionSpec("port", value: "N", "Port for the page (a free one by default)"),
        OptionSpec("no-open", "Print the address without opening it"),
        OptionSpec("dry-run", short: "n", "Show what would happen; serve nothing"),
    ]

    /// exo's API and dashboard.
    static let exoDashboard = URL(string: "http://localhost:52415/")!

    func run(_ arguments: [String], context: CLIContext) async -> Int32 {
        let (parsed, code) = parse(arguments, context: context)
        guard let parsed else { return code }
        guard parsed.positionals.count <= 1 else {
            context.fail("shawn \(name): takes at most one model")
            return ExitCode.usage
        }
        var port = 0
        if let text = parsed.value("port") {
            guard let number = Int(text), (1..<65_536).contains(number) else {
                context.fail("shawn \(name): --port takes a number from 1 to 65535, not '\(text)'")
                return ExitCode.usage
            }
            port = number
        }
        let style = context.style
        let dryRun = parsed.has("dry-run")
        let runtime = LLMRuntime(context: context)

        if parsed.positionals.isEmpty, let url = URL(string: "http://127.0.0.1:52415/node_id"),
           await context.services.localHTTP.get(url, timeout: 1)?.status == 200 {
            if dryRun {
                context.out.line("\(LLMText.dryRun) would open exo's dashboard, \(Self.exoDashboard.absoluteString)")
            } else {
                if !parsed.has("no-open") { context.services.desktop.open(Self.exoDashboard) }
                context.out.line(style.ok("✓") + " exo is running, so its dashboard is the chat: \(Self.exoDashboard.absoluteString)")
            }
            return ExitCode.ok
        }

        guard let target = await runtime.reachableModel(parsed.positionals.first, command: "chat") else {
            return parsed.positionals.isEmpty ? ExitCode.usage : ExitCode.failure
        }
        guard let root = context.configLocation()?.url, let page = FileManager.default.contents(atPath: root.appendingPathComponent("llm/chat.html").path) else {
            context.fail("shawn \(name): the config has no llm/chat.html")
            return ExitCode.failure
        }
        let address = port == 0 ? "a free port" : "port \(port)"
        if dryRun {
            context.out.line("\(LLMText.dryRun) would serve a chat page for \(style.accent(target.name)) on 127.0.0.1, \(address), and \(parsed.has("no-open") ? "print" : "open") it")
            return ExitCode.ok
        }
        guard let upstream = URL(string: target.baseURL) else { return ExitCode.failure }
        let info = ChatInfo(model: target.name, apiModel: target.apiModel, backend: target.backend.displayName,
                            context: target.served?.context ?? target.context, maxOutput: target.served?.maxOutput ?? runtime.registry.model(target.alias ?? "")?.maxOutput)
        let server = ChatServer(page: page, info: info, upstream: upstream)
        switch await server.start(port: port) {
        case .failure(let problem):
            context.fail("shawn \(name): \(problem.message)")
            return ExitCode.failure
        case .success(let bound):
            let url = URL(string: "http://127.0.0.1:\(bound)/")!
            context.out.line(style.ok("✓") + " chat with \(style.accent(target.name)) at \(url.absoluteString)")
            context.out.line(style.muted("  Ctrl-C stops the page; the model keeps running"))
            if !parsed.has("no-open") { context.services.desktop.open(url) }
        }
        await Self.waitForInterrupt()
        server.stop()
        context.out.line(style.muted("· stopped the chat page"))
        return ExitCode.ok
    }

    /// Returns on Ctrl-C (or SIGTERM), which then no longer ends the process at once.
    static func waitForInterrupt() async {
        var ignore = sigaction()
        ignore.__sigaction_u.__sa_handler = SIG_IGN
        var previousInt = sigaction(), previousTerm = sigaction()
        sigaction(SIGINT, &ignore, &previousInt)
        sigaction(SIGTERM, &ignore, &previousTerm)
        let sources = [SIGINT, SIGTERM].map { DispatchSource.makeSignalSource(signal: $0, queue: .global(qos: .userInitiated)) }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let once = OnceFlag()
            for source in sources {
                source.setEventHandler { if once.claim() { continuation.resume() } }
                source.resume()
            }
        }
        for source in sources { source.cancel() }
        sigaction(SIGINT, &previousInt, nil)
        sigaction(SIGTERM, &previousTerm, nil)
    }
}

private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}
