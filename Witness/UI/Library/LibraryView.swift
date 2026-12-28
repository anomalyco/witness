import SwiftUI
import UIKit

// MARK: - Library View

struct LibraryView: View {
    let store: WitnessStore
    let router: WitnessRouter

    @State private var query: String = ""
    @State private var selectedFilter: LibraryFilter = .all
    @State private var inspectedBundle: RecordingBundle?
    @State private var showOffload: Bool = false
    @State private var pendingDelete: RecordingBundle?
    @State private var deletingID: String?
    @State private var isDeletingEmpty: Bool = false
    @State private var localToast: String?
    @FocusState private var isSearchFocused: Bool

    #if DEBUG || targetEnvironment(simulator)
    @State private var isSeedingDemo: Bool = false
    #endif

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    private var isCompactHeight: Bool {
        verticalSizeClass == .compact
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @MainActor
    private var totalBytes: Int64 {
        store.recordings.reduce(Int64(0)) { $0 + max(0, $1.sizeBytes) }
    }

    @MainActor
    private var emptyCount: Int {
        store.recordings.reduce(0) { $0 + (Self.isEmptyBundle($1) ? 1 : 0) }
    }

    @MainActor
    private var filterCounts: [LibraryFilter: Int] {
        var counts: [LibraryFilter: Int] = [:]
        counts.reserveCapacity(LibraryFilter.allCases.count)
        for filter in LibraryFilter.allCases {
            counts[filter] = 0
        }
        for bundle in store.recordings {
            for filter in LibraryFilter.allCases where filter.matches(bundle) {
                counts[filter, default: 0] += 1
            }
        }
        return counts
    }

    @MainActor
    private var filteredRecordings: [RecordingBundle] {
        let tokens = trimmedQuery
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        return store.recordings.filter { bundle in
            guard selectedFilter.matches(bundle) else { return false }
            guard !tokens.isEmpty else { return true }
            return tokens.allSatisfy { Self.matchesToken($0, in: bundle) }
        }
    }

    var body: some View {
        let counts = filterCounts
        let filtered = filteredRecordings
        let groups = makeDayGroups(from: filtered)
        let empty = emptyCount

        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                WitnessSheetHeader(
                    title: "Library",
                    subtitle: "\(store.recordings.count) \(store.recordings.count == 1 ? "take" : "takes") · \(Formatters.bytes(totalBytes))",
                    onClose: { router.activeSheet = nil },
                    closeID: "library.close"
                ) {
                    offloadButton
                }

                controlsChrome(counts: counts)

                Rectangle()
                    .fill(WT.hairlineSoft)
                    .frame(height: WT.hairlineWidth)

                contentArea(groups: groups, emptyCount: empty)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let toast = localToast {
                TimedToastView(message: toast) {
                    withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                        if store.statusToast == toast {
                            store.statusToast = nil
                        }
                        localToast = nil
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
                .transition(.opacity)
            }
        }
        .background(WT.sheet.ignoresSafeArea())
        .tint(WT.ink)
        .preferredColorScheme(.dark)
        .task {
            store.backend?.refreshStorageTargets()
            await store.backend?.refreshLibrary()
        }
        .onChange(of: store.recordings) { _, updated in
            if let pending = pendingDelete, !updated.contains(where: { $0.id == pending.id }) {
                pendingDelete = nil
            }
            if !store.isLoadingLibrary,
               let inspected = inspectedBundle,
               !updated.contains(where: { $0.id == inspected.id }) {
                inspectedBundle = nil
            }
        }
        .onChange(of: selectedFilter) { _, _ in
            pendingDelete = nil
        }
        .onChange(of: router.activeSheet) { oldValue, newValue in
            if oldValue == .library, newValue != .library {
                inspectedBundle = nil
                showOffload = false
            }
        }
        .sheet(isPresented: $showOffload) {
            OffloadSheetView(store: store, selectedBundle: nil) {
                showOffload = false
            }
            .presentationBackground(WT.sheet)
            .presentationDragIndicator(.visible)
        }
        .fullScreenCover(item: $inspectedBundle) { bundle in
            let current = store.recordings.first(where: { $0.id == bundle.id }) ?? bundle
            InspectorView(
                store: store,
                router: router,
                bundle: current,
                initialTab: nil,
                onClose: {
                    inspectedBundle = nil
                }
            )
        }
    }

    // MARK: - Header & Controls Chrome

    @MainActor
    private var offloadButton: some View {
        Button {
            WT.hapticLight()
            isSearchFocused = false
            showOffload = true
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "wifi")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(store.offload.isRunning ? WT.ink : WT.inkSecondary)
                    .frame(width: 32, height: 32)
                    .background(WT.row, in: .circle)

                if store.offload.isRunning {
                    Circle()
                        .fill(WT.ok)
                        .frame(width: 7, height: 7)
                        .overlay {
                            Circle().stroke(WT.sheet, lineWidth: 1.5)
                        }
                        .offset(x: -1, y: 1)
                }
            }
            .frame(width: WT.hitMin, height: WT.hitMin)
            .contentShape(Rectangle())
        }
        .buttonStyle(WitnessPressStyle())
        .padding(.trailing, -6)
        .accessibilityLabel(store.offload.isRunning ? "Wi-Fi offload, active" : "Wi-Fi offload")
        .accessibilityIdentifier("library.offload")
    }

    @MainActor
    @ViewBuilder
    private func controlsChrome(counts: [LibraryFilter: Int]) -> some View {
        if isCompactHeight {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    searchBar
                        .frame(minWidth: 200, maxWidth: .infinity)
                    storageSelector(alignment: .trailing)
                        .frame(maxWidth: 280, alignment: .trailing)
                }
                .padding(.horizontal, 16)

                filterStrip(counts: counts)
                    .padding(.bottom, 2)
            }
        } else {
            VStack(spacing: 0) {
                searchBar
                    .padding(.horizontal, 16)

                filterStrip(counts: counts)
                    .padding(.top, 2)

                storageSelector(alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.bottom, store.storageTargets.count > 1 ? 2 : 6)
            }
        }
    }

    @MainActor
    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(WT.inkTertiary)
                .padding(.leading, 12)
                .accessibilityHidden(true)

            TextField(
                "Search takes, slate, notes",
                text: $query,
                prompt: Text("Search takes, slate, notes").foregroundStyle(WT.inkTertiary)
            )
            .font(.system(size: 14.5))
            .foregroundStyle(WT.ink)
            .tint(WT.ink)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled(true)
            .submitLabel(.search)
            .lineLimit(1)
            .focused($isSearchFocused)
            .frame(maxWidth: .infinity, minHeight: WT.hitMin)
            .accessibilityLabel("Search takes, slate, notes")
            .accessibilityIdentifier("library.search")

            if !query.isEmpty {
                Button {
                    query = ""
                    WT.hapticLight()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(WT.inkTertiary)
                        .frame(width: WT.hitMin, height: WT.hitMin)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
                .accessibilityIdentifier("library.search.clear")
            } else {
                Spacer()
                    .frame(width: 10)
            }
        }
        .frame(height: WT.hitMin)
        .background {
            RoundedRectangle(cornerRadius: WT.radiusSM, style: .continuous)
                .fill(WT.row)
                .overlay {
                    RoundedRectangle(cornerRadius: WT.radiusSM, style: .continuous)
                        .strokeBorder(
                            isSearchFocused ? WT.hairlineStrong : WT.hairlineSoft,
                            lineWidth: WT.hairlineWidth
                        )
                }
                .frame(height: 38)
        }
    }

    @MainActor
    private func filterStrip(counts: [LibraryFilter: Int]) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(LibraryFilter.allCases) { filter in
                    filterChip(filter, count: counts[filter] ?? 0)
                }
            }
            .padding(.leading, 16)
            .padding(.trailing, 24)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .mask(EdgeFadeMask(leading: 12, trailing: 20))
    }

    @MainActor
    private func filterChip(_ filter: LibraryFilter, count: Int) -> some View {
        let isSelected = selectedFilter == filter
        let showCount = isSelected || (filter == .issues && count > 0)
        let countColor: Color = isSelected ? WT.base.opacity(0.65) : WT.warn

        return Button {
            guard selectedFilter != filter else { return }
            WT.hapticSelect()
            withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                selectedFilter = filter
            }
        } label: {
            HStack(spacing: 5) {
                Text(filter.label)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? WT.base : WT.inkSecondary)

                if showCount {
                    Text("\(count)")
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .foregroundStyle(countColor)
                }
            }
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background(isSelected ? WT.ink : WT.row, in: .capsule)
            .overlay {
                Capsule()
                    .strokeBorder(
                        isSelected ? Color.clear : WT.hairlineSoft,
                        lineWidth: WT.hairlineWidth
                    )
            }
            .frame(minHeight: WT.hitMin)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(showCount ? "\(filter.label), \(count)" : filter.label)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("library.filter.\(filter.rawValue)")
    }

    @MainActor
    private var activeStorageInfo: (summary: String, isExternal: Bool, hasWarning: Bool) {
        if let target = store.activeStorageTarget {
            let detail = target.isConnected
                ? "\(Formatters.bytes(target.freeBytes)) free"
                : "Disconnected"
            let hasWarning = !target.isConnected || !target.warnings.isEmpty
            return ("\(target.name) · \(detail)", target.kind != .internalDisk, hasWarning)
        }
        let summary = "\(store.telemetry.storageName) · \(Formatters.bytes(store.telemetry.freeBytes)) free"
        return (summary, store.telemetry.storageIsExternal, false)
    }

    @MainActor
    @ViewBuilder
    private func storageSelector(alignment: Alignment) -> some View {
        let info = activeStorageInfo
        let hasMultiple = store.storageTargets.count > 1

        if hasMultiple {
            Menu {
                ForEach(store.storageTargets) { target in
                    let isCurrent = target.id == store.activeStorageTarget?.id
                    let isSelectable = target.kind != .avExternal || target.url != nil
                    let detail = !isSelectable
                        ? "Add SSD Folder in Settings"
                        : (target.isConnected ? "\(Formatters.bytes(target.freeBytes)) free" : "Disconnected")
                    Button {
                        guard !isCurrent, isSelectable, target.isConnected else { return }
                        WT.hapticSelect()
                        pendingDelete = nil
                        store.backend?.selectStorageTarget(id: target.id)
                        Task { @MainActor in
                            await store.backend?.refreshLibrary()
                        }
                    } label: {
                        Label {
                            Text("\(target.name) · \(detail)")
                        } icon: {
                            Image(
                                systemName: (isCurrent && isSelectable)
                                    ? "checkmark"
                                    : (target.kind == .internalDisk ? "internaldrive" : "externaldrive")
                            )
                        }
                    }
                    .disabled((!target.isConnected || !isSelectable) && !isCurrent)
                }
            } label: {
                storageLabel(
                    summary: info.summary,
                    isExternal: info.isExternal,
                    hasWarning: info.hasWarning,
                    hasMenu: true
                )
                .frame(minHeight: WT.hitMin, alignment: alignment)
                .contentShape(Rectangle())
            }
            .tint(WT.ink)
            .accessibilityLabel("Storage: \(info.summary)")
            .accessibilityHint("Switch active storage target")
            .accessibilityIdentifier("library.storage")
        } else {
            storageLabel(
                summary: info.summary,
                isExternal: info.isExternal,
                hasWarning: info.hasWarning,
                hasMenu: false
            )
            .frame(minHeight: isCompactHeight ? WT.hitMin : 28, alignment: alignment)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Storage: \(info.summary)")
            .accessibilityIdentifier("library.storage")
        }
    }

    private func storageLabel(
        summary: String,
        isExternal: Bool,
        hasWarning: Bool,
        hasMenu: Bool
    ) -> some View {
        HStack(spacing: 6) {
            Image(systemName: isExternal ? "externaldrive" : "internaldrive")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(WT.inkTertiary)

            Text(summary)
                .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                .foregroundStyle(WT.inkSecondary)
                .lineLimit(1)
                .truncationMode(.middle)

            if hasWarning {
                Circle()
                    .fill(WT.warn)
                    .frame(width: 6, height: 6)
            }

            if hasMenu {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(WT.inkTertiary)
            }
        }
    }

    // MARK: - Inline Recovery Notice

    @MainActor
    private var recoveryDetailText: String {
        let items = store.recoveries
        guard let first = items.first else { return "" }
        let firstAction = first.actions.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if items.count == 1 {
            return firstAction.isEmpty ? first.bundleName : "\(first.bundleName) · \(firstAction)"
        }
        let shown = items.prefix(2).map(\.bundleName).joined(separator: ", ")
        let extra = items.count - 2
        let names = extra > 0 ? "\(shown) +\(extra) more" : shown
        return firstAction.isEmpty ? names : "\(names) · \(firstAction)"
    }

    @MainActor
    private var recoveryNotice: some View {
        let detail = recoveryDetailText
        return HStack(alignment: .center, spacing: 10) {
            Circle()
                .fill(WT.warn)
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text("\(store.recoveries.count) recovered after interruption")
                    .font(.system(size: 13.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(WT.ink)
                    .lineLimit(1)

                if !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 12))
                        .foregroundStyle(WT.inkSecondary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("library.recovery")

            Button {
                WT.hapticLight()
                withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                    store.recoveries.removeAll()
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(WT.inkSecondary)
                    .frame(width: WT.hitMin, height: WT.hitMin)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WitnessPressStyle())
            .accessibilityLabel("Dismiss recovery notice")
            .accessibilityIdentifier("library.recovery.dismiss")
        }
        .padding(.leading, 12)
        .padding(.trailing, 2)
        .padding(.vertical, 6)
        .background(WT.row, in: RoundedRectangle(cornerRadius: WT.radiusSM, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: WT.radiusSM, style: .continuous)
                .strokeBorder(WT.hairlineSoft, lineWidth: WT.hairlineWidth)
        }
        .transition(.opacity)
    }

    // MARK: - Main Content Area

    @MainActor
    @ViewBuilder
    private func contentArea(groups: [DayGroup], emptyCount: Int) -> some View {
        if store.isLoadingLibrary && store.recordings.isEmpty {
            VStack {
                Spacer()
                ProgressView()
                    .controlSize(.regular)
                    .tint(WT.ink)
                    .accessibilityLabel("Loading library")
                    .accessibilityIdentifier("library.loading")
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if store.recordings.isEmpty {
            emptyLibraryView
        } else if groups.isEmpty {
            emptyFilteredView
        } else {
            recordingsList(groups: groups, emptyCount: emptyCount)
        }
    }

    @MainActor
    private func recordingsList(groups: [DayGroup], emptyCount: Int) -> some View {
        List {
            if !store.recoveries.isEmpty {
                Section {
                    recoveryNotice
                        .buttonStyle(.plain)
                        .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 4, trailing: 16))
                        .listRowBackground(WT.sheet)
                        .listRowSeparator(.hidden)
                }
                .listSectionSeparator(.hidden)
            }

            ForEach(groups) { group in
                let lastID = group.items.last?.id
                Section {
                    ForEach(group.items) { bundle in
                        let isConfirming = pendingDelete?.id == bundle.id
                        let isLast = bundle.id == lastID

                        LibraryRowView(
                            store: store,
                            bundle: bundle,
                            isConfirmingDelete: isConfirming,
                            isDeleting: deletingID == bundle.id,
                            onOpen: {
                                WT.hapticLight()
                                isSearchFocused = false
                                pendingDelete = nil
                                inspectedBundle = bundle
                            },
                            onCancelDelete: {
                                withAnimation(WT.motion(.spring(duration: 0.3, bounce: 0), reduce: reduceMotion)) {
                                    pendingDelete = nil
                                }
                            },
                            onConfirmDelete: {
                                confirmDelete(bundle)
                            }
                        )
                        .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
                        .listRowBackground(WT.sheet)
                        .listRowSeparator(.hidden, edges: .top)
                        .listRowSeparator(isLast ? .hidden : .visible, edges: .bottom)
                        .listRowSeparatorTint(WT.hairlineSoft)
                        .alignmentGuide(.listRowSeparatorLeading) { _ in
                            isConfirming ? 0 : 68
                        }
                        .alignmentGuide(.listRowSeparatorTrailing) { d in
                            d[.trailing]
                        }
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            Button {
                                WT.hapticSelect()
                                Task { @MainActor in
                                    await store.backend?.toggleFlag(bundle)
                                }
                            } label: {
                                Label(
                                    bundle.flagged ? "Unflag" : "Flag",
                                    systemImage: bundle.flagged ? "flag.slash" : "flag.fill"
                                )
                            }
                            .tint(WT.warn)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button {
                                WT.hapticLight()
                                isSearchFocused = false
                                withAnimation(WT.motion(.spring(duration: 0.3, bounce: 0), reduce: reduceMotion)) {
                                    pendingDelete = bundle
                                }
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                            .tint(WT.tally)
                        }
                    }
                } header: {
                    Text(group.title)
                        .font(WT.sectionFont())
                        .foregroundStyle(WT.inkSecondary)
                        .textCase(nil)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.top, 12)
                        .padding(.bottom, 6)
                        .background(WT.sheet)
                        .listRowInsets(EdgeInsets())
                }
                .listSectionSeparator(.hidden)
            }

        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(WT.sheet)
        .scrollEdgeEffectStyle(.soft, for: .vertical)
        .scrollDismissesKeyboard(.interactively)
        .contentMargins(.bottom, 16, for: .scrollContent)
        .refreshable {
            await store.backend?.refreshLibrary()
        }
        .accessibilityIdentifier("library.list")
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if emptyCount > 0 {
                VStack(spacing: 0) {
                    Rectangle()
                        .fill(WT.hairlineSoft)
                        .frame(height: WT.hairlineWidth)

                    InPlaceConfirmButton(
                        title: "Delete \(emptyCount) empty",
                        confirmTitle: "Delete \(emptyCount)",
                        prompt: emptyCount == 1
                            ? "Remove 1 empty take with no recorded media?"
                            : "Remove \(emptyCount) empty takes with no recorded media?",
                        symbol: "trash",
                        accessibilityID: "library.delete_empty"
                    ) {
                        deleteEmpty()
                    }
                    .disabled(isDeletingEmpty)
                    .opacity(isDeletingEmpty ? 0.6 : 1.0)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
                .background(WT.sheet)
            }
        }
    }

    // MARK: - Empty States

    @MainActor
    private var emptyLibraryView: some View {
        centeredScrollContainer {
            VStack(spacing: 12) {
                WitnessMark(size: 40)
                    .padding(.bottom, 2)

                Text("No takes yet")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(WT.ink)
                    .accessibilityIdentifier("library.empty")

                Text("Recorded shots, 3D scans, HDRI probes, and room tone appear here.")
                    .font(.system(size: 14))
                    .foregroundStyle(WT.inkSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 290)
                    .fixedSize(horizontal: false, vertical: true)

                #if DEBUG || targetEnvironment(simulator)
                seedDemoButton
                    .padding(.top, 8)
                #endif
            }
        }
    }

    #if DEBUG || targetEnvironment(simulator)
    @MainActor
    private var seedDemoButton: some View {
        Button {
            guard !isSeedingDemo else { return }
            WT.hapticLight()
            isSeedingDemo = true
            Task { @MainActor in
                await store.backend?.seedDemoBundlesIfNeeded(force: true)
                await store.backend?.refreshLibrary()
                isSeedingDemo = false
            }
        } label: {
            HStack(spacing: 8) {
                if isSeedingDemo {
                    ProgressView()
                        .controlSize(.small)
                        .tint(WT.ink)
                }
                Text(isSeedingDemo ? "Loading demo takes…" : "Load demo takes")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(WT.ink)
            }
            .padding(.horizontal, 18)
            .frame(minHeight: WT.hitMin)
            .background(WT.row, in: RoundedRectangle(cornerRadius: WT.radiusSM, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: WT.radiusSM, style: .continuous)
                    .strokeBorder(WT.hairlineSoft, lineWidth: WT.hairlineWidth)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(WitnessPressStyle())
        .disabled(isSeedingDemo)
        .accessibilityLabel("Load demo takes")
        .accessibilityIdentifier("library.seed_demo")
    }
    #endif

    @MainActor
    private var emptyFilteredView: some View {
        let subtitle: String = {
            if !trimmedQuery.isEmpty && selectedFilter != .all {
                return "Nothing matches “\(trimmedQuery)” in \(selectedFilter.label)."
            }
            if !trimmedQuery.isEmpty {
                return "Nothing matches “\(trimmedQuery)”."
            }
            return "No items in \(selectedFilter.label)."
        }()

        return centeredScrollContainer {
            VStack(spacing: 10) {
                Image(systemName: trimmedQuery.isEmpty ? "line.3.horizontal.decrease.circle" : "magnifyingglass")
                    .font(.system(size: 26, weight: .regular))
                    .foregroundStyle(WT.inkTertiary)
                    .padding(.bottom, 2)
                    .accessibilityHidden(true)

                Text("No matching takes")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(WT.ink)
                    .accessibilityIdentifier("library.empty_filtered")

                Text(subtitle)
                    .font(.system(size: 13.5))
                    .foregroundStyle(WT.inkSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 280)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    WT.hapticLight()
                    withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                        query = ""
                        selectedFilter = .all
                        pendingDelete = nil
                    }
                } label: {
                    Text("Clear filters")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(WT.base)
                        .padding(.horizontal, 18)
                        .frame(minHeight: WT.hitMin)
                        .background(WT.ink, in: RoundedRectangle(cornerRadius: WT.radiusSM, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle())
                .padding(.top, 8)
                .accessibilityLabel("Clear filters")
                .accessibilityIdentifier("library.clear_filters")
            }
        }
    }

    @MainActor
    private func centeredScrollContainer<Content: View>(
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        GeometryReader { geo in
            ScrollView {
                VStack(spacing: 0) {
                    if !store.recoveries.isEmpty {
                        recoveryNotice
                            .padding(.horizontal, 16)
                            .padding(.top, 12)
                    }
                    Spacer(minLength: 24)
                    content()
                        .padding(.horizontal, 24)
                    Spacer(minLength: 32)
                }
                .frame(maxWidth: .infinity, minHeight: geo.size.height)
            }
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .scrollEdgeEffectStyle(.soft, for: .vertical)
            .refreshable {
                await store.backend?.refreshLibrary()
            }
        }
    }

    // MARK: - Actions & Helpers

    @MainActor
    private func confirmDelete(_ bundle: RecordingBundle) {
        guard deletingID == nil else { return }
        WT.hapticNotify(.warning)
        deletingID = bundle.id
        let cacheKey = ThumbnailCache.key(for: bundle)
        Task { @MainActor in
            await store.backend?.deleteRecording(bundle)
            ThumbnailCache.shared.removeImage(forKey: cacheKey)
            deletingID = nil
            if pendingDelete?.id == bundle.id {
                withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                    pendingDelete = nil
                }
            }
        }
    }

    @MainActor
    private func deleteEmpty() {
        guard !isDeletingEmpty else { return }
        isDeletingEmpty = true
        Task { @MainActor in
            let removed = await store.backend?.deleteEmptyRecordings() ?? 0
            isDeletingEmpty = false
            let message: String
            if removed == 0 {
                message = "No empty takes to delete"
            } else if removed == 1 {
                message = "Deleted 1 empty take"
            } else {
                message = "Deleted \(removed) empty takes"
            }
            store.showToast(message)
            withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                localToast = message
            }
        }
    }

    @MainActor
    private func makeDayGroups(from bundles: [RecordingBundle]) -> [DayGroup] {
        guard !bundles.isEmpty else { return [] }
        let calendar = Calendar.current
        let grouped = Dictionary(grouping: bundles) { calendar.startOfDay(for: $0.date) }
        return grouped.keys
            .sorted(by: >)
            .map { dayStart in
                let items = (grouped[dayStart] ?? []).sorted { lhs, rhs in
                    if lhs.date != rhs.date { return lhs.date > rhs.date }
                    return lhs.name.localizedStandardCompare(rhs.name) == .orderedDescending
                }
                return DayGroup(
                    dayStart: dayStart,
                    title: LibraryDateFormatters.dayTitle(for: dayStart, calendar: calendar),
                    items: items
                )
            }
    }

    private static func matchesToken(_ token: String, in bundle: RecordingBundle) -> Bool {
        if bundle.name.localizedCaseInsensitiveContains(token) { return true }
        if let slate = bundle.slateCode, slate.localizedCaseInsensitiveContains(token) { return true }
        if bundle.notes.localizedCaseInsensitiveContains(token) { return true }
        if bundle.formatSummary.localizedCaseInsensitiveContains(token) { return true }
        if bundle.modeName.localizedCaseInsensitiveContains(token) { return true }
        return false
    }

    private static func isEmptyBundle(_ b: RecordingBundle) -> Bool {
        BundleLibrary.isEmptyBundle(b)
    }

    /// Returns `true` when `audio/` contains any non-empty (`> 44` B) `.wav` or `.caf` stem
    /// (such as standalone wild tracks `audio/wild_*.wav`), which are not yet flagged by
    /// `hasRoomTone` / `hasIR` on `RecordingBundle`.
    static func hasAudioStems(in bundle: RecordingBundle) -> Bool {
        let audioDir = bundle.url.appending(path: "audio")
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: audioDir,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            return false
        }
        let keySet = Set(keys)
        for file in entries {
            let ext = file.pathExtension.lowercased()
            guard ext == "wav" || ext == "caf" else { continue }
            guard let vals = try? file.resourceValues(forKeys: keySet),
                  vals.isRegularFile == true,
                  let size = vals.fileSize,
                  size > 44 else {
                continue
            }
            return true
        }
        return false
    }
}

// MARK: - Filter & Grouping Models

private enum LibraryFilter: String, CaseIterable, Identifiable {
    case all
    case takes
    case scans
    case hdri
    case audio
    case flagged
    case issues

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: "All"
        case .takes: "Takes"
        case .scans: "Scans"
        case .hdri: "HDRI"
        case .audio: "Audio"
        case .flagged: "Flagged"
        case .issues: "Issues"
        }
    }

    func matches(_ b: RecordingBundle) -> Bool {
        switch self {
        case .all:
            return true
        case .takes:
            return b.hasVideo
        case .scans:
            return b.hasMesh || b.hasObjectScan || b.hasRoomPlan || b.hasFaceScan
        case .hdri:
            return b.hasHDRI || b.hasCleanPlate
        case .audio:
            return b.hasRoomTone || b.hasIR || LibraryView.hasAudioStems(in: b)
        case .flagged:
            return b.flagged
        case .issues:
            return b.health != .clean || b.unfinished || b.recovered
        }
    }
}

private struct DayGroup: Identifiable {
    let dayStart: Date
    let title: String
    let items: [RecordingBundle]
    var id: Date { dayStart }
}

@MainActor
private enum LibraryDateFormatters {
    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .none
        return f
    }()

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()

    static func dayTitle(for date: Date, calendar: Calendar) -> String {
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        return dayFormatter.string(from: date)
    }

    static func timeString(from date: Date) -> String {
        timeFormatter.string(from: date)
    }
}

// MARK: - Row View

@MainActor
private struct LibraryRowView: View {
    let store: WitnessStore
    let bundle: RecordingBundle
    let isConfirmingDelete: Bool
    let isDeleting: Bool
    let onOpen: () -> Void
    let onCancelDelete: () -> Void
    let onConfirmDelete: () -> Void

    private var trimmedSlate: String {
        bundle.slateCode?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private var trimmedNotes: String {
        bundle.notes.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var timeText: String {
        LibraryDateFormatters.timeString(from: bundle.date)
    }

    private var primaryTitle: String {
        trimmedSlate.isEmpty ? timeText : trimmedSlate
    }

    private var inlineQualifiers: String {
        var tags: [String] = []
        if bundle.isExternal { tags.append("SSD") }
        if bundle.recovered {
            tags.append("Recovered")
        } else if bundle.unfinished {
            tags.append("Unfinished")
        }
        if bundle.isSimulated { tags.append("Sim") }
        guard !tags.isEmpty else { return "" }
        return "· " + tags.joined(separator: " · ")
    }

    private var metadataText: String {
        var parts: [String] = []
        let format = bundle.formatSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !format.isEmpty { parts.append(format) }
        if bundle.durationSeconds.isFinite, bundle.durationSeconds > 0 {
            parts.append(Formatters.duration(bundle.durationSeconds))
        }
        parts.append(Formatters.bytes(bundle.sizeBytes))
        return parts.joined(separator: " · ")
    }

    private var assetEntries: [(symbol: String, name: String)] {
        var out: [(String, String)] = []
        if bundle.hasVideo {
            out.append(("video", "video"))
        }
        if bundle.hasMesh || bundle.hasObjectScan || bundle.hasRoomPlan || bundle.hasFaceScan {
            out.append(("cube", "3D scan"))
        }
        if bundle.hasDepth {
            out.append(("square.3.layers.3d", "depth"))
        }
        if bundle.hasHDRI {
            out.append(("sun.max", "HDRI"))
        }
        if bundle.hasRoomTone || bundle.hasIR {
            out.append(("waveform", "audio"))
        }
        return out
    }

    private var accessibilitySummary: String {
        var parts: [String] = []
        if !trimmedSlate.isEmpty {
            parts.append(trimmedSlate)
            parts.append(timeText)
        } else {
            parts.append(timeText)
        }
        if bundle.flagged { parts.append("Flagged") }
        parts.append("Health \(bundle.health.rawValue.lowercased())")
        let format = bundle.formatSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !format.isEmpty { parts.append(format) }
        if bundle.durationSeconds.isFinite, bundle.durationSeconds > 0 {
            parts.append(Formatters.duration(bundle.durationSeconds))
        }
        parts.append(Formatters.bytes(bundle.sizeBytes))
        if bundle.isExternal { parts.append("External SSD") }
        if bundle.recovered {
            parts.append("Recovered")
        } else if bundle.unfinished {
            parts.append("Unfinished")
        }
        if bundle.isSimulated { parts.append("Simulated") }
        let names = assetEntries.map(\.name)
        if !names.isEmpty {
            parts.append("Includes " + names.joined(separator: ", "))
        }
        if !trimmedNotes.isEmpty {
            parts.append(trimmedNotes)
        }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if isConfirmingDelete {
                rowContent
                    .opacity(0.75)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(accessibilitySummary)

                deleteConfirmationBar
                    .transition(.opacity)
            } else {
                Button(action: onOpen) {
                    rowContent
                        .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilitySummary)
                .accessibilityAddTraits(.isButton)
                .accessibilityIdentifier("library.row.\(bundle.name)")
            }
        }
    }

    private var rowContent: some View {
        HStack(alignment: .center, spacing: 12) {
            LibraryThumbnailView(store: store, bundle: bundle)

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .center, spacing: 8) {
                    titleLine
                    Spacer(minLength: 0)
                    trailingTop
                        .fixedSize()
                        .layoutPriority(1)
                }

                HStack(alignment: .center, spacing: 8) {
                    Text(metadataText)
                        .font(.system(size: 12.5).monospacedDigit())
                        .foregroundStyle(WT.inkSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 0)

                    let glyphs = assetEntries
                    if !glyphs.isEmpty {
                        HStack(spacing: 4.5) {
                            ForEach(glyphs, id: \.symbol) { entry in
                                Image(systemName: entry.symbol)
                                    .font(.system(size: 10, weight: .regular))
                                    .foregroundStyle(WT.inkTertiary)
                            }
                        }
                        .fixedSize()
                        .layoutPriority(1)
                        .accessibilityHidden(true)
                    }
                }

                if !trimmedNotes.isEmpty {
                    Text(trimmedNotes)
                        .font(.system(size: 11.5))
                        .foregroundStyle(WT.inkTertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
        }
    }

    private var titleLine: some View {
        let slate = trimmedSlate
        let time = timeText
        let qualifiers = inlineQualifiers

        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            if !slate.isEmpty {
                Text(slate)
                    .font(.system(size: 15, weight: .semibold).monospacedDigit())
                    .foregroundStyle(WT.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(2)

                if qualifiers.isEmpty {
                    Text(time)
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(WT.inkTertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else {
                    Text("\(Text(time).font(.system(size: 12).monospacedDigit())) \(Text(qualifiers).font(.system(size: 11)))")
                        .foregroundStyle(WT.inkTertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            } else {
                Text(time)
                    .font(.system(size: 15, weight: .semibold).monospacedDigit())
                    .foregroundStyle(WT.ink)
                    .lineLimit(1)
                    .layoutPriority(2)

                if !qualifiers.isEmpty {
                    Text(qualifiers)
                        .font(.system(size: 11))
                        .foregroundStyle(WT.inkTertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
        }
    }

    private var trailingTop: some View {
        HStack(spacing: 6) {
            if bundle.flagged {
                Image(systemName: "flag.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(WT.warn)
                    .accessibilityHidden(true)
            }
            HealthBadge(grade: bundle.health)
        }
    }

    private var deleteConfirmationBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Delete \(primaryTitle) (\(Formatters.bytes(bundle.sizeBytes)))? This permanently removes the .witness bundle.")
                .font(.system(size: 13.5).monospacedDigit())
                .foregroundStyle(WT.ink)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("library.delete.prompt")

            HStack(spacing: 8) {
                Button(action: onCancelDelete) {
                    Text("Cancel")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(WT.ink)
                        .frame(maxWidth: .infinity, minHeight: WT.hitMin)
                        .background(WT.row, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isDeleting)
                .accessibilityIdentifier("library.delete.cancel")

                Button(action: onConfirmDelete) {
                    HStack(spacing: 6) {
                        if isDeleting {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.white)
                        }
                        Text("Delete")
                            .font(.system(size: 14, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: WT.hitMin)
                    .background(WT.tally, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isDeleting)
                .accessibilityIdentifier("library.delete.confirm")
            }
        }
        .padding(12)
        .background(WT.tally.opacity(0.10), in: RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous)
                .strokeBorder(WT.tally.opacity(0.30), lineWidth: 1)
        }
    }
}

// MARK: - Async Thumbnail & Cache

private final class ThumbnailCache: @unchecked Sendable {
    static let shared = ThumbnailCache()
    private let cache = NSCache<NSString, UIImage>()

    private init() {
        cache.countLimit = 200
        cache.totalCostLimit = 64 * 1024 * 1024
    }

    static func key(for bundle: RecordingBundle) -> String {
        let video = bundle.primaryVideoURL?.lastPathComponent ?? ""
        let flags = "\(bundle.hasVideo ? 1 : 0)\(bundle.hasHDRI ? 1 : 0)\(bundle.hasMesh ? 1 : 0)\(bundle.hasCleanPlate ? 1 : 0)\(bundle.hasObjectScan ? 1 : 0)\(bundle.hasRoomPlan ? 1 : 0)\(bundle.hasFaceScan ? 1 : 0)\(bundle.unfinished ? 1 : 0)\(bundle.recovered ? 1 : 0)"
        return "\(bundle.id)#\(video)#\(flags)#\(bundle.sizeBytes)"
    }

    func image(forKey key: String) -> UIImage? {
        cache.object(forKey: key as NSString)
    }

    func setImage(_ image: UIImage, forKey key: String) {
        let widthPx = image.size.width * image.scale
        let heightPx = image.size.height * image.scale
        let cost = max(1, Int(widthPx * heightPx * 4))
        cache.setObject(image, forKey: key as NSString, cost: cost)
    }

    func removeImage(forKey key: String) {
        cache.removeObject(forKey: key as NSString)
    }
}

@MainActor
private struct LibraryThumbnailView: View {
    let store: WitnessStore
    let bundle: RecordingBundle

    @State private var loaded: (key: String, image: UIImage)?

    private var cacheKey: String {
        ThumbnailCache.key(for: bundle)
    }

    private var displayedImage: UIImage? {
        if let loaded, loaded.key == cacheKey {
            return loaded.image
        }
        return ThumbnailCache.shared.image(forKey: cacheKey)
    }

    private var fallbackSymbol: String {
        if bundle.hasVideo { return "film" }
        if bundle.hasHDRI { return "sun.max" }
        if bundle.hasMesh || bundle.hasObjectScan || bundle.hasRoomPlan || bundle.hasFaceScan {
            return "cube"
        }
        if bundle.hasRoomTone || bundle.hasIR || LibraryView.hasAudioStems(in: bundle) { return "waveform" }
        return "doc"
    }

    var body: some View {
        ZStack {
            WT.row
            if let image = displayedImage {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: fallbackSymbol)
                    .font(.system(size: 20, weight: .regular))
                    .foregroundStyle(WT.inkTertiary)
            }
        }
        .frame(width: 56, height: 56)
        .clipShape(RoundedRectangle(cornerRadius: WT.radiusSM, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: WT.radiusSM, style: .continuous)
                .strokeBorder(WT.hairlineSoft, lineWidth: WT.hairlineWidth)
        }
        .accessibilityHidden(true)
        .task(id: cacheKey) {
            let key = cacheKey
            if let cached = ThumbnailCache.shared.image(forKey: key) {
                if loaded?.key != key || loaded?.image !== cached {
                    loaded = (key, cached)
                }
                return
            }
            guard let fetched = await store.backend?.loadThumbnail(for: bundle, maxSize: 168) else {
                return
            }
            guard !Task.isCancelled else { return }
            ThumbnailCache.shared.setImage(fetched, forKey: key)
            loaded = (key, fetched)
        }
    }
}
