import Foundation
import ShawnCore
import ShawnLLM

/// A program local models need, how to find it, and the config item that installs it.
struct LLMProgram: Sendable {
    struct Found: Equatable, Sendable {
        var path: URL
        var version: String?
    }

    var name: String
    var purpose: String
    /// Only worth having for clusters, so `setup` leaves it out unless asked.
    var isForClusters = false
    /// The item `setup` runs, exactly as a step file would have it.
    var item: [(key: String, value: YAMLValue)]
    var find: @Sendable (CLIContext) -> Found?

    static let all: [LLMProgram] = [
        LLMProgram(name: "mlx-lm", purpose: "serves models with mlx_lm.server, and downloads them", item: [("brew", .string("mlx-lm"))]) { context in
            ToolLocator.find(MLXServer.program, environment: context.environment).map(homebrew)
        },
        LLMProgram(name: "LM Studio", purpose: "serves models through its own app", item: [("cask", .string("lm-studio")), ("app", .string("LM Studio.app"))]) { context in
            let app = LMStudio(context: context).app
            return FileManager.default.fileExists(atPath: app.path) ? Found(path: app, version: appVersion(app)) : nil
        },
        LLMProgram(name: "OpenCode", purpose: "coding agent", item: [("brew", .string("opencode"))]) { context in
            ToolLocator.find("opencode", environment: context.environment).map(homebrew)
        },
        LLMProgram(name: "Node.js", purpose: "runs Pi", item: [("brew", .string("node"))]) { context in
            ToolLocator.find("node", environment: context.environment).map(homebrew)
        },
        LLMProgram(name: "Pi", purpose: "coding agent",
                   item: [("script", .string("Pi")), ("creates", .string(piLauncher)), ("run", .string(piInstaller))]) { context in
            // Pi's installer keeps each version in install/releases/<version> and names the one in use in current-version.
            let install = AgentFiles(environment: context.environment).piFolder.appendingPathComponent("install")
            if let text = try? String(contentsOf: install.appendingPathComponent("current-version"), encoding: .utf8) {
                let version = text.trimmingCharacters(in: .whitespacesAndNewlines)
                let package = install.appendingPathComponent("releases/\(version)/node_modules/\(piPackage)")
                if !version.isEmpty, !version.contains("/"), FileManager.default.fileExists(atPath: package.appendingPathComponent("package.json").path) {
                    return Found(path: install, version: version)
                }
            }
            // An older Pi that npm installed. Other programs are called `pi` too, so look for the package.
            let folders = [context.environment.brewPrefix.appendingPathComponent("lib/node_modules").path,
                           ToolLocator.find("pi", environment: context.environment).flatMap(nodeModules)].compactMap { $0 }
            for folder in folders {
                let manifest = URL(fileURLWithPath: folder).appendingPathComponent("\(piPackage)/package.json")
                guard let data = FileManager.default.contents(atPath: manifest.path) else { continue }
                let version = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["version"] as? String
                return Found(path: manifest.deletingLastPathComponent(), version: version)
            }
            return nil
        },
        LLMProgram(name: "exo", purpose: "runs one model on several Macs", isForClusters: true,
                   item: [("cask", .string("exo")), ("app", .string("EXO.app"))]) { context in
            let app = context.environment.applicationsDirectory.appendingPathComponent("EXO.app")
            return FileManager.default.fileExists(atPath: app.path) ? Found(path: app, version: appVersion(app)) : nil
        },
    ]

    static let piPackage = "@earendil-works/pi-coding-agent"
    /// Pi's own installer, from docs.pi.dev/latest/quickstart, run the way `config/steps/05-ai.yaml` runs it.
    /// With `~/.local/bin` first on PATH, it links `pi` there. With no terminal, it asks nothing and edits no shell file.
    static let piInstaller = #"curl -fsSL https://pi.dev/install.sh | PATH="$HOME/.local/bin:{{brew_prefix}}/bin:/usr/bin:/bin:/usr/sbin:/sbin" sh"#
    /// What the installer runs `pi` with. The link on PATH can be elsewhere, so `creates:` names this.
    static let piLauncher = "~/.pi/agent/bin/pi"

    /// Homebrew's links lead to `Cellar/<name>/<version>/…`, which answers faster than asking the program.
    private static func homebrew(_ path: String) -> Found {
        let parts = ToolLocator.resolvedPath(path).split(separator: "/").map(String.init)
        let version = parts.firstIndex(of: "Cellar").flatMap { $0 + 2 < parts.count ? parts[$0 + 2] : nil }
        return Found(path: URL(fileURLWithPath: path), version: version)
    }

    private static func nodeModules(of path: String) -> String? {
        let resolved = ToolLocator.resolvedPath(path)
        return resolved.range(of: "/node_modules/").map { String(resolved[..<$0.upperBound]) }
    }

    private static func appVersion(_ app: URL) -> String? {
        let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        return info?["CFBundleShortVersionString"] as? String
    }
}

/// What this Mac can do for models and clusters.
enum LLMHardware {
    /// The fastest Thunderbolt port, in gigabits per second. Thunderbolt 5 is 80 or more.
    static func thunderboltSpeed(_ systemProfilerJSON: String) -> Int? {
        systemProfilerJSON.matches(of: #/"current_speed_key"\s*:\s*"[^"]*?([0-9]+) Gb/s"/#).compactMap { Int($0.1) }.max()
    }

    static let thunderbolt5 = 80

    struct Links: Equatable, Sendable {
        var thunderbolt: Int?
        /// `enabled` or `disabled`, as `rdma_ctl status` says. Nil on a Mac without it.
        var rdma: String?
    }

    static func links(context: CLIContext) async -> Links {
        let launcher = context.launcher, environment = context.childEnvironment()
        async let ports = launcher.capture(ProcessRequest("/usr/sbin/system_profiler", ["SPThunderboltDataType", "-json"], environment: environment, timeout: 20))
        async let rdma = launcher.capture(ProcessRequest("/usr/bin/rdma_ctl", ["status"], environment: environment, timeout: 10))
        let (portsResult, rdmaResult) = await (ports, rdma)
        let status = rdmaResult.succeeded ? rdmaResult.output.split(separator: "\n").first.map(String.init) : nil
        return Links(thunderbolt: thunderboltSpeed(portsResult.stdout), rdma: status.flatMap { $0.isEmpty ? nil : $0 })
    }
}

/// The table `doctor` and `setup` share.
struct LLMReport {
    var found: [(program: LLMProgram, found: LLMProgram.Found?)]

    var missing: [LLMProgram] { found.filter { $0.found == nil }.map(\.program) }

    static func print(_ runtime: LLMRuntime) async -> LLMReport {
        let context = runtime.context, style = context.style, out = context.out
        func row(_ mark: String, _ name: String, _ detail: String) {
            out.line("  \(mark) " + TextWidth.pad(name, to: 14) + style.muted(detail))
        }
        let yes = style.ok("✓"), no = style.bad("✗"), neutral = style.muted("·")

        let machine = runtime.machine
        let system = context.services.operatingSystem()
        let links = await LLMHardware.links(context: context)
        out.line(style.heading("This Mac"))
        row(yes, "chip", machine.chip + (machine.model.isEmpty ? "" : " (\(machine.model))"))
        row(yes, "memory", "\(ByteText.memory(machine.memoryBytes)), of which the GPU can use \(ByteText.short(machine.gpuLimitBytes))")
        row(yes, "macOS", MinimumMacOS.describe(system))
        if let speed = links.thunderbolt {
            let is5 = speed >= LLMHardware.thunderbolt5
            row(is5 ? yes : neutral, "Thunderbolt", "\(speed) Gb/s" + (is5 ? ", Thunderbolt 5" : ", so not Thunderbolt 5, which only matters for clusters"))
        } else {
            row(neutral, "Thunderbolt", "macOS did not say; it only matters for clusters")
        }
        let rdmaHelp = links.rdma == "disabled" ? ", which only matters for clusters on Thunderbolt 5" : ""
        row(links.rdma == "enabled" ? yes : neutral, "RDMA", (links.rdma ?? "not available") + rdmaHelp)

        out.line("")
        out.line(style.heading("Programs"))
        let found = LLMProgram.all.map { ($0, $0.find(context)) }
        for (program, copy) in found {
            if let copy {
                row(yes, program.name, "\(copy.version ?? "installed") · \(program.purpose)")
            } else if program.isForClusters {
                row(neutral, program.name, "not installed · \(program.purpose) ('shawn llm setup --exo' installs it)")
            } else {
                row(no, program.name, "not installed · \(program.purpose)")
            }
        }
        if found.contains(where: { $0.0.name == "LM Studio" && $0.1 != nil }), runtime.lmstudio.tool == nil {
            row(no, "lms", "missing · open LM Studio once, and it adds this command")
        }
        return LLMReport(found: found)
    }
}

struct LLMDoctorCommand: BuiltinCommand {
    let name = "llm doctor"
    let section = BuiltinSection.models
    let summary = "Check this Mac, the programs, the registry and what is running; change nothing"
    let usage = ""

    func run(_ arguments: [String], context: CLIContext) async -> Int32 {
        let (parsed, code) = parse(arguments, context: context)
        guard parsed != nil else { return code }
        let style = context.style, out = context.out
        let runtime = LLMRuntime(context: context)
        let report = await LLMReport.print(runtime)
        var problems = report.missing.filter { !$0.isForClusters }.count

        out.line("")
        out.line(style.heading("Models"))
        let registry = runtime.registry
        let errors = registry.issues.filter { $0.severity == .error }
        for issue in registry.issues { out.line("  " + style.bad("✗") + " \(issue)") }
        problems += errors.count
        let local = registry.models.filter(\.isLocal).count
        out.line("  \(style.ok("✓")) \(registry.models.count) in the registry" + style.muted(local > 0 ? ", \(local) of them only on this Mac" : ""))
        let running = await runtime.running()
        if running.isEmpty { out.line("  " + style.muted("· none running")) }
        for model in running {
            out.line("  \(style.ok("✓")) \(model.name) is running" + style.muted(" in \(model.backend.displayName)" + (model.memory.map { ", \(ByteText.short($0))" } ?? "")))
        }
        for group in Dictionary(grouping: running, by: \.name).values where Set(group.map(\.backend)).count > 1 {
            problems += 1
            out.line("  " + style.bad("✗") + " \(group[0].name) is loaded twice, in \(group.map(\.backend.displayName).joined(separator: " and "))")
        }
        for backend in [ModelBackend.mlx, .lmstudio] where context.processes.isListening(port: backend.defaultPort) && !running.contains(where: { $0.port == backend.defaultPort && $0.isReachable }) {
            let what = backend == .lmstudio ? "a server with no model loaded, or another program" : "a program that is not mlx_lm.server"
            out.line("  " + style.muted("· port \(backend.defaultPort) (\(backend.displayName)) is in use by \(what)"))
        }
        out.line("")
        if problems == 0 {
            out.line(style.ok("All good."))
            return ExitCode.ok
        }
        let setup = report.missing.contains { !$0.isForClusters } ? style.muted(" 'shawn llm setup' installs what is missing.") : ""
        out.line(style.warn("\(problems) thing\(problems == 1 ? "" : "s") to fix.") + setup)
        return ExitCode.failure
    }
}

struct LLMSetupCommand: BuiltinCommand {
    let name = "llm setup"
    let section = BuiltinSection.models
    let summary = "Check this Mac and install what local models need (safe to re-run)"
    let usage = "[--exo] [--yes] [--dry-run]"
    let details: String? = """
    Lists what is there and asks before it installs anything: mlx-lm, LM Studio, OpenCode, Node.js and Pi. Pi comes from \
    its own installer, pi.dev/install.sh, and 'pi update' updates it. Clusters also need exo, which --exo adds. It \
    downloads no models. 'shawn llm pull <alias>' does that, and so does the Local models \
    screen of the installer app.
    """
    let options = [
        OptionSpec("exo", "Also install exo, for running one model on several Macs"),
        OptionSpec("yes", short: "y", "Install without asking"),
        OptionSpec("dry-run", short: "n", "Show what would happen; install nothing"),
    ]

    func run(_ arguments: [String], context: CLIContext) async -> Int32 {
        let (parsed, code) = parse(arguments, context: context)
        guard let parsed else { return code }
        let style = context.style, out = context.out
        let runtime = LLMRuntime(context: context)
        runtime.reportIssues()
        let report = await LLMReport.print(runtime)
        out.line("")
        let missing = report.missing.filter { !$0.isForClusters || parsed.has("exo") }
        guard !missing.isEmpty else {
            out.line(style.ok("✓") + " nothing to install")
            return next(context)
        }

        let dryRun = parsed.has("dry-run")
        let items = missing.map { program in
            RawItem(map: YAMLMap(program.item.map { YAMLMap.Entry(key: $0.key, value: $0.value) }), source: SourceRef(file: "shawn llm setup"))
        }
        let step = StepConfig(id: "llm-setup", title: "Local models", rawItems: items, file: "shawn llm setup")
        let root = context.configLocation()?.url ?? context.environment.home
        let config = InstallerConfig(root: root, meta: context.lightConfig()?.meta ?? ConfigMeta(schema: ShawnCore.schemaVersion, name: "Dotfiles"),
                                     steps: [step], source: .local(root.path))
        let plan = InstallPlan.build(config: config, registry: context.registry, environment: context.environment)
        guard !plan.hasErrors else {
            for issue in plan.errors { context.fail(issue.message) }
            return ExitCode.failure
        }

        let names = missing.map(\.name).joined(separator: ", ")
        if !dryRun, !parsed.has("yes") {
            guard context.terminal.stdinIsTTY else {
                context.fail("shawn \(name): not installing \(names) without asking. Run it in a terminal, or add --yes")
                return ExitCode.failure
            }
            let question = Question(title: "Install \(names)?", message: plan.allItems.compactMap(\.subtitle).map { "  \($0)" }.joined(separator: "\n"),
                                    options: [.init(id: "yes", label: "Install"), .init(id: "no", label: "Not now", isDefault: true)])
            guard await context.interaction(TerminalInteraction.Options(assumeYes: false, allowPrompts: true)).ask(question) == "yes" else {
                out.line("Nothing was installed.")
                return ExitCode.ok
            }
        }
        let summary = await LLMEngine.run(plan, dryRun: dryRun, context: context)
        if summary.wasCancelled { return ExitCode.interrupted }
        guard summary.failures.isEmpty else { return ExitCode.failure }
        return next(context)
    }

    private func next(_ context: CLIContext) -> Int32 {
        context.out.line(context.style.muted("Next: 'shawn llm list' shows the models, and 'shawn llm pull <alias>' downloads one."))
        return ExitCode.ok
    }
}
