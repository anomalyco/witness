import SwiftUI

/// Shows scripts from a link or file before anything is saved. Cancel leaves everything as it was.
struct ScriptImportSheet: View {
    let store: WitnessStore
    let router: WitnessRouter
    let pending: PendingScriptImport
    let onClose: () -> Void

    @State private var isSaving = false
    @State private var errorMessage: String?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        NavigationStack {
            List {
                if pending.isBatch {
                    batchSection
                } else if let draft = pending.drafts.first {
                    singleSections(draft)
                }
            }
            .witnessSheetForm()
            .listSectionSpacing(.compact)
            .contentMargins(.top, 0, for: .scrollContent)
            .safeAreaBar(edge: .bottom, spacing: 0) { bottomBar }
            .navigationTitle(pending.isBatch ? "Import \(pending.drafts.count) Scripts" : "Import Script")
            .navigationBarTitleDisplayMode(.inline)
            .containerBackground(.clear, for: .navigation)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel", action: onClose)
                        .disabled(isSaving)
                        .accessibilityIdentifier("script.import.cancel")
                }
            }
        }
        .tint(WT.ink)
        .interactiveDismissDisabled(isSaving)
        .task {
            // A link can open the app before its scripts are read, and replacing one must never be a surprise.
            if store.scripts.isEmpty { await store.backend?.refreshScripts() }
        }
    }

    // MARK: One script

    @ViewBuilder
    private func singleSections(_ draft: ScriptDraft) -> some View {
        let script = draft.previewProject

        Section {
            VStack(alignment: .leading, spacing: 10) {
                ScriptHeader(script: script)
                Group {
                    Text(source)
                    if let replaced = replacedScript(for: draft) {
                        Label("Replaces “\(replaced.title)”", systemImage: "arrow.triangle.2.circlepath")
                            .labelIconToTitleSpacing(6)
                            .accessibilityIdentifier("script.import.replaces")
                    }
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
        }

        if let notes = script.trimmedNotes {
            Section {
                ScriptNotes(text: notes)
                    .accessibilityIdentifier("script.import.notes")
            }
        }

        Section("Script") {
            ScriptFormattedBodyView(text: draft.body)
                .padding(.vertical, 4)
                .accessibilityIdentifier("script.import.body")
        }
    }

    // MARK: Several scripts

    private var batchSection: some View {
        Section {
            ForEach(pending.drafts) { draft in
                DisclosureGroup {
                    ScriptFormattedBodyView(text: draft.body)
                        .padding(.vertical, 4)
                } label: {
                    ScriptRowView(
                        script: draft.previewProject,
                        badge: replacedScript(for: draft) == nil ? nil : "Updates existing"
                    )
                }
            }
        } header: {
            Text(source)
        }
    }

    // MARK: Buttons

    private var bottomBar: some View {
        VStack(spacing: 12) {
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(WT.caution)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("script.import.error")
            }
            if pending.isBatch {
                Button { save() } label: {
                    Text("Save \(pending.drafts.count) Scripts")
                        .monospacedDigit()
                        .frame(maxWidth: .infinity)
                }
                .witnessProminent()
                .accessibilityIdentifier("script.import.save")
            } else {
                // Side by side, or stacked when the text is very large.
                let layout = dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(spacing: 12))
                    : AnyLayout(HStackLayout(spacing: 12))
                layout {
                    Button { save() } label: {
                        Text("Save").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glass)
                    .controlSize(.large)
                    .accessibilityIdentifier("script.import.save")

                    Button { save(andRecord: true) } label: {
                        Text("Save & Record").frame(maxWidth: .infinity)
                    }
                    .witnessProminent()
                    .disabled(store.phase.isActivelyRecording)
                    .accessibilityIdentifier("script.import.save_record")
                }
            }
        }
        .disabled(isSaving || pending.drafts.isEmpty)
        .modifier(ScriptBottomButtonLayout())
    }

    // MARK: Facts

    private var source: String {
        pending.sourceLabel.lowercased() == "link" ? "From a link" : "From \(pending.sourceLabel)"
    }

    private func replacedScript(for draft: ScriptDraft) -> ScriptProject? {
        guard let id = draft.scriptID else { return nil }
        return store.scripts.first { $0.id == id }
    }

    // MARK: Save

    /// Record only loads the script into the teleprompter. Filming still starts with the shutter.
    private func save(andRecord: Bool = false) {
        guard !isSaving, let backend = store.backend else { return }
        isSaving = true
        errorMessage = nil
        Task {
            do {
                let saved = try await backend.importScriptDrafts(pending.drafts)
                WT.hapticNotify(.success)
                if andRecord, let script = saved.first {
                    backend.activateScriptForRecording(script)
                    router.dismissAll()
                    return
                }
                let only = saved.count == 1 ? saved.first : nil
                store.showToast(only.map { "Saved “\($0.title)”" } ?? "Saved \(saved.count) scripts")
                // Opened from the Scripts list, this sheet sits on top of it and has to go first.
                if router.activeSheet == .scripts { onClose() }
                router.openScripts(scriptID: only?.id)
            } catch {
                isSaving = false
                errorMessage = error.localizedDescription
                WT.hapticNotify(.error)
            }
        }
    }
}

private extension ScriptDraft {
    /// The script this draft would become, for drawing only.
    var previewProject: ScriptProject {
        ScriptProject(
            id: scriptID ?? draftKey.uuidString,
            title: title,
            body: body,
            notes: notes,
            camera: camera,
            wpm: wpm,
            beats: beats
        )
    }
}
