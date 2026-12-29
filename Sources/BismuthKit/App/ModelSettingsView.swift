import BismuthCore
import MetalUI

/// One model's settings, in a popover from the top bar. Context length, KV cache and the MTP switch apply the next time the model loads; Thinking,
/// sampling and the system prompt apply to the next reply. The fit badge follows the edits.
struct ModelSettingsView: Component {
    let app: AppModel
    let model: ModelEntry
    /// The x: it closes whichever popover holds the panel.
    let onClose: @MainActor () -> Void

    /// The context lengths offered: the common steps up to the model's own maximum, plus the current value.
    static func contextOptions(for model: ModelEntry, current: Int) -> [Int] {
        let maximum = model.info?.contextLength ?? 131_072
        var options = [2048, 4096, 8192, 16_384, 32_768, 65_536, 131_072].filter { $0 <= maximum }
        if !options.contains(current) { options.append(current); options.sort() }
        return options
    }

    static func contextLabel(_ tokens: Int) -> String {
        tokens >= 1024 && tokens % 1024 == 0 ? "\(tokens / 1024)K" : "\(tokens)"
    }

    /// Which settings wait for the next load.
    private static func loadNote(format: ModelFormat, showsMTP: Bool) -> String {
        let what = if format == .mlx {
            "Context length applies"
        } else if showsMTP {
            "Context length, KV cache and faster replies apply"
        } else {
            "Context length and KV cache apply"
        }
        return "\(what) the next time the model loads. Choose the model again to reload it."
    }

    /// `field` marks the setting custom when it is changed by hand.
    private func binding<V>(_ keyPath: WritableKeyPath<ModelSettings, V>, marks field: SettingField? = nil) -> Binding<V> {
        let app = app, model = model
        return Binding(get: { app.modelSettings(for: model)[keyPath: keyPath] },
                       set: { value in
                           var next = app.modelSettings(for: model)
                           next[keyPath: keyPath] = value
                           if let field { next.custom = (next.custom ?? []).union([field]) }
                           app.updateSettings(next, for: model)
                       })
    }

    private func samplingBinding<V>(_ keyPath: WritableKeyPath<Sampling, V>, marks field: SettingField) -> Binding<V> {
        let app = app, model = model
        return Binding(get: { app.modelSettings(for: model).sampling[keyPath: keyPath] },
                       set: { value in
                           var next = app.modelSettings(for: model)
                           next.sampling[keyPath: keyPath] = value
                           next.custom = (next.custom ?? []).union([field])
                           app.updateSettings(next, for: model)
                       })
    }

    var content: some ElementGroup {
        let app = app, model = model
        let settings = app.modelSettings(for: model)
        let row = app.row(for: model)
        let options = Self.contextOptions(for: model, current: settings.contextLength)
        let context = binding(\.contextLength, marks: .contextLength), kv = binding(\.kvCache), prompt = binding(\.systemPrompt)
        let temperature = samplingBinding(\.temperature, marks: .temperature), topP = samplingBinding(\.topP, marks: .topP)
        let minP = samplingBinding(\.minP, marks: .minP), topK = samplingBinding(\.topK, marks: .topK)
        let presence = Binding<Double>(
            get: { app.modelSettings(for: model).sampling.presencePenalty ?? 0 },
            set: { value in
                var next = app.modelSettings(for: model)
                next.sampling.presencePenalty = value
                next.custom = (next.custom ?? []).union([.presencePenalty])
                app.updateSettings(next, for: model)
            })
        let mtp = binding(\.mtp), dflash = binding(\.dflash), thinking = binding(\.thinking)
        let showsMTP = model.format == .gguf && model.mtp != nil
        let showsDFlash = KnownDrafter.matching(model) != nil
        let sourceLabel = RecommendedSettings.label(app.samplingSource(for: model), thinking: settings.thinking && app.canThink(for: model))
        let anyCustom = settings.custom?.isEmpty == false
        let close = onClose
        ScrollView {
            VStack(alignment: .leading, spacing: Pixels(12)) {
                HStack(spacing: Pixels(8)) {
                    Text(verbatim: model.shownName).font(size: 15).lineLimit(1).truncationMode(.middle)
                        .help(model.shownName)
                        .accessibilityIdentifier("model-settings-name")
                    Spacer()
                    if let badge = row.badge { FitBadge(kind: badge).equatable() }
                    CloseButton(label: "Close model settings", id: "model-settings-close", action: close)
                }
                if let failure = app.settingsSaveError {
                    Text(verbatim: "Couldn\u{2019}t save these settings: \(failure)").font(size: 12).foregroundColor(.errorInk)
                        .lineLimit(1)
                        .accessibilityIdentifier("settings-save-error")
                }
                if model.knownVisionModel != nil { ImageSupportRow(app: app, model: model) }
                if let estimate = app.estimate(for: model) {
                    Text(verbatim: "Needs about \(Self.gigabytes(estimate.totalBytes)) of memory at this setting.")
                        .font(size: 12).foregroundColor(.mutedInk)
                        .accessibilityIdentifier("memory-estimate")
                }
                // The title has its own line: beside seven segments it was squeezed until it broke mid-word.
                Text(verbatim: "Context length").font(size: 13)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("context-length-title")
                Picker("Context length", selection: context) {
                    ForEach(options, id: \.self) { tokens in Text(verbatim: Self.contextLabel(tokens)).tag(tokens) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityIdentifier("context-length")
                if model.format != .mlx {
                    HStack(spacing: Pixels(8)) {
                        Text(verbatim: "KV cache").font(size: 13)
                        Spacer()
                        Picker("KV cache", selection: kv) {
                            ForEach(KVCacheType.allCases, id: \.self) { type in Text(verbatim: type.rawValue).tag(type) }
                        }
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier("kv-cache")
                        .labelsHidden()
                    }
                }
                if showsMTP {
                    VStack(alignment: .leading, spacing: Pixels(4)) {
                        SettingsRow(title: "Faster replies (MTP)", isOn: mtp, id: "mtp-toggle", compact: true)
                        Text(verbatim: "Guesses a few words ahead. Uses a little more memory.")
                            .font(size: 12).foregroundColor(.mutedInk)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if showsDFlash { DFlashRow(app: app, model: model, isOn: dflash, fasterRepliesOn: settings.mtp) }
                Text(verbatim: Self.loadNote(format: model.format, showsMTP: showsMTP || showsDFlash))
                    .font(size: 12).foregroundColor(.mutedInk)
                Color.markdownRule.frame(maxWidth: .infinity).frame(height: Pixels(1))
                // Above the label: it changes which sampling values are recommended. It applies to the next reply.
                SettingsRow(title: "Thinking", isOn: thinking, id: "thinking-toggle", compact: true)
                HStack(spacing: Pixels(8)) {
                    // The label takes all the width the button leaves, and the row is as high as two lines of it, so the
                    // sliders below stay put when the label changes between one line and two.
                    if let sourceLabel {
                        Text(verbatim: sourceLabel).font(size: 12).foregroundColor(.mutedInk)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityIdentifier("sampling-source")
                    } else {
                        Spacer()
                    }
                    Button("Use recommended") { app.useRecommended(for: model) }
                        .buttonStyle(CardButtonStyle())
                        .cornerRadius(Pixels(8))
                        .disabled(!anyCustom)
                        .accessibilityIdentifier("use-recommended")
                }
                .frame(minHeight: Pixels(32))
                sliderRow("Temperature", value: temperature, range: 0...2, step: 0.05, id: "temperature")
                sliderRow("Top P", value: topP, range: 0...1, step: 0.01, id: "top-p")
                sliderRow("Min P", value: minP, range: 0...1, step: 0.01, id: "min-p")
                sliderRow("Presence penalty", value: presence, range: 0...2, step: 0.05, id: "presence-penalty")
                Stepper("Top K: \(settings.sampling.topK)", value: topK, in: 0...200)
                    .accessibilityIdentifier("top-k")
                Text(verbatim: "System prompt").font(size: 13)
                // The field draws its own edge, which the popover's white needs in light: no box behind it.
                TextField("System prompt", text: prompt, axis: .vertical)
                    .lineLimit(2...6)
                    .accessibilityIdentifier("system-prompt")
            }
            .padding(Pixels(8))   // with the popover's own 12, the drawing's 20
        }
        .frame(maxHeight: Pixels(520))
        .frame(width: Pixels(376))
        .presentationCornerRadius(Pixels(12))
        .accessibilityIdentifier("model-settings-panel")
        .lineSpacing(TextSpacing.note)
    }

    @ElementBuilder
    private func sliderRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double, id: String) -> some ElementGroup {
        HStack(spacing: Pixels(8)) {
            Text(verbatim: title).font(size: 13).frame(width: Pixels(110), alignment: .leading)
            Slider(value: value, in: range, step: step)
                .accessibilityLabel(title)
                .accessibilityIdentifier(id)
            Text(verbatim: String(format: "%.2f", value.wrappedValue)).font(size: 12).foregroundColor(.mutedInk)
                .frame(width: Pixels(36), alignment: .trailing)
        }
    }

    static func gigabytes(_ bytes: UInt64) -> String {
        String(format: "%.1f GB", Double(bytes) / Double(1 << 30))
    }
}

/// "Get image support" for a model that can see but has no projector: the button, the download's progress with Cancel, and
/// the failure line (the button is active again after it).
struct ImageSupportRow: Component {
    let app: AppModel
    let model: ModelEntry

    var content: some ElementGroup {
        let app = app, model = model
        let state = app.projectorStates[model.id]
        VStack(alignment: .leading, spacing: Pixels(4)) {
            switch state {
            case .downloading(let fraction)?:
                HStack(spacing: Pixels(8)) {
                    ProgressView(value: fraction)
                        .accessibilityIdentifier("image-support-progress")
                    Button("Cancel") { app.cancelImageSupport(for: model) }
                        .buttonStyle(CardButtonStyle())
                        .cornerRadius(Pixels(8))
                        .accessibilityIdentifier("cancel-image-support")
                }
            default:
                Button("Get image support") { app.getImageSupport(for: model) }
                    .buttonStyle(CardButtonStyle())
                    .cornerRadius(Pixels(8))
                    .accessibilityIdentifier("get-image-support")
                if state == .failed {
                    Text(verbatim: "Download failed. Try again.").font(size: 12).foregroundColor(.errorInk)
                        .accessibilityIdentifier("image-support-failed")
                }
            }
        }
    }
}

/// "Even faster" with DFlash 2, under the MTP switch, for a model the drafter fits: getting the file, then the switch and
/// the file's delete button.
struct DFlashRow: Component {
    let app: AppModel
    let model: ModelEntry
    let isOn: Binding<Bool>
    /// The MTP switch: with it off this one is greyed out and keeps its value.
    let fasterRepliesOn: Bool

    private static let title = "Even faster in English and code (DFlash 2)"

    var content: some ElementGroup {
        let app = app, model = model, isOn = isOn
        let state = app.dflashState
        let downloading = if case .downloading? = state { true } else { false }
        let showsSwitch = app.dflashFilePresent && !downloading
        VStack(alignment: .leading, spacing: Pixels(4)) {
            // The file has to be there for a switch; until then the title stands alone over the button that gets it.
            if showsSwitch {
                SettingsRow(title: Self.title, isOn: isOn, id: "dflash-toggle", compact: true)
                    .disabled(!fasterRepliesOn)
            } else {
                Text(verbatim: Self.title).font(size: 13)
            }
            // Visible, not help: it is what a person weighs before turning it on.
            Text(verbatim: "Slower in some languages, such as German, Japanese and Chinese. Uses about 2 GB more memory.")
                .font(size: 12).foregroundColor(.mutedInk)
            if case .downloading(let fraction)? = state {
                HStack(spacing: Pixels(8)) {
                    ProgressView(value: fraction)
                        .accessibilityIdentifier("dflash-progress")
                    Button("Cancel") { app.cancelDFlashDrafter() }
                        .buttonStyle(CardButtonStyle())
                        .cornerRadius(Pixels(8))
                        .accessibilityIdentifier("cancel-dflash")
                }
            } else if showsSwitch {
                Button("Delete file") { app.deleteDFlashDrafter() }
                    .buttonStyle(CardButtonStyle())
                    .cornerRadius(Pixels(8))
                    .disabled(app.dflashFileInUse)
                    .accessibilityIdentifier("delete-dflash")
                if let status = app.dflashStatus(for: model) { statusLine(status, color: .mutedInk) }
            } else {
                Button("Get it (\(Self.size))") { app.getDFlashDrafter(for: model) }
                    .buttonStyle(CardButtonStyle())
                    .cornerRadius(Pixels(8))
                    .accessibilityIdentifier("get-dflash")
                if state == .failed { statusLine("Download failed. Try again.", color: .errorInk) }
                if state == .noSpace { statusLine("Not enough disk space.", color: .errorInk) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The file's size in decimal gigabytes, as Finder shows it.
    private static var size: String { String(format: "%.1f GB", Double(KnownDrafter.qwen38_27B.bytes) / 1e9) }

    private func statusLine(_ line: String, color: Color) -> some ElementGroup {
        Text(verbatim: line).font(size: 12).foregroundColor(color)
            .accessibilityIdentifier("dflash-status")
    }
}
