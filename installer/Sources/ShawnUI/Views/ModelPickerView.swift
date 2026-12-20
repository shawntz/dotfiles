import ShawnCore
import ShawnLLM
import SwiftUI

/// Models from Hugging Face's mlx-community to download at the end of the run. None is checked to begin with.
struct ModelPickerView: View {
    @Environment(\.palette) private var palette
    @Environment(\.isSnapshot) private var isSnapshot
    @Bindable var model: InstallerModel

    var body: some View {
        VStack(spacing: Theme.Space.l + 2) {
            HeaderBlock(model: model, compact: true)
            TerminalPanel(title: "LOCAL MODELS") {
                Text("FROM HUGGING FACE · MLX-COMMUNITY")
                    .captionStyle(palette.faint.color)
            } content: {
                VStack(alignment: .leading, spacing: Theme.Space.m) {
                    SearchField(text: $model.modelQuery)
                    ModelRows(model: model)
                        .frame(maxHeight: .infinity)
                    PickSummary(model: model)
                }
                .padding(.top, Theme.Space.xs)
            }
            .frame(maxHeight: .infinity)

            BottomBar {
                DryRunToggle(model: model)
                Spacer(minLength: Theme.Space.s)
                Button("Done") { model.closeModels() }
                    .buttonStyle(.terminal(.secondary))
                    .keyboardShortcut(.cancelAction)
                    .help("Back to the overview (Esc)")
                StartControls(model: model)
            }
        }
        .task(id: model.modelQuery) {
            guard !isSnapshot else { return }
            // Waits for the typing to pause, so Hugging Face gets one request and not one per letter.
            if !model.modelQuery.isEmpty {
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            }
            await model.searchModels(model.modelQuery)
        }
    }
}

private struct SearchField: View {
    @Environment(\.palette) private var palette
    @Binding var text: String
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: Theme.Space.s) {
            Text("/").foregroundStyle(palette.faint.color)
            TextField("search, for example qwen or coder", text: $text)
                .textFieldStyle(.plain)
                .foregroundStyle(palette.text.color)
                .focused($focused)
                .accessibilityLabel("Search mlx-community models")
        }
        .font(Theme.mono(Theme.Size.body))
        .padding(.horizontal, Theme.Space.m)
        .padding(.vertical, 7)
        .background(palette.background.color, in: RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(palette.pink.color.opacity(focused ? 0.9 : 0.45), lineWidth: 1))
        .onAppear { focused = true }
    }
}

private struct ModelRows: View {
    @Environment(\.palette) private var palette
    let model: InstallerModel

    private static func columnWidth(_ characters: Int) -> CGFloat {
        CGFloat(characters) * Theme.Size.small * Theme.monoAdvance
    }

    var body: some View {
        switch model.modelList {
        case .notLoaded, .loading:
            HStack(spacing: 4) {
                Text("asking Hugging Face").foregroundStyle(palette.dim.color)
                BlinkingCursor()
            }
            .font(Theme.mono(Theme.Size.small))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        case .failed(let message):
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                Text("Could not get the list: \(message).")
                    .foregroundStyle(palette.red.color)
                Text("The rest of the install does not need it. Models can also be downloaded later with 'shawn llm pull'.")
                    .foregroundStyle(palette.dim.color)
                Button("Try again") { Task { await model.searchModels(model.modelQuery) } }
                    .buttonStyle(.terminal(.secondary))
            }
            .font(Theme.mono(Theme.Size.small))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        case .loaded(let choices, let hidden):
            VStack(alignment: .leading, spacing: 4) {
                header
                if choices.isEmpty {
                    Text(model.modelQuery.isEmpty ? "mlx-community has no model this installer can offer." : "No model matches '\(model.modelQuery)'.")
                        .font(Theme.mono(Theme.Size.small))
                        .foregroundStyle(palette.dim.color)
                        .padding(.top, Theme.Space.s)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(choices) { choice in row(choice) }
                        if hidden > 0 {
                            Text("\(Format.count(hidden, "more model")) left out: mlx-lm cannot run them yet, or they need a Hugging Face account.")
                                .font(Theme.mono(Theme.Size.small))
                                .foregroundStyle(palette.faint.color)
                                .padding(.top, Theme.Space.s)
                        }
                    }
                    .padding(.bottom, Theme.Space.m)
                    .padding(.trailing, Theme.Space.s)
                }
                .edgeFade(top: 4, bottom: 14)
            }
        }
    }

    private var header: some View {
        HStack(spacing: Theme.Space.s) {
            Text("MODEL").padding(.leading, 26)
            Spacer(minLength: Theme.Space.s)
            Text("SIZE").fixedSize().frame(width: Self.columnWidth(8), alignment: .trailing)
            Text("ON THIS MAC").fixedSize().frame(width: Self.columnWidth(12), alignment: .leading)
            Text("DOWNLOADS").fixedSize().frame(width: Self.columnWidth(11), alignment: .trailing)
        }
        .font(Theme.mono(Theme.Size.caption, .bold))
        .tracking(1)
        .foregroundStyle(palette.faint.color)
        .padding(.trailing, Theme.Space.s)
        .accessibilityHidden(true)
    }

    private func row(_ choice: ModelChoice) -> some View {
        let picked = model.isPicked(choice.model)
        let fit = Self.fitLabel(choice.fit)
        return Toggle(isOn: Binding(get: { picked }, set: { model.setPicked(choice.model, $0) })) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
                Text(choice.model.name)
                    .foregroundStyle(picked ? palette.text.color : palette.text.color.opacity(0.8))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)
                if choice.isDownloaded {
                    Chip(text: "DOWNLOADED", tone: .mint, compact: true)
                } else if choice.alias != nil {
                    Chip(text: "IN THE REGISTRY", tone: .cyan, compact: true)
                }
                Spacer(minLength: Theme.Space.s)
                Text(choice.model.sizeBytes.map(ByteText.short) ?? "?")
                    .foregroundStyle(palette.dim.color)
                    .frame(width: Self.columnWidth(8), alignment: .trailing)
                Text(fit.text)
                    .foregroundStyle(palette.color(fit.tone))
                    .frame(width: Self.columnWidth(12), alignment: .leading)
                Text(ModelChoices.downloads(choice.model.downloads))
                    .foregroundStyle(palette.faint.color)
                    .frame(width: Self.columnWidth(11), alignment: .trailing)
            }
            .font(Theme.mono(Theme.Size.small))
            .monospacedDigit()
            .padding(.vertical, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(TerminalCheckboxStyle())
        .disabled(!model.isSelectionEditable)
        .help(Self.fitHelp(choice, machine: model.machine))
        .accessibilityLabel(choice.model.name)
        .accessibilityValue([choice.model.sizeBytes.map(ByteText.short), fit.text, choice.isDownloaded ? "downloaded" : nil].compactMap { $0 }.joined(separator: ", "))
    }

    static func fitLabel(_ fit: ModelFit) -> (text: String, tone: Tone) {
        switch fit {
        case .fits: return ("fits", .mint)
        case .tight: return ("tight", .yellow)
        case .tooBig: return ("too big", .red)
        case .unknown: return ("unknown", .faint)
        }
    }

    static func fitHelp(_ choice: ModelChoice, machine: MachineProfile) -> String {
        guard let size = choice.model.sizeBytes, machine.gpuLimitBytes > 0 else { return "Hugging Face does not say how large it is" }
        let estimate = MemoryEstimate(weights: size, shape: nil, tokens: 0)
        return "Its weights take \(ByteText.short(size)). With a long context it needs about \(ByteText.short(estimate.total)), and the GPU can use \(ByteText.short(machine.gpuLimitBytes))."
    }
}

/// How many models are checked and how much they download.
private struct PickSummary: View {
    @Environment(\.palette) private var palette
    let model: InstallerModel

    var body: some View {
        let count = model.pickedModels.count
        Text(count == 0
             ? "Nothing is checked, so no model is downloaded. Checked models download at the end of the run."
             : "\(Format.count(count, "model")) checked, \(ByteText.short(model.pickedModelBytes)) to download at the end of the run.")
            .font(Theme.mono(Theme.Size.small))
            .foregroundStyle(count == 0 ? palette.dim.color : palette.pink.color)
            .monospacedDigit()
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
