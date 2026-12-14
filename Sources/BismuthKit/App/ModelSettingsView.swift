import BismuthCore
import MetalUI

/// One model's settings, in a popover from the top bar. Context length and KV cache apply the next time the model loads; sampling and
/// the system prompt apply to the next reply. The fit badge follows the edits.
struct ModelSettingsView: Component {
    let app: AppModel
    let model: ModelEntry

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

    private func binding<V>(_ keyPath: WritableKeyPath<ModelSettings, V>) -> Binding<V> {
        let app = app, model = model
        return Binding(get: { app.modelSettings(for: model)[keyPath: keyPath] },
                       set: { value in
                           var next = app.modelSettings(for: model)
                           next[keyPath: keyPath] = value
                           app.updateSettings(next, for: model)
                       })
    }

    private func samplingBinding<V>(_ keyPath: WritableKeyPath<Sampling, V>) -> Binding<V> {
        let app = app, model = model
        return Binding(get: { app.modelSettings(for: model).sampling[keyPath: keyPath] },
                       set: { value in
                           var next = app.modelSettings(for: model)
                           next.sampling[keyPath: keyPath] = value
                           app.updateSettings(next, for: model)
                       })
    }

    var content: some ElementGroup {
        let app = app, model = model
        let settings = app.modelSettings(for: model)
        let row = app.row(for: model)
        let options = Self.contextOptions(for: model, current: settings.contextLength)
        let context = binding(\.contextLength), kv = binding(\.kvCache), prompt = binding(\.systemPrompt)
        let temperature = samplingBinding(\.temperature), topP = samplingBinding(\.topP)
        let minP = samplingBinding(\.minP), topK = samplingBinding(\.topK)
        ScrollView {
            VStack(alignment: .leading, spacing: Pixels(12)) {
                HStack(spacing: Pixels(8)) {
                    Text(verbatim: model.displayName).font(size: 14).lineLimit(1)
                    Spacer()
                    if let badge = row.badge { FitBadge(kind: badge).equatable() }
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
                Picker("Context length", selection: context) {
                    ForEach(options, id: \.self) { tokens in Text(verbatim: Self.contextLabel(tokens)).tag(tokens) }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("context-length")
                if model.format != .mlx {
                    Picker("KV cache", selection: kv) {
                        ForEach(KVCacheType.allCases, id: \.self) { type in Text(verbatim: type.rawValue).tag(type) }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("kv-cache")
                }
                Text(verbatim: model.format == .mlx
                     ? "Context length applies the next time the model loads. Choose the model again to reload it."
                     : "Context length and KV cache apply the next time the model loads. Choose the model again to reload it.")
                    .font(size: 11).foregroundColor(.mutedInk)
                sliderRow("Temperature", value: temperature, range: 0...2, step: 0.05, id: "temperature")
                sliderRow("Top P", value: topP, range: 0...1, step: 0.01, id: "top-p")
                sliderRow("Min P", value: minP, range: 0...1, step: 0.01, id: "min-p")
                Stepper("Top K: \(settings.sampling.topK)", value: topK, in: 0...200)
                    .accessibilityIdentifier("top-k")
                Text(verbatim: "System prompt").font(size: 12).foregroundColor(.mutedInk)
                TextField("System prompt", text: prompt, axis: .vertical)
                    .lineLimit(2...6)
                    .padding(inset(8, 6))
                    .background(Color.chatFill)
                    .cornerRadius(Pixels(6))
                    .accessibilityIdentifier("system-prompt")
            }
            .padding(Pixels(14))
        }
        .frame(maxHeight: Pixels(520))
        .frame(width: Pixels(400))
        .accessibilityIdentifier("model-settings-panel")
    }

    @ElementBuilder
    private func sliderRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double, id: String) -> some ElementGroup {
        VStack(alignment: .leading, spacing: Pixels(2)) {
            HStack {
                Text(verbatim: title).font(size: 12)
                Spacer()
                Text(verbatim: String(format: "%.2f", value.wrappedValue)).font(size: 12).foregroundColor(.mutedInk)
            }
            Slider(value: value, in: range, step: step).accessibilityIdentifier(id)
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
                        .accessibilityIdentifier("cancel-image-support")
                }
            default:
                Button("Get image support") { app.getImageSupport(for: model) }
                    .accessibilityIdentifier("get-image-support")
                if state == .failed {
                    Text(verbatim: "Download failed. Try again.").font(size: 12).foregroundColor(.errorInk)
                        .accessibilityIdentifier("image-support-failed")
                }
            }
        }
    }
}
