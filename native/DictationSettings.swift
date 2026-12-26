import AppKit
import SwiftUI

// MARK: - Dictation models

@MainActor
final class DictationModels: ObservableObject {
    enum Availability: Equatable { case unknown, missing, downloading(Double), downloaded }

    @Published private(set) var selected: DictationModel
    @Published private(set) var custom: [DictationModel]
    @Published private(set) var availability: [String: Availability] = [:]
    @Published private(set) var issue = ""
    var onSelect: () -> Void = {}
    private let defaults: UserDefaults
    private let transcriber: SpeechTranscribing
    private var refreshing = false

    init(defaults: UserDefaults = .standard, transcriber: SpeechTranscribing? = nil,
         availability: [String: Availability] = [:]) {
        self.defaults = defaults
        self.transcriber = transcriber ?? TranscriberClient.shared
        self.availability = availability
        let current = DictationPreferences.selected(defaults)
        var saved = DictationPreferences.customModels(defaults)
        if current.custom && !saved.contains(current) { saved.append(current) }
        selected = current
        custom = saved
    }

    /// Helper models first, then custom Whisper names, then Apple.
    var models: [DictationModel] {
        DictationModel.catalog.filter { $0.engine != .apple } + custom + DictationModel.catalog.filter { $0.engine == .apple }
    }

    func state(_ model: DictationModel) -> Availability { availability[model.id] ?? .unknown }

    func select(_ model: DictationModel) {
        guard model != selected else { return }
        selected = model
        DictationPreferences.select(model, defaults)
        onSelect()
    }

    @discardableResult func addCustom(_ name: String) -> Bool {
        guard let model = DictationModel.custom(name) else {
            issue = "Use a WhisperKit model folder name: letters, numbers, dots, dashes and underscores."
            return false
        }
        issue = ""
        if model.custom && !custom.contains(model) {
            custom.append(model)
            DictationPreferences.setCustomModels(custom, defaults)
        }
        select(model)
        return true
    }

    func remove(_ model: DictationModel) {
        custom.removeAll { $0 == model }
        DictationPreferences.setCustomModels(custom, defaults)
        if selected == model { select(.standard) }
    }

    func refresh() {
        guard !refreshing else { return }
        refreshing = true
        Task {
            defer { refreshing = false }
            for model in models where model.engine != .apple {
                if case .downloading = state(model) { continue }
                do {
                    let status = try await transcriber.status(model)
                    if case .downloading = state(model) { continue }
                    availability[model.id] = status.downloaded ? .downloaded : .missing
                } catch {
                    issue = error.localizedDescription
                    return
                }
            }
        }
    }

    func download(_ model: DictationModel) {
        if case .downloading = state(model) { return }
        issue = ""
        availability[model.id] = .downloading(0)
        Task {
            do {
                try await transcriber.download(model) { value in
                    self.availability[model.id] = .downloading(value)
                }
                availability[model.id] = .downloaded
            } catch {
                availability[model.id] = .missing
                issue = error.localizedDescription
            }
        }
    }

    func delete(_ model: DictationModel) {
        issue = ""
        Task {
            do {
                try await transcriber.delete(model)
                availability[model.id] = .missing
            } catch { issue = error.localizedDescription }
        }
    }
}

private struct RecommendedTag: View {
    var body: some View {
        Text("Recommended").font(.system(size: 10, weight: .bold))
            .foregroundStyle(DiveColor.surface)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(DiveColor.accent, in: Capsule())
            .fixedSize()
    }
}

/// Hex-style picker: pick, download and delete on-device speech models.
struct DictationSettings: View {
    @ObservedObject var store: DictationModels
    @State private var customName = ""
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Dictation").font(.system(size: 13, weight: .semibold)).foregroundStyle(DiveColor.ink)
                Text("· Speech to text runs on this Mac").foregroundStyle(DiveColor.secondary)
            }
            VStack(spacing: 6) {
                ForEach(store.models) { row($0) }
            }
            HStack(spacing: 8) {
                TextField("Custom Whisper model, e.g. openai_whisper-medium", text: $customName)
                    .font(.system(size: 13, design: .monospaced)).modifier(SettingField())
                    .onSubmit(add)
                Button("Add", action: add)
                    .disabled(customName.trimmingCharacters(in: .whitespaces).isEmpty)
                    .help("Add a model folder from argmaxinc/whisperkit-coreml")
            }
            if !store.issue.isEmpty {
                Label { Text(verbatim: store.issue).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
                    icon: { Image(systemName: "exclamationmark.triangle") }
                    .font(.system(size: 12)).foregroundStyle(DiveColor.issue)
            }
        }
        .accessibilityElement(children: .contain).accessibilityLabel("Dictation model")
        .onAppear { store.refresh() }
    }

    private func add() {
        if store.addCustom(customName) {
            customName = ""
            store.refresh()
        }
    }

    private func row(_ model: DictationModel) -> some View {
        let selected = model == store.selected
        let outline = contrast == .increased ? DiveColor.secondary : DiveColor.line
        return HStack(spacing: 10) {
            Button { store.select(model) } label: {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(selected ? DiveColor.accent : DiveColor.secondary).padding(.top, 1)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(verbatim: model.name).foregroundStyle(DiveColor.ink).truncationMode(.middle)
                            if model.recommended { RecommendedTag() }
                        }
                        Text(verbatim: "\(model.size) · \(model.languages)")
                            .font(.system(size: 12)).foregroundStyle(DiveColor.secondary)
                        Text(verbatim: model.blurb).font(.system(size: 12)).foregroundStyle(DiveColor.secondary)
                            .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(DiveButton(kind: .plain))
            .accessibilityLabel(model.recommended ? "\(model.name), recommended" : model.name)
            .accessibilityValue("\(model.size), \(model.languages). \(model.blurb)")
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help(model.id)
            trailing(model)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .modifier(DiveGlass(shape: RoundedRectangle(cornerRadius: 10),
                            tint: selected ? DiveColor.glassTint : nil, fallback: DiveColor.raised))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(selected ? DiveColor.accent : outline))
    }

    @ViewBuilder private func trailing(_ model: DictationModel) -> some View {
        HStack(spacing: 6) {
            switch (model.engine, store.state(model)) {
            case (.apple, _):
                Text("Built in").font(.system(size: 12)).foregroundStyle(DiveColor.secondary)
            case let (_, .downloading(progress)):
                ProgressView(value: progress).progressViewStyle(.linear).tint(DiveColor.accent).frame(width: 72)
                    .accessibilityLabel("Downloading \(model.name)")
                    .accessibilityValue("\(Int(progress * 100)) percent")
                Text(verbatim: "\(Int(progress * 100))%").font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(DiveColor.secondary).frame(width: 34, alignment: .trailing)
            case (_, .downloaded):
                Button("Delete") { store.delete(model) }.controlSize(.small)
                    .accessibilityLabel("Delete \(model.name)").help("Remove the downloaded files")
            case (_, .missing), (_, .unknown):
                Button("Download") { store.download(model) }.controlSize(.small)
                    .accessibilityLabel("Download \(model.name)").help("Download \(model.size)")
            }
            if model.custom {
                Button { store.remove(model) } label: {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
                }
                .buttonStyle(DiveButton(kind: .compact))
                .accessibilityLabel("Remove \(model.name)").help("Remove from the list")
            }
        }
    }
}
