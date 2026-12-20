import Foundation
import ShawnCore

/// The reverse of `shawn add` for what Homebrew installs: `brew uninstall`, then the item's lines go from the
/// step file that declares it.
///
/// The edit is worked out before anything is uninstalled and written after, so a config that cannot be edited
/// uninstalls nothing, and a package Homebrew will not uninstall stays in the config.
struct RemoveCommand: BuiltinCommand {
    let name = "remove"
    let section = BuiltinSection.config
    let summary = "Uninstall a Homebrew package and remove it from the config"
    let usage = "<kind> <name> [--no-uninstall] [--pr] [--dry-run] [--repo PATH]"
    let details: String? = """
    Runs brew uninstall, then deletes the item from the step file that declares it, whichever one that is, keeping \
    the other lines and their comments. The kinds are the ones Homebrew installs: shawn remove cask figma, \
    shawn remove brew ripgrep. If Homebrew refuses, for example because another formula needs this one, the config \
    stays as it is. An app that Homebrew did not install stays on this Mac, and only its line goes. \
    --pr also creates a branch, commits only that change, pushes and opens a pull request.
    """
    let options = [
        OptionSpec("no-uninstall", "Only remove the line; leave the package installed"),
        OptionSpec("pr", "Open a pull request with the change"),
        OptionSpec("dry-run", short: "n", "Show what would happen; change nothing"),
        OptionSpec("repo", value: "PATH", "Use this checkout instead of the one in ~/.config/shawn/config.yaml"),
    ]

    func run(_ arguments: [String], context: CLIContext) async -> Int32 {
        let (parsed, code) = parse(arguments, context: context)
        guard let parsed else { return code }
        let style = context.style
        let dryRun = parsed.has("dry-run")
        let (located, locateCode) = ConfigCheckout.locate(for: "remove", parsed: parsed, context: context)
        guard let checkout = located else { return locateCode }

        let kinds = Self.kinds(in: context.registry)
        let kindList = kinds.map(\.name).joined(separator: ", ")
        guard parsed.positionals.count == 2 else {
            context.fail("shawn remove: needs a kind and a name, e.g. shawn remove \(kinds.last?.name ?? "<kind>") <name>")
            context.err.line("kinds you can remove: \(kindList)")
            return ExitCode.usage
        }
        let package = parsed.positionals[1]
        guard let kind = kinds.first(where: { $0.name == parsed.positionals[0] }) else {
            let hint = Suggest.closest(to: parsed.positionals[0], in: kinds.map(\.name)).map { ". Did you mean '\($0)'?" } ?? ""
            context.fail("shawn remove: can't remove '\(parsed.positionals[0])'\(hint) (kinds you can remove: \(kindList))")
            return ExitCode.usage
        }

        var removal: Removal
        do {
            removal = try Removal.find(package, manager: kind.manager, in: checkout, context: context)
        } catch {
            context.fail("shawn remove: \(error). Nothing was uninstalled")
            return ExitCode.failure
        }
        let flow = PullRequestFlow(repo: GitRepo(root: checkout.root, git: context.git), context: context)
        if parsed.has("pr"), !removal.items.isEmpty {
            let paths = removal.paths(in: checkout)
            guard await flow.isClear(for: paths, command: "remove", change: "removal") else { return ExitCode.failure }
        }

        var installed = InstalledPackages()
        if !parsed.has("no-uninstall") {
            installed = await context.inventory.installed(Set(kinds.map(\.manager)))
            guard installed.available.contains(kind.manager) else {
                context.fail("shawn remove: could not ask Homebrew what is installed. Nothing was removed; --no-uninstall removes only the line")
                return ExitCode.unavailable
            }
        }
        let listedName = Self.installedName(of: package, manager: kind.manager, in: installed)
        if listedName == nil, removal.items.isEmpty {
            let nothing = parsed.has("no-uninstall") ? "the config has no" : "neither Homebrew nor the config has a"
            let hint = Self.suggestion(for: package, kind: kind, kinds: kinds, plan: removal.plan, installed: installed)
            context.fail("shawn remove: \(nothing) \(kind.name) \(package)\(hint)")
            return ExitCode.failure
        }

        if let listedName {
            let request = ProcessRequest(context.environment.brewExecutable, ["uninstall", kind.manager == .cask ? "--cask" : "--formula", listedName],
                                         environment: context.childEnvironment())
            if dryRun {
                context.out.line(style.muted("[dry-run]") + " would run \(request.displayString)")
            } else {
                context.out.line(style.muted("▶ \(request.displayString)"))
                // Attached to the terminal: some casks need sudo, and Homebrew asks for the password itself.
                let status = await context.launcher.interactive(request)
                guard status == 0 else {
                    let kept = removal.items.isEmpty ? "" : ", so it stays in the config. To remove only its line, add --no-uninstall"
                    context.fail("\(package) was not uninstalled\(kept)")
                    return status == ExitCode.interrupted ? ExitCode.interrupted : ExitCode.failure
                }
                context.out.line(style.ok("✓") + " uninstalled \(package)")
            }
        } else if !parsed.has("no-uninstall") {
            if await removal.isInstalledElsewhere(context: context) {
                context.warn("Homebrew did not install \(package) on this Mac, so it stays here. Delete the app yourself if you want it gone")
            } else {
                context.out.line(style.muted("· \(package) is not installed, so there is nothing to uninstall"))
            }
        }

        guard !removal.items.isEmpty else {
            context.out.line(style.muted("· the config has no \(kind.name) \(package), so there is no line to remove"))
            if parsed.has("pr") { context.out.line(style.muted("no pull request needed")) }
            return ExitCode.ok
        }
        let branch = "shawn/remove-\(kind.name)-\(PullRequestFlow.slug(package))"
        if dryRun {
            for item in removal.items {
                context.out.line(style.muted("[dry-run]") + " would remove \(Self.display(item)) from \(item.config.source)")
            }
            if parsed.has("pr") { context.out.line(style.muted("[dry-run]") + " would open a pull request from \(branch)") }
            return ExitCode.ok
        }

        do {
            // Uninstalling can take a while; read the files again so an edit made meanwhile is kept.
            removal = try Removal.find(package, manager: kind.manager, in: checkout, context: context)
            for edit in removal.edits {
                try ConfigEditor.write(edit.text, to: checkout.configRoot.appendingPathComponent(edit.file))
            }
        } catch {
            context.fail("shawn remove: \(error)")
            return ExitCode.failure
        }
        for item in removal.items {
            context.out.line(style.ok("✓") + " removed \(style.accent(Self.display(item))) from \(item.config.source)")
        }
        guard parsed.has("pr") else {
            context.out.line(style.muted("Send it with 'shawn pr' (or run remove with --pr next time)."))
            return ExitCode.ok
        }
        let changes = removal.items.map { "Removes `\(Self.display($0))` from `\(checkout.configPath)/\($0.config.source.file)`." }
        return await flow.open(PullRequestFlow.Plan(
            branchBase: branch,
            paths: removal.paths(in: checkout),
            title: "Remove \(kind.name) \(package)",
            body: changes.joined(separator: "\n") + "\n\nRemoved with `shawn remove` on \(context.environment.hostName)."
        ))
    }

    // MARK: What to remove

    struct Kind: Equatable {
        /// As written in a step file, e.g. `cask`.
        var name: String
        var manager: PackageRef.Manager
    }

    /// The item kinds `brew uninstall` can undo.
    static func kinds(in registry: ActionRegistry) -> [Kind] {
        registry.kinds.compactMap { name in
            guard let manager = PackageKinds.probe(name, registry: registry), [.formula, .cask].contains(manager) else { return nil }
            return Kind(name: name, manager: manager)
        }
    }

    /// The items that declare one package, and the step files without them.
    struct Removal {
        struct Edit {
            /// Relative to the config root, e.g. `steps/04-apps.yaml`.
            var file: String
            /// The whole file, without the items.
            var text: String
        }

        var plan: InstallPlan
        var manager: PackageRef.Manager
        var items: [PlannedItem]
        var edits: [Edit]

        static func find(_ package: String, manager: PackageRef.Manager, in checkout: ConfigCheckout, context: CLIContext) throws -> Removal {
            let config = try ConfigLoader.load(from: checkout.configRoot).config
            let plan = InstallPlan.build(config: config, registry: context.registry, environment: context.environment)
            let items = declarations(of: package, manager: manager, in: plan)
            let edits = try config.steps.map(\.file).compactMap { file -> Edit? in
                let lines = Set(items.filter { $0.config.source.file == file }.compactMap(\.config.source.line))
                guard !lines.isEmpty else { return nil }
                let text = try String(contentsOf: checkout.configRoot.appendingPathComponent(file), encoding: .utf8)
                do {
                    return Edit(file: file, text: try ConfigEditor.remove(itemsAt: lines, from: text))
                } catch let error as ConfigEditError {
                    throw ConfigEditError(message: "\(file): \(error)")
                }
            }
            return Removal(plan: plan, manager: manager, items: items, edits: edits)
        }

        /// Relative to the repo, for git.
        func paths(in checkout: ConfigCheckout) -> [String] {
            edits.map { checkout.configPath + "/" + $0.file }
        }

        /// True when an item's own check finds it on this Mac although Homebrew does not list it (a cask whose `app:`
        /// came from a disk image or from IT).
        func isInstalledElsewhere(context: CLIContext) async -> Bool {
            let missing = items.map { item in
                DriftReport.Missing(ref: PackageRef(manager: manager, name: item.title), source: item.config.source, optional: item.config.optional, itemID: item.id)
            }
            return await !Drift.confirmMissing(DriftReport(missing: missing), plan: plan, environment: context.environment).installedElsewhere.isEmpty
        }
    }

    /// Every item, in any step file, that declares the package. `aerospace` also finds `nikitabobko/tap/aerospace`,
    /// but a name typed with its tap never finds the same name from another tap.
    static func declarations(of package: String, manager: PackageRef.Manager, in plan: InstallPlan) -> [PlannedItem] {
        plan.allItems.filter { item in
            guard let ref = (item.action as? any PackageProviding)?.packageRef, ref.manager == manager else { return false }
            if package.contains("/"), ref.name.contains("/") { return ref.name.lowercased() == package.lowercased() }
            return Drift.key(manager, ref.name) == Drift.key(manager, package)
        }
    }

    /// The package's name as Homebrew lists it (with its tap, unless it is Homebrew's own), or nil when it is not installed.
    static func installedName(of package: String, manager: PackageRef.Manager, in installed: InstalledPackages) -> String? {
        let names = manager == .cask ? installed.casks : installed.formulae
        if let exact = names.first(where: { $0.lowercased() == package.lowercased() }) { return exact }
        return package.contains("/") ? nil : names.first { Drift.key(manager, $0) == package.lowercased() }
    }

    /// The same name under the other kind, or the closest name of this kind.
    static func suggestion(for package: String, kind: Kind, kinds: [Kind], plan: InstallPlan, installed: InstalledPackages) -> String {
        let other = kinds.first { other in
            other != kind && (installedName(of: package, manager: other.manager, in: installed) != nil
                              || !declarations(of: package, manager: other.manager, in: plan).isEmpty)
        }
        if let other { return ". Did you mean 'shawn remove \(other.name) \(package)'?" }
        let declared = plan.allItems.compactMap { ($0.action as? any PackageProviding)?.packageRef }.filter { $0.manager == kind.manager }.map(\.name)
        let names = Set((declared + (kind.manager == .cask ? installed.casks : installed.formulae)).map { Drift.key(kind.manager, $0) })
        return Suggest.closest(to: package, in: Array(names)).map { ". Did you mean '\($0)'?" } ?? ""
    }

    /// The item's first line, e.g. `- cask: figma`.
    static func display(_ item: PlannedItem) -> String {
        ConfigEditor.itemLines(kind: item.config.kind, value: item.config.value.string ?? "", options: [], indent: "")[0]
    }
}
