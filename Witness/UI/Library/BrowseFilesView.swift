import SwiftUI
import UIKit
import QuickLook

/// Every file inside one recording, grouped and read-only. Pushed inside the Library's navigation stack.
/// Nothing here can delete a file, because the recording's file check covers all of them.
struct BrowseFilesView: View {
    let store: WitnessStore
    let bundle: RecordingBundle

    @State private var groups: [BundleFileGroup]?
    @State private var textItem: BundleFileItem?
    @State private var sheet: FileSheet?

    private var shownGroups: [BundleFileGroup] {
        (groups ?? []).filter { !$0.items.isEmpty }
    }

    var body: some View {
        List {
            ForEach(shownGroups) { group in
                Section(group.kind.label) {
                    ForEach(group.items) { item in
                        row(item)
                    }
                }
            }
            if !shownGroups.isEmpty {
                Section {
                } footer: {
                    Text(totals)
                        .monospacedDigit()
                        .frame(maxWidth: .infinity)
                        .accessibilityIdentifier("files.footer")
                }
            }
        }
        .witnessSheetForm()
        .overlay {
            if groups == nil {
                ProgressView()
                    .accessibilityLabel("Loading files")
            } else if shownGroups.isEmpty {
                ContentUnavailableView("No files", systemImage: "folder")
            }
        }
        .overlay(alignment: .top) { LibraryToast(store: store) }
        .navigationTitle("Files")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $textItem) { item in
            FileTextView(item: item)
        }
        .sheet(item: $sheet) { sheet in
            sheetContent(sheet)
                .ignoresSafeArea()
                .preferredColorScheme(.dark)
        }
        .task(id: bundle.id) {
            groups = await store.backend?.bundleFiles(for: bundle) ?? []
        }
        .accessibilityIdentifier("files.list")
    }

    @ViewBuilder
    private func sheetContent(_ sheet: FileSheet) -> some View {
        switch sheet {
        case .preview(let url):
            QuickLookSheet(url: url)
        case .share(let url):
            ShareSheet(items: [url])
                .presentationDetents([.medium, .large])
        }
    }

    private var totals: String {
        let count = shownGroups.reduce(0) { $0 + $1.items.count }
        let bytes = shownGroups.reduce(Int64(0)) { $0 + $1.sizeBytes }
        return "\(count) \(count == 1 ? "file" : "files") · \(Formatters.bytes(bytes))"
    }

    private func row(_ item: BundleFileItem) -> some View {
        let kind = FileOpenKind(item)

        return Button {
            open(item, as: kind)
        } label: {
            HStack(spacing: 14) {
                Image(systemName: FileOpenKind.symbol(for: item))
                    .foregroundStyle(.secondary)
                    .frame(width: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    HStack(spacing: 4) {
                        Text(item.relPath)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text("· \(Formatters.bytes(item.sizeBytes))")
                            .monospacedDigit()
                            .fixedSize()
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: kind == .share ? "square.and.arrow.up" : "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .frame(minHeight: WT.hitMin)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .contextMenu { actions(item) }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            actions(item).tint(.gray)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(item.title), \(item.fileName), \(Formatters.bytes(item.sizeBytes))")
        .accessibilityHint(kind == .share ? "Shares this file" : "Opens this file")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("files.row.\(item.relPath)")
    }

    @ViewBuilder
    private func actions(_ item: BundleFileItem) -> some View {
        Button("Share", systemImage: "square.and.arrow.up") { sheet = .share(item.url) }
        if FileOpenKind.canQuickLook(item) {
            Button("Quick Look", systemImage: "eye") { sheet = .preview(item.url) }
        }
    }

    private func open(_ item: BundleFileItem, as kind: FileOpenKind) {
        switch kind {
        case .text: textItem = item
        case .preview: sheet = .preview(item.url)
        case .share: sheet = .share(item.url)
        }
    }
}

private enum FileSheet: Identifiable {
    case preview(URL)
    case share(URL)

    var id: String {
        switch self {
        case .preview(let url): "preview_\(url.path)"
        case .share(let url): "share_\(url.path)"
        }
    }
}

/// What a tap does, decided by what iOS can really show.
@MainActor
private enum FileOpenKind {
    case text, preview, share

    private static let textTypes: Set<String> = ["json", "jsonl", "csv", "txt", "log", "usda"]
    private static let maxTextBytes: Int64 = 1_048_576

    init(_ item: BundleFileItem) {
        if Self.textTypes.contains(item.url.pathExtension.lowercased()), item.sizeBytes <= Self.maxTextBytes {
            self = .text
        } else {
            self = Self.canQuickLook(item) ? .preview : .share
        }
    }

    static func canQuickLook(_ item: BundleFileItem) -> Bool {
        // Raw sensor data has no useful preview, whatever the system guesses about its type.
        guard item.url.pathExtension.lowercased() != "bin" else { return false }
        return QLPreviewController.canPreview(item.url as NSURL)
    }

    static func symbol(for item: BundleFileItem) -> String {
        switch item.url.pathExtension.lowercased() {
        case "mov", "mp4": "film"
        case "wav", "caf", "m4a", "aif", "aiff": "waveform"
        case "png", "jpg", "jpeg", "heic", "dng", "tif", "tiff": "photo"
        case "exr", "hdr": "sun.max"
        case "obj", "ply", "glb", "usdz", "usda", "usdc", "arexperience": "cube"
        case "bin": "square.3.layers.3d"
        case "csv": "tablecells"
        case "pdf": "doc.richtext"
        default: "doc.text"
        }
    }
}

// MARK: - Text

private struct FileTextView: View {
    let item: BundleFileItem

    @State private var text: String?
    @State private var didFail = false

    var body: some View {
        ZStack {
            if let text {
                MonospacedText(text: text)
                    .ignoresSafeArea()
            } else if didFail {
                ContentUnavailableView("This file can’t be read", systemImage: "doc.text")
            } else {
                ProgressView()
                    .accessibilityLabel("Loading file")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(item.title)
        .navigationSubtitle(item.fileName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                ShareLink(item: item.url)
                    .accessibilityIdentifier("files.text.share")
            }
        }
        .task(id: item.id) {
            let url = item.url
            let loaded = await Task.detached(priority: .userInitiated) {
                (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) }
            }.value
            text = loaded
            didFail = loaded == nil
        }
    }
}

/// UITextView lays out only what is on screen, so a 1 MB log scrolls smoothly and stays selectable.
private struct MonospacedText: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.backgroundColor = .clear
        view.textColor = .label
        view.font = UIFontMetrics(forTextStyle: .footnote)
            .scaledFont(for: .monospacedSystemFont(ofSize: 12, weight: .regular))
        view.adjustsFontForContentSizeCategory = true
        view.alwaysBounceVertical = true
        view.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 24, right: 12)
        view.accessibilityIdentifier = "files.text"
        view.text = text
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        if view.text != text { view.text = text }
    }
}
