import AppIntents
import Foundation

enum ScriptCameraAppEnum: String, AppEnum, Sendable {
    case front, back, both

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Camera"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .front: "Front", .back: "Back", .both: "Both",
    ]

    var hint: ScriptCameraHint {
        switch self {
        case .front: .front
        case .back: .back
        case .both: .both
        }
    }
}

struct ScriptEntity: AppEntity, Sendable {
    let id: String
    let title: String
    let readTime: String

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Script"
    static let defaultQuery = ScriptEntityQuery()

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)", subtitle: "\(readTime)")
    }

    init(_ project: ScriptProject) {
        id = project.id
        title = project.title
        readTime = project.estimatedReadTimeLabel
    }
}

struct ScriptEntityQuery: EntityQuery, EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [ScriptEntity] {
        let store = ScriptStore()
        return identifiers.compactMap { store.script(id: $0).map(ScriptEntity.init) }
    }

    func suggestedEntities() async throws -> [ScriptEntity] {
        ScriptStore().list().filter { !$0.isArchived }.map(ScriptEntity.init)
    }

    func entities(matching string: String) async throws -> [ScriptEntity] {
        ScriptStore().list().filter {
            $0.title.localizedCaseInsensitiveContains(string) || $0.id.localizedCaseInsensitiveContains(string)
        }.map(ScriptEntity.init)
    }
}

struct AddScriptIntent: AppIntent {
    static let title: LocalizedStringResource = "Add Script to Witness"
    static let description = IntentDescription("Saves a script to Witness for the teleprompter.")
    static let supportedModes: IntentModes = .background

    @Parameter(title: "Title") var title: String
    @Parameter(title: "Script") var body: String
    @Parameter(title: "Notes") var notes: String?
    @Parameter(title: "Camera") var camera: ScriptCameraAppEnum?
    @Parameter(title: "Words per Minute") var wpm: Int?
    @Parameter(title: "Script ID") var scriptID: String?

    func perform() async throws -> some IntentResult & ReturnsValue<ScriptEntity> & ProvidesDialog {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = ScriptDocumentParser.normalizeText(body).trimmingCharacters(in: .whitespacesAndNewlines)
        let id = scriptID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !id.isEmpty, !ScriptDocumentParser.isValidScriptID(id) { throw ScriptError.invalidID(id) }

        var draft = text.hasPrefix("---")
            ? ScriptDocumentParser.parseMarkdown(text, fallbackTitle: name)
            : ScriptDraft(title: name, body: text)
        if let parsedID = draft.scriptID, !ScriptDocumentParser.isValidScriptID(parsedID) {
            throw ScriptError.invalidID(parsedID)
        }
        if !id.isEmpty { draft.scriptID = id }
        if !name.isEmpty { draft.title = name }
        if let notes { draft.notes = notes.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let camera { draft.camera = camera.hint }
        if let wpm { draft.wpm = ScriptProject.clampWPM(wpm) }

        let saved = try ScriptStore().upsert(draft)
        await ScriptIntentBridge.notifyScriptsChanged()
        return .result(value: ScriptEntity(saved), dialog: "Saved \"\(saved.title)\" to Witness.")
    }
}

struct OpenScriptIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Script in Witness"
    static let description = IntentDescription("Opens a saved script in Witness.")
    static let supportedModes: IntentModes = .foreground(.immediate)

    @Parameter(title: "Script") var script: ScriptEntity

    func perform() async throws -> some IntentResult {
        await ScriptIntentBridge.requestOpenScript(id: script.id)
        return .result()
    }
}

struct WitnessShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: AddScriptIntent(),
            phrases: ["Add a script to \(.applicationName)", "Save a script in \(.applicationName)"],
            shortTitle: "Add Script",
            systemImageName: "doc.badge.plus"
        )
        AppShortcut(
            intent: OpenScriptIntent(),
            phrases: ["Open a script in \(.applicationName)", "Open \(\.$script) in \(.applicationName)"],
            shortTitle: "Open Script",
            systemImageName: "text.alignleft"
        )
    }
}
