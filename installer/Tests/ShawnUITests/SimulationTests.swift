import Foundation
import ShawnCore
import ShawnLLM
import ShawnFun
import ShawnSync
import XCTest
@testable import ShawnUI

/// Answers prompts from a script, for driving the simulation through the real engine.
private struct ScriptedInteraction: UserInteraction {
    var passwords: [String?] = ["secret"]
    var answer: (@Sendable (Question) -> String)?
    /// Replies to the text sheet; without it, the offered answer is taken.
    var text: (@Sendable (TextRequest) -> String?)?

    func requestAdminPassword(reason: String, attempt: Int, lastError: String?) async -> String? {
        attempt <= passwords.count ? passwords[attempt - 1] : nil
    }

    func ask(_ question: Question) async -> String {
        answer?(question) ?? question.defaultOptionID
    }

    func askText(_ request: TextRequest) async -> String? {
        guard let text else { return request.defaultValue }
        return text(request)
    }
}

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [InstallEvent] = []

    func add(_ event: InstallEvent) { lock.withLock { events.append(event) } }
    var all: [InstallEvent] { lock.withLock { events } }

    var finalStatuses: [String: ItemStatus] {
        var statuses: [String: ItemStatus] = [:]
        for case .itemStatus(let id, let status) in all { statuses[id] = status }
        return statuses
    }
}

final class SimulationTests: XCTestCase {
    private func loadSimulation(timeScale: Double = 1) throws -> (ResolvedConfig, SystemEnvironment, TempDirectory) {
        let directory = makeTempDirectory()
        let root = try SimulationConfig.write(into: directory.url)
        let environment = try Simulation.makeEnvironment(root: directory.url.appendingPathComponent("machine"))
        let resolved = try ConfigResolver.load(directory: root, source: .local(root.path),
                                               registry: Simulation.makeRegistry(timeScale: timeScale), environment: environment)
        return (resolved, environment, directory)
    }

    func testSimulationConfigLoadsAndPlansWithZeroIssues() throws {
        let (resolved, _, _) = try loadSimulation()
        XCTAssertEqual(resolved.plan.issues, [], resolved.plan.issues.map(\.description).joined(separator: "\n"))
        let fun = FunConfig.load(from: resolved.config)
        XCTAssertEqual(fun.issues, [], fun.issues.map(\.description).joined(separator: "\n"))
        XCTAssertEqual(fun.fun.speaker, "lumpy")
        XCTAssertNotNil(fun.fun.sprites[fun.fun.speaker])
        for moment in Moment.allCases {
            XCTAssertNotNil(fun.fun.moments[moment], "simulation has a line for \(moment.rawValue)")
        }
        for step in resolved.config.steps {
            guard let mascot = step.mascot else { continue }
            XCTAssertNotNil(fun.fun.sprites[mascot], "\(step.id) mascot \(mascot)")
            guard mascot != fun.fun.speaker else { continue }
            XCTAssertNotNil(fun.fun.voices[mascot], "\(step.id) mascot \(mascot) has a voice")
            for moment in Moment.stepMoments {
                XCTAssertEqual(fun.fun.speakerID(for: moment, stepID: step.id, mascot: mascot), mascot,
                               "\(mascot) speaks at \(moment.rawValue) during \(step.id)")
            }
            // The step file's quips stay where they are and become the mascot's own lines for its step.
            XCTAssertEqual(Array(fun.fun.stepLines(step.id, mascot: mascot).prefix(step.quips.count)), step.quips, step.id)
            XCTAssertTrue(Set(fun.fun.stepQuips[step.id] ?? []).isDisjoint(with: step.quips), "\(step.id): the quips are not the narrator's")
        }
    }

    func testPlaceholderVoicesFollowTheTextRules() {
        var seen = Set<String>()
        for voice in SimulationConfig.voices {
            XCTAssertEqual(Set(voice.lines.keys), Set(Moment.stepMoments), "\(voice.id) has a line for every step moment")
            for line in voice.lines.values {
                XCTAssertLessThan(line.count, 90, line)
                XCTAssertEqual(line, line.trimmingCharacters(in: .whitespaces), line)
                XCTAssertNil(line.rangeOfCharacter(from: CharacterSet(charactersIn: "\"\\{}\u{2014}\u{2013}\u{2018}\u{2019}\u{201C}\u{201D}")),
                             "\(line): no double quotes, backslashes, braces, dashes or curly quotes")
                XCTAssertTrue(seen.insert(line).inserted, "\(line) is said only once")
            }
        }
    }

    func testSimulationExercisesEveryKindAndSelectionCase() throws {
        let (resolved, _, _) = try loadSimulation()
        let plan = resolved.plan
        XCTAssertEqual(Set(plan.allItems.map(\.config.kind)), Set(Simulation.makeRegistry().kinds), "every simulated kind is used")
        XCTAssertTrue(plan.steps.contains { !$0.config.enabledByDefault }, "a step that is off by default")
        XCTAssertTrue(plan.allItems.contains { $0.config.optional }, "an optional item")
        XCTAssertTrue(plan.allItems.contains { $0.config.note != nil }, "an item with a note")
        XCTAssertTrue(plan.steps.contains { $0.config.mascot == nil }, "a step without a mascot")
        XCTAssertGreaterThan(Selection.defaults(for: plan).enabledItems(in: plan).count, 10)
    }

    func testPlaceholderSpritesStayWithinThirtyTwoPixelsAndAnimate() throws {
        let (resolved, _, _) = try loadSimulation()
        let sprites = FunConfig.load(from: resolved.config).fun.sprites
        XCTAssertGreaterThanOrEqual(sprites.count, 5)
        for sprite in sprites.values {
            XCTAssertLessThanOrEqual(sprite.width, 32, sprite.id)
            XCTAssertLessThanOrEqual(sprite.height, 32, sprite.id)
            XCTAssertGreaterThanOrEqual(sprite.frames.count, 2, sprite.id)
            XCTAssertFalse(SpriteLayout.runs(in: sprite.frames[0]).isEmpty, "\(sprite.id) draws something")
        }
        XCTAssertTrue(sprites.values.contains { $0.width == 32 && $0.height == 32 }, "one sprite is the maximum size")
    }

    func testHeaderRowsAllHaveTheSameWidth() {
        let rows = SimulationConfig.header.split(separator: "\n").map(\.count)
        XCTAssertEqual(rows.count, 6)
        XCTAssertEqual(Set(rows).count, 1, "\(rows)")
        for (letter, glyph) in SimulationConfig.glyphs {
            XCTAssertEqual(glyph.count, 6, letter)
            XCTAssertEqual(Set(glyph.map(\.count)).count, 1, "glyph \(letter) rows differ in width")
        }
    }

    func testRunningTheSimulationThroughTheEngineProducesEveryOutcome() async throws {
        let (resolved, environment, _) = try loadSimulation(timeScale: 0)
        let plan = resolved.plan
        let engine = InstallEngine(plan: plan, environment: environment, options: RunOptions(dryRun: true),
                                   interaction: ScriptedInteraction())
        let log = EventLog()
        let summary = await engine.run(selection: .defaults(for: plan)) { log.add($0) }

        let statuses = log.finalStatuses
        func status(_ title: String) -> ItemStatus? {
            plan.allItems.first { $0.title == title }.flatMap { statuses[$0.id] }
        }
        XCTAssertEqual(status("Git email"), .done(nil), "nobody to ask, so the offered answer is taken")
        XCTAssertEqual(status("Xcode Command Line Tools"), .alreadyDone("already installed"))
        XCTAssertEqual(status("Package manager"), .done(nil), "the simulated password check accepts any password")
        XCTAssertEqual(status("Helper for older Macs"), .skipped("not needed on this Mac"))
        XCTAssertEqual(status("neovim"), .disabled, "optional items stay off")
        XCTAssertEqual(status("Screen saver"), .disabled, "the step that is off by default")
        XCTAssertEqual(status("Sign in to GitHub"), .done("signed in"))
        if case .needsAttention? = status("Allow Accessibility for Hammerspoon") {} else { XCTFail("manual item needs attention") }
        guard case .failed(let message)? = status("Lumpy Space Radio") else { return XCTFail("the failing item failed") }
        XCTAssertTrue(message.contains("No Cask with this name exists"), message)
        XCTAssertTrue(message.contains("brew search lumpy"), "the hint is part of the message: \(message)")

        XCTAssertEqual(summary.failures.count, 1)
        XCTAssertEqual(summary.followUps.count, 2)
        XCTAssertTrue(summary.wasDryRun)
        XCTAssertNil(summary.logFile, "a sandboxed dry run writes no log file")

        let lines = log.all.compactMap { event -> LogLine? in
            if case .log(let line) = event { return line }
            return nil
        }
        XCTAssertTrue(lines.contains { $0.isProgress && $0.text.contains("%") }, "progress frames stream through")
        XCTAssertTrue(lines.contains { $0.style == .stderr && $0.text.hasPrefix("Warning:") }, "stderr streams through")
        XCTAssertTrue(lines.contains { $0.style == .command && $0.text == "$ brew install --formula ripgrep" })
        XCTAssertTrue(lines.contains { $0.style == .stdout && $0.text.contains("Pouring fd") })
        let codes = log.all.compactMap { event -> String? in
            if case .attention(_, let attention?) = event { return attention.code }
            return nil
        }
        XCTAssertEqual(codes, ["LUMP-5PCE"])
    }

    func testSimulatedAdminRetriesAfterAWrongPasswordAndFailsWhenDeclined() async throws {
        let (resolved, environment, _) = try loadSimulation(timeScale: 0)
        let plan = resolved.plan
        let selection = Selection.only(steps: ["bootstrap"], in: plan)

        let retry = InstallEngine(plan: plan, environment: environment, options: RunOptions(dryRun: true),
                                  interaction: ScriptedInteraction(passwords: ["", "second try"]))
        let retried = EventLog()
        _ = await retry.run(selection: selection) { retried.add($0) }
        let admin = try XCTUnwrap(plan.allItems.first { $0.title == "Package manager" })
        XCTAssertEqual(retried.finalStatuses[admin.id], .done(nil))

        let decline = InstallEngine(plan: plan, environment: environment, options: RunOptions(dryRun: true),
                                    interaction: ScriptedInteraction(passwords: [nil]))
        let declined = EventLog()
        _ = await decline.run(selection: selection) { declined.add($0) }
        guard case .failed(let message)? = declined.finalStatuses[admin.id] else { return XCTFail("declining fails the item") }
        XCTAssertTrue(message.contains("administrator password was not provided"), message)
    }

    func testAnsweringTheQuestionWithTheOtherOptionSkips() async throws {
        let (resolved, environment, _) = try loadSimulation(timeScale: 0)
        let plan = resolved.plan
        let selection = Selection.only(steps: ["apps"], in: plan)
        let engine = InstallEngine(plan: plan, environment: environment, options: RunOptions(dryRun: true),
                                   interaction: ScriptedInteraction(answer: { $0.options[1].id }))
        let log = EventLog()
        _ = await engine.run(selection: selection) { log.add($0) }
        let item = try XCTUnwrap(plan.allItems.first { $0.title == "Amphetamine" })
        guard case .skipped(let reason)? = log.finalStatuses[item.id] else { return XCTFail("expected skipped") }
        XCTAssertTrue(reason.contains("Skip App Store apps"), reason)
    }

    func testSkippingTheSimulatedTextQuestionLeavesItWaiting() async throws {
        let (resolved, environment, _) = try loadSimulation(timeScale: 0)
        let plan = resolved.plan
        let engine = InstallEngine(plan: plan, environment: environment, options: RunOptions(dryRun: true),
                                   interaction: ScriptedInteraction(text: { _ in nil }))
        let log = EventLog()
        _ = await engine.run(selection: .only(steps: ["bootstrap"], in: plan)) { log.add($0) }
        let item = try XCTUnwrap(plan.allItems.first { $0.title == "Git email" })
        XCTAssertEqual(log.finalStatuses[item.id], .needsAttention("waiting for an answer: Your email address for Git commits"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: AnswerStore(environment: environment).url.path))
    }

    /// STOP while the simulation's text sheet is up stops the run. The Git email item ends as stopped, not as waiting
    /// for an answer, as a real run's question does.
    @MainActor
    func testStopAtTheSimulatedTextSheetStopsTheItem() async throws {
        let directory = makeTempDirectory()
        let model = try SnapshotCommand.makeSimulationModel(options: LaunchOptions(), scratch: directory.url, mode: .simulation,
                                                            timeScale: 0.001)
        model.start()
        try await waitUntil { model.activePrompt?.textRequest != nil }
        model.stop()
        try await waitUntil(timeout: 10) { model.phase == .finished }
        let item = try XCTUnwrap(model.plan?.allItems.first { $0.title == "Git email" })
        XCTAssertEqual(model.status(of: item), .cancelled)
        XCTAssertEqual(model.outcome, .stopped)
    }

    /// `--simulate` end to end: the model drives the real engine over the simulated kinds, and the test
    /// answers the password and question sheets the way a person would.
    @MainActor
    func testSimulateModeRunsToTheEndThroughTheModel() async throws {
        let directory = makeTempDirectory()
        let recorder = DesktopRecorder()
        let model = try SnapshotCommand.makeSimulationModel(options: LaunchOptions(), scratch: directory.url, mode: .simulation,
                                                            timeScale: 0.001)
        model.desktop = recorder.actions
        XCTAssertFalse(model.dryRun, "the DRY RUN toggle is the person's choice, even in the simulation")
        model.start()
        XCTAssertFalse(model.runIsDryRun)

        var answered: [String] = []
        let deadline = Date().addingTimeInterval(30)
        while model.phase != .finished, Date() < deadline {
            if let prompt = model.activePrompt {
                switch prompt.kind {
                case .password:
                    answered.append("password")
                    model.submitPassword("anything at all")
                case .question(let question, _):
                    answered.append("question")
                    model.answer(optionID: question.defaultOptionID)
                case .text(let request, _):
                    // First a reply the format turns down, then Return on the offered answer.
                    answered.append("text \(request.attempt)")
                    model.submitText(request.attempt == 1 ? "lumpy at example dot com" : "")
                }
            }
            if model.attention != nil { answered.append("attention") }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertEqual(model.phase, .finished)
        XCTAssertEqual(model.outcome, .failures(1))
        XCTAssertEqual(model.failures.map(\.item.title), ["Lumpy Space Radio"])
        XCTAssertTrue(answered.contains("password") && answered.contains("question"), "\(answered)")
        XCTAssertEqual(Array(answered.prefix(3)), ["text 1", "text 2", "password"],
                       "the text sheet comes first, as in a real run, and asks again after a reply it turned down")
        XCTAssertTrue(model.log.entries.contains { $0.text == "Answer: lumpy@example.com (simulated: not saved)" })
        let answers = AnswerStore(environment: model.environment).url
        XCTAssertTrue(answers.path.hasPrefix(directory.url.path), "the simulation's answers file would be in its scratch folder")
        XCTAssertFalse(FileManager.default.fileExists(atPath: answers.path), "and the simulation writes none")
        XCTAssertEqual(model.followUps.count, 2)
        XCTAssertTrue(recorder.copied.isEmpty && recorder.opened.isEmpty, "the simulation never copies or opens by itself")
        XCTAssertTrue(model.log.entries.contains { $0.isProgress == false && $0.text.contains("100.0%") }, "progress frames ended in a final line")
        XCTAssertTrue(model.notes.first?.hasPrefix("Simulation:") == true)
    }

    @MainActor
    func testSnapshotScriptPutsTheModelInEveryState() throws {
        let options = LaunchOptions()
        for state in SnapshotState.allCases {
            let directory = makeTempDirectory()
            let model = try SnapshotCommand.makeSimulationModel(options: options, scratch: directory.url, mode: .snapshot,
                                                                configureNow: state != .loading)
            SnapshotScript.apply(state, to: model)
            switch state {
            case .loading: XCTAssertEqual(model.phase, .loading)
            case .welcome: XCTAssertEqual(model.phase, .welcome)
            case .models:
                XCTAssertEqual(model.phase, .models)
                XCTAssertEqual(model.pickedModels.count, 2)
                XCTAssertEqual(model.steps.last?.id, ModelChoices.stepID)
            case .customize:
                XCTAssertEqual(model.phase, .customize)
                XCTAssertFalse(model.steps.flatMap(\.items).contains { !$0.enabledByDefault && model.isEnabled($0) },
                               "the sheet says optional items start unchecked, so none is checked")
            case .running:
                XCTAssertEqual(model.phase, .running)
                XCTAssertNotNil(model.currentItem)
                XCTAssertTrue(model.log.entries.contains { $0.itemID == model.currentItemID && $0.kind != .header }, "its output is on screen")
                XCTAssertEqual(model.elapsed(at: model.now()), 192, accuracy: 0.5, "a fixed clock keeps snapshots stable")
            case .ask:
                let request = try XCTUnwrap(model.activePrompt?.textRequest)
                XCTAssertEqual(model.phase, .running)
                XCTAssertNil(model.currentItem, "a run asks its questions before any item")
                XCTAssertNotNil(request.defaultValue, "the sheet shows an offered answer")
                XCTAssertEqual(request.attempt, 1)
                XCTAssertNil(request.lastError, "a first try has nothing to explain")
                XCTAssertEqual(model.quipMoment, .question)
            case .askAgain:
                let request = try XCTUnwrap(model.activePrompt?.textRequest)
                XCTAssertNil(model.currentItem)
                XCTAssertNotNil(request.defaultValue)
                XCTAssertEqual(request.attempt, 2)
                XCTAssertEqual(request.lastError, AnswerFormat.email.problem(with: "x"), "the engine's own reason")
            case .password, .passwordAgain:
                guard case .password(let request, _)? = model.activePrompt?.kind else { XCTFail("no password sheet"); continue }
                XCTAssertNil(model.currentItem, "a run asks for the password before its first step")
                XCTAssertEqual(model.elapsed(at: model.now()), 0, accuracy: 0.5)
                XCTAssertEqual(request.reason, "Some steps need administrator rights (Homebrew, system installers).", "the engine's own reason")
                XCTAssertEqual(request.attempt, state == .password ? 1 : 2)
                XCTAssertEqual(request.lastError, state == .password ? nil : "That password was not accepted.",
                               "a first try has nothing to explain")
            case .question: XCTAssertEqual(model.activePrompt?.isPassword, false)
            case .attention: XCTAssertEqual(model.attention?.attention.code, SnapshotScript.sampleAttention.code)
            case .finished: XCTAssertEqual(model.outcome, .success)
            case .failed:
                XCTAssertEqual(model.outcome, .failures(2))
                XCTAssertEqual(model.summary?.failures.count, 2, "the summary and the item rows agree")
            case .stopped:
                XCTAssertEqual(model.outcome, .stopped)
                XCTAssertTrue(model.failures.isEmpty)
                XCTAssertEqual(model.itemStatuses.values.filter { $0 == .cancelled }.count, 1, "one item was interrupted")
                XCTAssertEqual(model.stepStatuses.values.filter { $0 == .stopped }.count, 1, "its step was closed as stopped")
                XCTAssertFalse(model.steps.contains { model.look(of: $0).tone == .red }, "nothing failed, so nothing is red")
                XCTAssertTrue(model.steps.contains { model.look(of: $0) == .notStarted }, "the steps after the stop were never reached")
                XCTAssertGreaterThan(model.unfinishedItemCount, 0)
            case .dryRunFinished:
                XCTAssertEqual(model.outcome, .success)
                XCTAssertTrue(model.runIsDryRun)
                XCTAssertNil(model.summary?.logFile, "a dry run writes no log file")
                XCTAssertTrue(model.showsLogOnFinishedScreen, "a finished dry run opens on its log")
                XCTAssertTrue(model.log.entries.contains { $0.text.hasPrefix("[dry-run] $ ") })
            case .configError:
                XCTAssertEqual(model.phase, .configError)
                XCTAssertFalse(model.loadFailure?.issues.isEmpty ?? true)
            }
            if model.phase == .finished {
                let needingYou = model.itemStatuses.values.filter { if case .needsAttention = $0 { return true } else { return false } }
                XCTAssertEqual(model.summary?.needsAttention, needingYou.count, "\(state): the banner's count matches the rows")
            }
        }
    }

    /// The STOPPED snapshot replays the engine's events; this pins what the real engine sends when STOP
    /// lands while an item runs, so the script cannot drift from it unnoticed.
    @MainActor
    func testStopMidItemEndsWithTheEventsTheStoppedSnapshotUses() async throws {
        let (resolved, environment, _) = try loadSimulation(timeScale: 0.01)
        let plan = resolved.plan
        let engine = InstallEngine(plan: plan, environment: environment, options: RunOptions(dryRun: true),
                                   interaction: ScriptedInteraction())
        let log = EventLog()
        let runs = RunningCount()
        let task = Task.detached {
            await engine.run(selection: .defaults(for: plan)) { event in
                log.add(event)
                // STOP while the third item runs: canceled before its command starts, as a real STOP mid-command is.
                if case .itemStatus(_, .running) = event, runs.increment() == 3 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        let summary = await task.value
        XCTAssertTrue(summary.wasCancelled)
        XCTAssertTrue(summary.failures.isEmpty)

        let statuses = log.all.compactMap { event -> String? in
            switch event {
            case .itemStatus(_, let status): return "item \(status)"
            case .stepStatus(_, let status): return "step \(status)"
            case .runFinished: return "finished"
            default: return nil
            }
        }
        XCTAssertEqual(Array(statuses.suffix(4)), ["item running", "item cancelled", "step stopped", "finished"])
        XCTAssertFalse(statuses.contains { $0.hasPrefix("item failed") }, "a STOP is never reported as a failure")

        // The same events through the model give the STOPPED screen the snapshot shows.
        let directory = makeTempDirectory()
        let model = try SnapshotCommand.makeSimulationModel(options: LaunchOptions(), scratch: directory.url, mode: .snapshot)
        model.apply(log.all)
        XCTAssertEqual(model.outcome, .stopped)
        XCTAssertFalse(model.steps.contains { model.look(of: $0).tone == .red })
        let stoppedStep = try XCTUnwrap(model.steps.first { model.status(of: $0) == .stopped })
        XCTAssertEqual(model.look(of: stoppedStep).label, "stopped part-way")
        XCTAssertEqual(model.finishedItemCount, summary.total, "the screen counts what the engine counted, not the interrupted item")
        XCTAssertEqual(model.unfinishedItemCount, model.totalItems - summary.total)
    }
}

private final class RunningCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() -> Int { lock.withLock { count += 1; return count } }
}
