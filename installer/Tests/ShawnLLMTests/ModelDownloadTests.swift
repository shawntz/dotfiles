import Foundation
import ShawnCore
import XCTest
@testable import ShawnLLM

final class ModelDownloadTests: XCTestCase {
    private let repository = "mlx-community/Tiny-4bit"
    private let config = #"{"model_type":"qwen3","num_hidden_layers":1,"num_attention_heads":1,"head_dim":1,"max_position_embeddings":10}"#

    /// A fake `hf` where Homebrew's mlx-lm keeps it. It prints what the real one prints, then lays the model out in the
    /// cache, unless `fails` is set.
    private func installDownloader(in directory: TempDirectory, fails: Bool = false, leavesWeightsOut: Bool = false) {
        let environment = directory.environment
        let cache = environment.home.appendingPathComponent(".cache/huggingface/hub/models--mlx-community--Tiny-4bit").path
        let weights = leavesWeightsOut ? "" : "printf 'w' > \"$C/blobs/b2\"; ln -s ../../blobs/b2 \"$C/snapshots/r1/model.safetensors\""
        let body = fails ? "echo \"Error: Model '$4' not found.\" >&2; exit 1" : """
        echo "$@" > "\(directory.url.path)/hf-args"
        env | grep -E '^(TQDM_POSITION|HF_HUB_DISABLE_TELEMETRY)=' | sort > "\(directory.url.path)/hf-env"
        echo 'Fetching 2 files:   0%|          | 0/2 [00:00<?, ?it/s]'
        echo 'Reconstructing (incomplete total...):  45%|██        | 3.1GB / 6.9GB, 40MB/s'
        echo 'Downloading bytes: 100%|██████████| 6.9GB / 6.9GB'
        echo 'Warning: You are sending unauthenticated requests to the HF Hub.'
        C="\(cache)"
        mkdir -p "$C/blobs" "$C/snapshots/r1" "$C/refs"
        printf 'r1' > "$C/refs/main"
        printf '%s' '\(config)' > "$C/blobs/b1"; ln -s ../../blobs/b1 "$C/snapshots/r1/config.json"
        printf '%s' '{"weight_map":{"a":"model.safetensors"}}' > "$C/blobs/b3"; ln -s ../../blobs/b3 "$C/snapshots/r1/model.safetensors.index.json"
        \(weights)
        """
        directory.write("homebrew/opt/mlx-lm/libexec/bin/hf", "#!/bin/bash\n\(body)\n", permissions: 0o755)
    }

    private func run(_ action: ModelDownloadAction, in directory: TempDirectory, dryRun: Bool = false) async -> (InstallSummary, [LogLine]) {
        let environment = directory.environment
        let root = directory.url.appendingPathComponent("config")
        let config = InstallerConfig(root: root, meta: ConfigMeta(schema: ShawnCore.schemaVersion, name: "Test"), steps: [], source: .local(root.path))
        let step = ModelDownloadAction.step(id: "models", title: "Local models", downloads: [action])
        let plan = InstallPlan.build(config: config, registry: ActionRegistry(), environment: environment).ending(with: step)
        let engine = InstallEngine(plan: plan, environment: environment, options: RunOptions(dryRun: dryRun))
        let lines = LineRecorder()
        let summary = await engine.run(selection: Selection(itemOverrides: [step.items[0].id: true])) { event in
            if case .log(let line) = event { lines.add(line) }
        }
        return (summary, lines.all)
    }

    func testDownloadsAndListsANewModel() async throws {
        let directory = TempDirectory()
        installDownloader(in: directory)
        let action = ModelDownloadAction(repository: repository, alias: "tiny-4bit", addsToLocalFile: true, sizeBytes: 1)
        let (summary, lines) = await run(action, in: directory)

        XCTAssertEqual(summary.done, 1, "\(summary.failures)")
        XCTAssertEqual(directory.read("hf-args"), "download --format human mlx-community/Tiny-4bit\n")
        XCTAssertEqual(directory.read("hf-env"), "HF_HUB_DISABLE_TELEMETRY=1\nTQDM_POSITION=-1\n")
        let output = lines.filter { $0.style == .stdout || $0.style == .stderr }.map(\.text)
        XCTAssertEqual(output, ["downloaded 3.1GB / 6.9GB, 40MB/s"], "one bar, and no advice about tokens")
        XCTAssertEqual(directory.read("home/.config/shawn/llm.yaml"), LocalModelsFile.header + "\nmodels:\n  tiny-4bit:\n    hf: mlx-community/Tiny-4bit\n")

        let again = await run(action, in: directory)
        XCTAssertEqual(again.0.alreadyDone, 1, "a second run finds it")
    }

    func testAModelTheRegistryHasIsNotListedAgain() async throws {
        let directory = TempDirectory()
        installDownloader(in: directory)
        let (summary, _) = await run(ModelDownloadAction(repository: repository, alias: "tiny", addsToLocalFile: false), in: directory)
        XCTAssertEqual(summary.done, 1, "\(summary.failures)")
        XCTAssertNil(directory.read("home/.config/shawn/llm.yaml"))
    }

    func testADryRunDownloadsAndWritesNothing() async throws {
        let directory = TempDirectory()
        installDownloader(in: directory)
        let (summary, lines) = await run(ModelDownloadAction(repository: repository, alias: "tiny-4bit", addsToLocalFile: true), in: directory, dryRun: true)
        XCTAssertEqual(summary.done, 1)
        XCTAssertNil(directory.read("hf-args"))
        XCTAssertNil(directory.read("home/.config/shawn/llm.yaml"))
        XCTAssertTrue(lines.contains { $0.text.contains("hf download mlx-community/Tiny-4bit") }, "\(lines.map(\.text))")
    }

    func testFailuresSayWhatToDo() async throws {
        let missing = TempDirectory()
        installDownloader(in: missing, fails: true)
        let (failed, _) = await run(ModelDownloadAction(repository: repository, alias: "tiny", addsToLocalFile: true), in: missing)
        XCTAssertEqual(failed.failures.count, 1)
        XCTAssertNil(missing.read("home/.config/shawn/llm.yaml"), "nothing is listed when nothing came down")

        let partial = TempDirectory()
        installDownloader(in: partial, leavesWeightsOut: true)
        let (cut, _) = await run(ModelDownloadAction(repository: repository, alias: "tiny", addsToLocalFile: true), in: partial)
        XCTAssertEqual(cut.failures.first?.message, "hf finished, but Tiny-4bit is missing weight files in ~/.cache/huggingface/hub. Run it again; hf keeps what it already has")

        let noTool = TempDirectory()
        let (none, _) = await run(ModelDownloadAction(repository: repository, alias: "tiny", addsToLocalFile: true), in: noTool)
        XCTAssertEqual(none.failures.first?.message, "mlx-lm is not installed, and it brings the tool that downloads models. Run 'shawn llm setup', or check mlx-lm in the packages step, then try again")

        let full = TempDirectory()
        installDownloader(in: full)
        let (tooBig, _) = await run(ModelDownloadAction(repository: repository, alias: "tiny", addsToLocalFile: true, sizeBytes: 1 << 60), in: full)
        let message = tooBig.failures.first?.message ?? ""
        XCTAssertTrue(message.hasPrefix("Tiny-4bit is ") && message.contains(", and the disk has ") && message.hasSuffix(" free. Free some space, or pick a smaller model"), message)
        XCTAssertNil(full.read("hf-args"), "a download that cannot fit does not start")
    }

    func testProgressKeepsTheBarThatCountsTowardTheSize() {
        XCTAssertEqual(ModelDownloadAction.readable("Reconstructing (incomplete total...):  45%|██        | 3.1GB / 6.9GB, 40MB/s", isProgress: true),
                       "downloaded 3.1GB / 6.9GB, 40MB/s")
        XCTAssertEqual(ModelDownloadAction.readable("Reconstruction complete: 100%|██████████| 11.4MB / 11.4MB, 13.9MB/s", isProgress: false),
                       "downloaded 11.4MB / 11.4MB, 13.9MB/s")
        XCTAssertNil(ModelDownloadAction.readable("Reconstructing (incomplete total...):   0%|          | 0.00B / 0.00B", isProgress: true))
        XCTAssertNil(ModelDownloadAction.readable("Downloading bytes:  12%|█▏        | 1.2GB / 9.8GB", isProgress: true))
        XCTAssertNil(ModelDownloadAction.readable("Fetching 12 files:  25%|██▌       | 3/12 [00:01<00:03,  2.9it/s]", isProgress: true))
        XCTAssertNil(ModelDownloadAction.readable("Warning: You are sending unauthenticated requests to the HF Hub. Please set a HF_TOKEN", isProgress: false))
        XCTAssertNil(ModelDownloadAction.readable("   ", isProgress: false))
        XCTAssertEqual(ModelDownloadAction.readable("/Users/me/.cache/huggingface/hub/models--a--b/snapshots/r1", isProgress: false),
                       "/Users/me/.cache/huggingface/hub/models--a--b/snapshots/r1")
    }

    func testAPickerStepReplacesTheLastOneAndAnEmptyOneGoes() {
        let directory = TempDirectory()
        let root = directory.url
        let config = InstallerConfig(root: root, meta: ConfigMeta(schema: ShawnCore.schemaVersion, name: "Test"), steps: [], source: .local(root.path))
        let plan = InstallPlan.build(config: config, registry: ActionRegistry(), environment: directory.environment)
        let two = ModelDownloadAction.step(id: "models", title: "Local models", downloads: [
            ModelDownloadAction(repository: "a/one", alias: "one", addsToLocalFile: true),
            ModelDownloadAction(repository: "a/two", alias: "two", addsToLocalFile: true),
        ])
        let one = ModelDownloadAction.step(id: "models", title: "Local models", downloads: [ModelDownloadAction(repository: "a/two", alias: "two", addsToLocalFile: true)])
        let empty = ModelDownloadAction.step(id: "models", title: "Local models", downloads: [])

        XCTAssertEqual(plan.ending(with: two).steps.map(\.id), ["models"])
        XCTAssertEqual(plan.ending(with: two).ending(with: one).steps.flatMap { $0.items.map(\.config.value) }, [.string("a/two")])
        XCTAssertEqual(plan.ending(with: two).ending(with: empty).steps.map(\.id), [])
        XCTAssertEqual(two.items.map(\.config.kind), ["model", "model"])
    }
}

final class LineRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [LogLine] = []
    func add(_ line: LogLine) { lock.withLock { lines.append(line) } }
    var all: [LogLine] { lock.withLock { lines } }
}
