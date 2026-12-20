import Foundation
import ShawnCore
import XCTest
@testable import ShawnCLIKit

final class RemoveTests: XCTestCase {
    private let apps = "id: apps\ntitle: Apps\nitems:\n  # browsers\n  - cask: firefox\n    app: Firefox.app\n  - cask: figma     # drawing\n    app: Figma.app\n    note: work\n"
        + "  - cask: nikitabobko/tap/aerospace\n\n  # the App Store\n  - mas: 937984704\n    name: Amphetamine\n"
    private let packages = "id: packages\ntitle: Packages\nitems:\n  - brew: eza\n  - brew: ripgrep\n"
    private let appsPath = "installer/config/steps/04-apps.yaml"

    private struct Setup {
        let harness: Harness
        let checkout: URL
        let git: FakeGit
        var brewRuns: [String] { harness.events.all.filter { $0.hasPrefix("interactive: ") } }
        var out: String { harness.out.plain }
        var err: String { harness.err.plain }

        func step(_ name: String) -> String {
            (try? String(contentsOf: checkout.appendingPathComponent("installer/config/steps/\(name)"), encoding: .utf8)) ?? ""
        }
    }

    private func makeSetup(casks: [String] = [], formulae: [String] = [], homebrew: Bool = true, stagedFiles: String = "", fileChanges: String = "",
                           steps: [String: String] = [:]) -> Setup {
        let sandbox = Sandbox()
        let checkout = sandbox.directory.url.appendingPathComponent("dotfiles")
        makeConfig(in: sandbox.directory, at: "dotfiles/installer/config", steps: ["03-packages.yaml": packages, "04-apps.yaml": apps].merging(steps) { $1 })
        try! FileManager.default.createDirectory(at: checkout.appendingPathComponent(".git"), withIntermediateDirectories: true)
        sandbox.directory.write("home/.config/shawn/config.yaml", "dotfiles_repo: \(checkout.path)\nconfig_path: installer/config\n")
        sandbox.shim("gh", "echo should not run for real >&2; exit 1")
        let git = FakeGit()
        git.answer(["diff", "--cached", "--name-only"], stdout: stagedFiles)
        git.answer(["status", "--porcelain"], stdout: fileChanges)
        git.answer(["symbolic-ref"], stdout: "master")
        git.answer(["rev-parse", "--verify", "-q"], exit: 1)
        var installed = InstalledPackages()
        installed.casks = casks
        installed.formulae = formulae
        if homebrew { installed.available = [.formula, .cask] }
        let harness = Harness(sandbox: sandbox) {
            $0.git = git
            $0.inventory = FakeInventory(packages: installed)
        }
        harness.launcher.respond("pr create", stdout: "https://github.com/tester/dotfiles/pull/9\n")
        return Setup(harness: harness, checkout: checkout, git: git)
    }

    func testUninstallsAndRemovesTheItemAndNothingElse() async {
        let setup = makeSetup(casks: ["figma", "firefox"])
        let code = await setup.harness.run(["--no-update", "remove", "cask", "figma"])
        XCTAssertEqual(code, 0, setup.err)
        XCTAssertEqual(setup.brewRuns, ["interactive: brew uninstall --cask figma"])
        XCTAssertEqual(setup.step("04-apps.yaml"), apps.replacingOccurrences(of: "  - cask: figma     # drawing\n    app: Figma.app\n    note: work\n", with: ""))
        XCTAssertEqual(setup.step("03-packages.yaml"), packages)
        XCTAssertTrue(setup.out.contains("✓ uninstalled figma"), setup.out)
        XCTAssertTrue(setup.out.contains("✓ removed - cask: figma from steps/04-apps.yaml:7"), setup.out)
        XCTAssertTrue(setup.out.contains("Send it with 'shawn pr'"), setup.out)
        XCTAssertTrue(setup.git.commandLines.isEmpty, "no --pr: git is not touched")
    }

    func testRemovesAFormulaFromItsOwnStepFile() async {
        let setup = makeSetup(formulae: ["eza", "ripgrep"])
        let code = await setup.harness.run(["--no-update", "remove", "brew", "ripgrep"])
        XCTAssertEqual(code, 0, setup.err)
        XCTAssertEqual(setup.brewRuns, ["interactive: brew uninstall --formula ripgrep"])
        XCTAssertEqual(setup.step("03-packages.yaml"), "id: packages\ntitle: Packages\nitems:\n  - brew: eza\n")
        XCTAssertEqual(setup.step("04-apps.yaml"), apps)
    }

    func testPullRequestHoldsOnlyTheRemoval() async throws {
        let setup = makeSetup(casks: ["figma"])
        let code = await setup.harness.run(["--no-update", "remove", "cask", "figma", "--pr"])
        XCTAssertEqual(code, 0, setup.err)
        let lines = setup.git.commandLines
        XCTAssertTrue(lines.contains("switch -c shawn/remove-cask-figma"), lines.joined(separator: "\n"))
        XCTAssertTrue(lines.contains("commit -q -m Remove cask figma -- \(appsPath)"), lines.joined(separator: "\n"))
        XCTAssertEqual(lines.last, "switch -q master")
        let gh = try XCTUnwrap(setup.harness.launcher.requests.first { $0.arguments.first == "pr" })
        XCTAssertTrue(gh.arguments.contains("Removes `- cask: figma` from `\(appsPath)`.\n\nRemoved with `shawn remove` on Sandbox Mac."), gh.arguments.joined(separator: "\n"))
        XCTAssertTrue(setup.out.contains("pull request: https://github.com/tester/dotfiles/pull/9"), setup.out)
    }

    /// --pr is refused before anything is uninstalled.
    func testPullRequestRefusalsUninstallNothing() async {
        let staged = makeSetup(casks: ["figma"], stagedFiles: "README.md\0")
        let stagedCode = await staged.harness.run(["--no-update", "remove", "cask", "figma", "--pr"])
        XCTAssertEqual(stagedCode, 1)
        XCTAssertTrue(staged.err.contains("shawn remove --pr: the checkout has other staged changes (README.md)"), staged.err)

        let changed = makeSetup(casks: ["figma"], fileChanges: " M \(appsPath)\0")
        let changedCode = await changed.harness.run(["--no-update", "remove", "cask", "figma", "--pr"])
        XCTAssertEqual(changedCode, 1)
        XCTAssertTrue(changed.err.contains("shawn remove --pr: steps/04-apps.yaml already has uncommitted changes"), changed.err)
        for setup in [staged, changed] {
            XCTAssertEqual(setup.brewRuns, [])
            XCTAssertEqual(setup.step("04-apps.yaml"), apps)
        }
    }

    /// Homebrew refuses (another formula needs it) or Ctrl-C: the package is still there, so its line is too.
    func testAFailedUninstallLeavesTheConfigAlone() async {
        let refused = makeSetup(formulae: ["ripgrep"])
        refused.harness.launcher.interactiveStatuses["brew"] = 1
        let code = await refused.harness.run(["--no-update", "remove", "brew", "ripgrep", "--pr"])
        XCTAssertEqual(code, 1)
        XCTAssertTrue(refused.err.contains("ripgrep was not uninstalled, so it stays in the config. To remove only its line, add --no-uninstall"), refused.err)
        XCTAssertEqual(refused.step("03-packages.yaml"), packages)
        XCTAssertFalse(refused.git.commandLines.contains { $0.hasPrefix("switch") })

        let stopped = makeSetup(formulae: ["ripgrep"])
        stopped.harness.launcher.interactiveStatuses["brew"] = 130
        let stoppedCode = await stopped.harness.run(["--no-update", "remove", "brew", "ripgrep"])
        XCTAssertEqual(stoppedCode, 130)
        XCTAssertEqual(stopped.step("03-packages.yaml"), packages)
    }

    func testDryRunChangesNothing() async {
        let setup = makeSetup(casks: ["figma"])
        let code = await setup.harness.run(["--no-update", "remove", "cask", "figma", "--dry-run", "--pr"])
        XCTAssertEqual(code, 0, setup.err)
        XCTAssertEqual(setup.out, """
        [dry-run] would run brew uninstall --cask figma
        [dry-run] would remove - cask: figma from steps/04-apps.yaml:7
        [dry-run] would open a pull request from shawn/remove-cask-figma

        """)
        XCTAssertEqual(setup.brewRuns, [])
        XCTAssertEqual(setup.step("04-apps.yaml"), apps)
    }

    func testNoUninstallOnlyRemovesTheLine() async {
        let setup = makeSetup(casks: ["figma"], homebrew: false)
        let code = await setup.harness.run(["--no-update", "remove", "cask", "figma", "--no-uninstall"])
        XCTAssertEqual(code, 0, setup.err)
        XCTAssertEqual(setup.brewRuns, [])
        XCTAssertFalse(setup.step("04-apps.yaml").contains("figma"))
    }

    func testInstalledButNotInTheConfig() async {
        let setup = makeSetup(casks: ["warp"])
        let code = await setup.harness.run(["--no-update", "remove", "cask", "warp", "--pr"])
        XCTAssertEqual(code, 0, setup.err)
        XCTAssertEqual(setup.brewRuns, ["interactive: brew uninstall --cask warp"])
        XCTAssertTrue(setup.out.contains("the config has no cask warp, so there is no line to remove\nno pull request needed"), setup.out)
        XCTAssertEqual(setup.step("04-apps.yaml"), apps)
    }

    func testInTheConfigButNotInstalled() async {
        let setup = makeSetup()
        let code = await setup.harness.run(["--no-update", "remove", "cask", "figma"])
        XCTAssertEqual(code, 0, setup.err)
        XCTAssertEqual(setup.brewRuns, [])
        XCTAssertTrue(setup.out.contains("figma is not installed, so there is nothing to uninstall"), setup.out)
        XCTAssertFalse(setup.step("04-apps.yaml").contains("figma"))
    }

    /// An app from a disk image or from IT is not Homebrew's to delete.
    func testAnAppHomebrewDidNotInstallStays() async throws {
        let setup = makeSetup()
        let app = setup.harness.sandbox.environment.applicationsDirectory.appendingPathComponent("Figma.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let code = await setup.harness.run(["--no-update", "remove", "cask", "figma"])
        XCTAssertEqual(code, 0, setup.err)
        XCTAssertEqual(setup.brewRuns, [])
        XCTAssertTrue(setup.err.contains("Homebrew did not install figma on this Mac, so it stays here"), setup.err)
        XCTAssertTrue(FileManager.default.fileExists(atPath: app.path))
        XCTAssertFalse(setup.step("04-apps.yaml").contains("figma"))
    }

    func testTapNames() async {
        // The short name finds the tapped package; Homebrew gets the name it lists.
        let short = makeSetup(casks: ["nikitabobko/tap/aerospace"])
        let shortCode = await short.harness.run(["--no-update", "remove", "cask", "aerospace"])
        XCTAssertEqual(shortCode, 0, short.err)
        XCTAssertEqual(short.brewRuns, ["interactive: brew uninstall --cask nikitabobko/tap/aerospace"])
        XCTAssertFalse(short.step("04-apps.yaml").contains("aerospace"))

        // The same name from another tap is another package.
        let other = makeSetup(casks: ["nikitabobko/tap/aerospace"])
        let otherCode = await other.harness.run(["--no-update", "remove", "cask", "someone/tap/aerospace"])
        XCTAssertEqual(otherCode, 1)
        XCTAssertEqual(other.brewRuns, [])
        XCTAssertEqual(other.step("04-apps.yaml"), apps)
    }

    /// Left in one of them, the next 'shawn install' would bring it back.
    func testRemovesEveryDeclaration() async {
        let setup = makeSetup(casks: ["figma"], steps: ["11-more.yaml": "id: more\ntitle: More\nitems:\n  - cask: figma\n    optional: true\n"])
        let code = await setup.harness.run(["--no-update", "remove", "cask", "figma", "--pr"])
        XCTAssertEqual(code, 0, setup.err)
        XCTAssertEqual(setup.step("11-more.yaml"), "id: more\ntitle: More\nitems: []\n")
        XCTAssertFalse(setup.step("04-apps.yaml").contains("figma"))
        XCTAssertTrue(setup.git.commandLines.contains("add -- \(appsPath) installer/config/steps/11-more.yaml"), setup.git.commandLines.joined(separator: "\n"))
    }

    func testMistakes() async {
        func fails(_ arguments: [String], _ code: Int32, _ message: String, homebrew: Bool = true, line: UInt = #line) async {
            let setup = makeSetup(casks: ["figma", "warp"], formulae: ["ripgrep"], homebrew: homebrew)
            let result = await setup.harness.run(["--no-update", "remove"] + arguments)
            XCTAssertEqual(result, code, line: line)
            XCTAssertTrue(setup.err.contains(message), setup.err, line: line)
            XCTAssertEqual(setup.brewRuns, [], line: line)
            XCTAssertEqual(setup.step("04-apps.yaml"), apps, line: line)
        }
        await fails(["cask"], 64, "needs a kind and a name, e.g. shawn remove cask <name>\nkinds you can remove: brew, cask")
        await fails(["caks", "figma"], 64, "can't remove 'caks'. Did you mean 'cask'? (kinds you can remove: brew, cask)")
        await fails(["mas", "937984704"], 64, "can't remove 'mas'")
        await fails(["cask", "figma", "--zpa"], 64, "unknown option --zpa")
        await fails(["cask", "fimga"], 1, "neither Homebrew nor the config has a cask fimga. Did you mean 'figma'?")
        await fails(["brew", "warp"], 1, "neither Homebrew nor the config has a brew warp. Did you mean 'shawn remove cask warp'?")
        await fails(["cask", "warp", "--no-uninstall"], 1, "the config has no cask warp")
        await fails(["cask", "figma"], 69, "could not ask Homebrew what is installed. Nothing was removed", homebrew: false)
    }

    func testNeedsACheckout() async {
        let harness = Harness()
        let code = await harness.run(["--no-update", "remove", "cask", "figma"])
        XCTAssertEqual(code, 64)
        XCTAssertTrue(harness.err.plain.contains("shawn remove: needs a checkout"), harness.err.plain)
    }

    /// A step file that does not load stops the command before Homebrew runs.
    func testABrokenConfigUninstallsNothing() async {
        let setup = makeSetup(casks: ["figma"], steps: ["04-apps.yaml": "id: apps\ntitle: Apps\nitems:\n  - cask: figma\n    app: [unclosed\n"])
        let code = await setup.harness.run(["--no-update", "remove", "cask", "figma"])
        XCTAssertEqual(code, 1)
        XCTAssertEqual(setup.brewRuns, [])
        XCTAssertTrue(setup.err.contains("Nothing was uninstalled"), setup.err)
    }

    /// What 'shawn add' writes, 'shawn remove' takes out again, byte for byte.
    func testUndoesAdd() async {
        let setup = makeSetup(casks: ["raycast"])
        setup.harness.sandbox.directory.write("dotfiles/installer/config/cli.yaml", "add:\n  cask: steps/04-apps.yaml\ncommands: {}\n")
        let added = await setup.harness.run(["--no-update", "add", "cask", "raycast", "--app", "Raycast.app", "--no-install"])
        XCTAssertEqual(added, 0, setup.err)
        XCTAssertTrue(setup.step("04-apps.yaml").contains("  - cask: raycast\n    app: Raycast.app\n"))
        let removed = await setup.harness.run(["--no-update", "remove", "cask", "raycast"])
        XCTAssertEqual(removed, 0, setup.err)
        XCTAssertEqual(setup.step("04-apps.yaml"), apps)
    }

    /// Homebrew's two questions are asked; mas and npm are left alone.
    func testInventoryAsksOnlyForTheManagersNamed() async throws {
        let sandbox = Sandbox()
        let brew = URL(fileURLWithPath: sandbox.environment.brewExecutable)
        try FileManager.default.createDirectory(at: brew.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: brew)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: brew.path)
        sandbox.shim("mas", "exit 0")
        sandbox.shim("npm", "exit 0")
        let launcher = FakeLauncher()
        launcher.respond("list --cask", stdout: "figma\nnikitabobko/tap/aerospace\n")
        let installed = await BrewInventory(launcher: launcher, environment: sandbox.environment).installed([.cask])
        XCTAssertEqual(installed.casks, ["figma", "nikitabobko/tap/aerospace"])
        XCTAssertEqual(installed.available, [.cask])
        XCTAssertEqual(launcher.requests.map(\.arguments), [["list", "--cask", "--full-name", "-1"]])
    }
}
