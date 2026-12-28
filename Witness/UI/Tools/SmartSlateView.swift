import SwiftUI
import UIKit
import QuartzCore

// MARK: - Smart Slate (Full-Screen Digital Cinema Timecode Slate)

struct SmartSlateView: View {
    let store: WitnessStore
    let onClose: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    @State private var isDaylight: Bool = false
    @State private var showEdit: Bool = false
    @State private var showFlash: Bool = false
    @State private var isStickClosed: Bool = false
    @State private var lastEvent: SlateEvent?
    @State private var clapLatchTC: String?
    @State private var stickReopenTask: Task<Void, Never>?
    @State private var clapQRLatchTask: Task<Void, Never>?
    @State private var brightnessGuard = ScreenBrightnessGuard()
    @State private var flashController = SlateFlashController()

    private var palette: SlatePalette {
        SlatePalette(isDaylight: isDaylight)
    }

    private var activeEvent: SlateEvent? {
        if let local = lastEvent {
            if let remote = store.lastSlateEvent, remote.id == local.id {
                var merged = remote
                if merged.tHostFlashPresented == nil {
                    merged.tHostFlashPresented = local.tHostFlashPresented
                }
                return merged
            }
            return local
        }
        return store.lastSlateEvent
    }

    private var useACam: Bool {
        store.setup.beside && !store.acam.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var effectiveFPS: Double {
        if useACam, store.acam.fps.isFinite, store.acam.fps > 0 {
            return store.acam.fps
        }
        if store.activeCamera.fps.isFinite, store.activeCamera.fps > 0 {
            return store.activeCamera.fps
        }
        return 24
    }

    var body: some View {
        ZStack {
            WT.canvas
                .ignoresSafeArea()

            GeometryReader { geo in
                let isLandscape = geo.size.width > geo.size.height
                let hPad: CGFloat = isLandscape ? 10 : 12

                VStack(spacing: 0) {
                    topUtilityStrip(isLandscape: isLandscape)
                        .padding(.horizontal, 6)
                        .padding(.top, 2)
                        .background(WT.canvas)
                        .zIndex(2)

                    GeometryReader { boardGeo in
                        if boardGeo.size.width > 40, boardGeo.size.height > 80 {
                            slateBoard(size: boardGeo.size, isLandscape: isLandscape)
                                .frame(width: boardGeo.size.width, height: boardGeo.size.height)
                                .rotationEffect(.degrees(store.slate.isTailSlate ? 180 : 0))
                                .animation(
                                    WT.motion(WT.medium, reduce: reduceMotion),
                                    value: store.slate.isTailSlate
                                )
                        }
                    }
                    .padding(.horizontal, hPad)
                    .padding(.top, isLandscape ? 2 : 6)
                    .padding(.bottom, isLandscape ? 6 : 8)
                    .zIndex(1)

                    bottomActionBar(isLandscape: isLandscape)
                        .padding(.horizontal, hPad)
                        .padding(.bottom, isLandscape ? 2 : 6)
                        .background(WT.canvas)
                        .zIndex(2)
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }

            Color.white
                .opacity(showFlash ? 1 : 0)
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .zIndex(100)
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showEdit) {
            SlateEditSheet(
                initial: store.slate,
                attachTargetName: store.appendTarget?.name
            ) { draft in
                persistSlate(draft, attachTo: store.appendTarget)
                clearQRLatch()
                WT.hapticNotify(.success)
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
            .presentationBackground(WT.sheet)
            .preferredColorScheme(.dark)
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase != .active {
                cancelFlashAndRestoreBrightness()
                clearQRLatch()
            }
        }
        .onDisappear {
            tearDownTransientState()
        }
    }

    // MARK: - Top Utility Strip (Always Upright)

    private func topUtilityStrip(isLandscape: Bool) -> some View {
        let slate = store.slate
        return HStack(spacing: isLandscape ? 8 : 4) {
            Button(action: closeSlate) {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(WT.ink)
                    .frame(width: 34, height: 34)
                    .background(WT.row, in: .circle)
                    .overlay(Circle().strokeBorder(WT.hairline, lineWidth: 0.75))
                    .frame(width: WT.hitMin, height: WT.hitMin)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WitnessPressStyle())
            .accessibilityLabel("Close slate")
            .accessibilityIdentifier("slate.close")

            Spacer(minLength: 2)

            utilityTogglePill(
                title: "MOS",
                isActive: slate.isMOS,
                minVisualWidth: 46,
                accessibilityLabel: "MOS, no sound",
                accessibilityValue: slate.isMOS ? "On" : "Off",
                id: "slate.mos"
            ) {
                var next = store.slate
                next.isMOS.toggle()
                persistSlate(next)
                WT.hapticSelect()
            }

            utilityTogglePill(
                title: "TAIL",
                isActive: slate.isTailSlate,
                minVisualWidth: 46,
                accessibilityLabel: "Tail slate",
                accessibilityValue: slate.isTailSlate ? "On" : "Off",
                id: "slate.tail"
            ) {
                var next = store.slate
                next.isTailSlate.toggle()
                withAnimation(WT.motion(WT.medium, reduce: reduceMotion)) {
                    persistSlate(next)
                }
                WT.hapticSelect()
            }

            Button {
                var next = store.slate
                next.useChirp.toggle()
                persistSlate(next)
                WT.hapticSelect()
            } label: {
                Text(slate.useChirp ? "CHIRP" : "POP")
                    .font(WT.mono(11.5, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(WT.ink)
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .frame(minWidth: 58, minHeight: 32)
                    .background(WT.row, in: .capsule)
                    .overlay(Capsule().strokeBorder(WT.hairlineStrong, lineWidth: 0.75))
                    .opacity(slate.isMOS ? 0.45 : 1.0)
                    .frame(minWidth: 58, minHeight: WT.hitMin)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WitnessPressStyle())
            .accessibilityLabel("Sync audio tone")
            .accessibilityValue(slate.useChirp ? "Chirp, 1 to 6 kilohertz sweep" : "Pop, 1 kilohertz")
            .accessibilityIdentifier("slate.sync_kind")

            Spacer(minLength: 2)

            Button {
                withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                    isDaylight.toggle()
                }
                WT.hapticSelect()
            } label: {
                Image(systemName: isDaylight ? "sun.max.fill" : "sun.max")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(isDaylight ? WT.base : WT.ink)
                    .frame(width: 34, height: 34)
                    .background(isDaylight ? WT.ink : WT.row, in: .circle)
                    .overlay {
                        Circle().strokeBorder(
                            isDaylight ? Color.clear : WT.hairline,
                            lineWidth: 0.75
                        )
                    }
                    .frame(width: WT.hitMin, height: WT.hitMin)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WitnessPressStyle())
            .accessibilityLabel("Daylight slate")
            .accessibilityValue(isDaylight ? "On" : "Off")
            .accessibilityAddTraits(isDaylight ? .isSelected : [])
            .accessibilityIdentifier("slate.invert")

            Button {
                cancelFlashAndRestoreBrightness()
                WT.hapticLight()
                showEdit = true
            } label: {
                Text("Edit")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(WT.ink)
                    .lineLimit(1)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 32)
                    .background(WT.row, in: .capsule)
                    .overlay(Capsule().strokeBorder(WT.hairline, lineWidth: 0.75))
                    .frame(minWidth: WT.hitMin, minHeight: WT.hitMin)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WitnessPressStyle())
            .accessibilityLabel("Edit slate metadata")
            .accessibilityIdentifier("slate.edit")
        }
        .frame(height: WT.hitMin)
    }

    private func utilityTogglePill(
        title: String,
        isActive: Bool,
        minVisualWidth: CGFloat,
        accessibilityLabel: String,
        accessibilityValue: String,
        id: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(WT.mono(11.5, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(isActive ? WT.base : WT.inkSecondary)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .frame(minWidth: minVisualWidth, minHeight: 32)
                .background(isActive ? WT.ink : WT.row, in: .capsule)
                .overlay {
                    Capsule().strokeBorder(
                        isActive ? Color.clear : WT.hairline,
                        lineWidth: 0.75
                    )
                }
                .frame(minWidth: max(WT.hitMin, minVisualWidth), minHeight: WT.hitMin)
                .contentShape(Rectangle())
        }
        .buttonStyle(WitnessPressStyle())
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(accessibilityValue)
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .accessibilityIdentifier(id)
    }

    // MARK: - Slate Board (Rotates 180° for Tail Slate)

    private func slateBoard(size: CGSize, isLandscape: Bool) -> some View {
        let width = size.width
        let stickH: CGFloat = isLandscape
            ? (size.height < 245 ? 11 : (size.height >= 295 ? 14 : 13))
            : (size.height < 500 ? 18 : 21)

        let desiredLift: CGFloat
        let openAngleDeg: Double
        if reduceMotion {
            desiredLift = 0
            openAngleDeg = 0
        } else if isLandscape {
            let maxLift = min(28, max(12, floor(size.height * 0.095)))
            let ratio = min(0.95, Double(maxLift / max(width, 1)))
            let clampedAngle = min(7.0, asin(ratio) * 180.0 / .pi)
            openAngleDeg = -clampedAngle
            desiredLift = ceil(width * CGFloat(sin(clampedAngle * .pi / 180.0)))
        } else {
            let fullLift = ceil(width * CGFloat(sin(7.0 * .pi / 180.0)))
            let cap = max(24, floor(size.height * 0.12))
            if fullLift <= cap {
                openAngleDeg = -7.0
                desiredLift = fullLift
            } else {
                let ratio = min(0.95, Double(cap / max(width, 1)))
                let clampedAngle = min(7.0, asin(ratio) * 180.0 / .pi)
                openAngleDeg = -clampedAngle
                desiredLift = cap
            }
        }

        let bodyH = max(120, size.height - desiredLift - stickH * 2)
        let bodyShape = UnevenRoundedRectangle(
            topLeadingRadius: 0,
            bottomLeadingRadius: 6,
            bottomTrailingRadius: 6,
            topTrailingRadius: 0,
            style: .continuous
        )

        return VStack(spacing: 0) {
            ClapperStickAssembly(
                width: width,
                stickHeight: stickH,
                topClearance: desiredLift,
                angleDeg: isStickClosed ? 0 : openAngleDeg,
                isLandscape: isLandscape,
                isDaylight: isDaylight
            )

            Group {
                if isLandscape {
                    landscapeBoardBody(width: width, height: bodyH)
                } else {
                    portraitBoardBody(width: width, height: bodyH)
                }
            }
            .frame(width: width, height: bodyH)
            .background(palette.board)
            .clipShape(bodyShape)
            .overlay {
                bodyShape.strokeBorder(palette.rule, lineWidth: 1)
            }
        }
        .accessibilityIdentifier("slate.board")
    }

    // MARK: - Landscape Board Body

    private func landscapeBoardBody(width: CGFloat, height: CGFloat) -> some View {
        let slate = store.slate
        let refH: CGFloat = slate.showColorStrip ? 18 : 0
        let rulesH: CGFloat = slate.showColorStrip ? 3 : 2
        let availableH = max(0, height - refH - rulesH)
        let rawLower = min(78, max(56, floor(availableH * 0.37)))
        let rawPrimary = min(68, max(48, floor(availableH * 0.30)))
        let rawTC = max(36, availableH - rawLower - rawPrimary)
        let rawSum = rawLower + rawPrimary + rawTC
        let lowerH: CGFloat
        let primaryH: CGFloat
        let tcH: CGFloat
        if rawSum > availableH, rawSum > 0 {
            let scale = availableH / rawSum
            lowerH = floor(rawLower * scale)
            primaryH = floor(rawPrimary * scale)
            tcH = max(0, availableH - lowerH - primaryH)
        } else {
            lowerH = rawLower
            primaryH = rawPrimary
            tcH = rawTC
        }

        let qrCellW = lowerH
        let metaW = max(160, width - qrCellW - 1)
        let camRowH = max(0, floor((lowerH - 1) * 0.5))
        let crewRowH = max(0, lowerH - 1 - camRowH)
        let qrSize = min(max(1, lowerH - 6), max(44, lowerH - 8))
        let qrQuiet: CGFloat = qrSize >= 64 ? 5 : 4

        return VStack(spacing: 0) {
            SlateTimecodeWell(
                store: store,
                fps: effectiveFPS,
                isMOS: slate.isMOS,
                isTailSlate: slate.isTailSlate,
                isLandscape: true,
                height: tcH,
                palette: palette
            )
            .frame(width: width, height: tcH)

            horizontalRule(palette.rule)

            landscapePrimaryRow(width: width, height: primaryH)
                .frame(width: width, height: primaryH)

            horizontalRule(palette.rule)

            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    SlateCameraStrip(
                        store: store,
                        width: metaW,
                        height: camRowH,
                        isLandscape: true,
                        palette: palette
                    )
                    .frame(width: metaW, height: camRowH)

                    horizontalRule(palette.ruleMinor)

                    landscapeCrewRow(width: metaW, height: crewRowH)
                        .frame(width: metaW, height: crewRowH)
                }
                .frame(width: metaW, height: lowerH)

                verticalRule(palette.rule)

                SlateQRBox(
                    store: store,
                    uuid: slate.shotUUID,
                    scene: slate.scene,
                    shot: slate.shot,
                    take: slate.take,
                    fps: effectiveFPS,
                    clapLatchTC: clapLatchTC,
                    size: qrSize,
                    quietZone: qrQuiet,
                    borderColor: palette.qrBorder
                )
                .frame(width: qrCellW, height: lowerH)
            }
            .frame(width: width, height: lowerH)

            if slate.showColorStrip {
                horizontalRule(palette.rule)
                SlateDisplayRefStrip(palette: palette)
                    .frame(width: width, height: refH)
            }
        }
    }

    private func landscapePrimaryRow(width: CGFloat, height: CGFloat) -> some View {
        let slate = store.slate
        let usable = max(120, width - 3)
        let rollW = floor(usable * 0.22)
        let sceneW = floor(usable * 0.23)
        let shotW = floor(usable * 0.19)
        let valueSize = min(36, max(22, floor(height * 0.52)))

        return HStack(spacing: 0) {
            primaryCell(label: "ROLL", value: SlateFormat.nonEmpty(slate.roll), valueSize: valueSize, compact: true)
                .frame(width: rollW, height: height)

            verticalRule(palette.rule)

            primaryCell(label: "SCENE", value: SlateFormat.nonEmpty(slate.scene), valueSize: valueSize, compact: true)
                .frame(width: sceneW, height: height)

            verticalRule(palette.rule)

            primaryCell(label: "SHOT", value: SlateFormat.nonEmpty(slate.shot), valueSize: valueSize, compact: true)
                .frame(width: shotW, height: height)

            verticalRule(palette.rule)

            takeCell(take: slate.take, valueSize: valueSize, compact: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func landscapeCrewRow(width: CGFloat, height: CGFloat) -> some View {
        let slate = store.slate
        let trimmedNotes = slate.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasNotes = !trimmedNotes.isEmpty
        let dividerCount: CGFloat = hasNotes ? 4 : 3
        let usable = max(120, width - dividerCount)
        let prodW = floor(usable * (hasNotes ? 0.24 : 0.31))

        return HStack(spacing: 0) {
            compactFieldCell(label: "PROD", value: SlateFormat.nonEmpty(slate.production), monospaced: false)
                .frame(width: prodW, height: height)

            verticalRule(palette.ruleMinor)

            compactFieldCell(label: "DIR", value: SlateFormat.nonEmpty(slate.director), monospaced: false)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            verticalRule(palette.ruleMinor)

            compactFieldCell(label: "DP", value: SlateFormat.nonEmpty(slate.dp), monospaced: false)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            verticalRule(palette.ruleMinor)

            compactFieldCell(label: "VFX", value: SlateFormat.nonEmpty(slate.vfxSup), monospaced: false)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if hasNotes {
                verticalRule(palette.ruleMinor)
                compactFieldCell(label: "NOTES", value: trimmedNotes, monospaced: false)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    // MARK: - Portrait Board Body

    private func portraitBoardBody(width: CGFloat, height: CGFloat) -> some View {
        let slate = store.slate
        let trimmedNotes = slate.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasNotes = !trimmedNotes.isEmpty
        let refH: CGFloat = slate.showColorStrip ? 18 : 0
        let notesH: CGFloat = hasNotes ? 28 : 0
        let rulesH: CGFloat = 3 + (hasNotes ? 1 : 0) + (slate.showColorStrip ? 1 : 0)
        let availableH = max(0, height - refH - notesH - rulesH)
        let rawCam = min(96, max(64, floor(availableH * 0.18)))
        let rawCrew = min(148, max(96, floor(availableH * 0.26)))
        let rawPrimary = min(176, max(100, floor(availableH * 0.31)))
        let rawTC = max(60, availableH - rawCam - rawCrew - rawPrimary)
        let rawSum = rawCam + rawCrew + rawPrimary + rawTC
        let camH: CGFloat
        let crewH: CGFloat
        let primaryH: CGFloat
        let tcH: CGFloat
        if rawSum > availableH, rawSum > 0 {
            let scale = availableH / rawSum
            camH = floor(rawCam * scale)
            crewH = floor(rawCrew * scale)
            primaryH = floor(rawPrimary * scale)
            tcH = max(0, availableH - camH - crewH - primaryH)
        } else {
            camH = rawCam
            crewH = rawCrew
            primaryH = rawPrimary
            tcH = rawTC
        }

        let qrCellW = min(crewH, floor(width * 0.36))
        let crewW = max(120, width - qrCellW - 1)
        let showUUIDTag = crewH >= 112
        let maxQR = max(1, min(qrCellW, crewH) - 8)
        let qrSize = min(
            maxQR,
            showUUIDTag
                ? max(64, min(qrCellW - 16, crewH - 28))
                : max(56, min(qrCellW - 12, crewH - 12))
        )

        return VStack(spacing: 0) {
            SlateTimecodeWell(
                store: store,
                fps: effectiveFPS,
                isMOS: slate.isMOS,
                isTailSlate: slate.isTailSlate,
                isLandscape: false,
                height: tcH,
                palette: palette
            )
            .frame(width: width, height: tcH)

            horizontalRule(palette.rule)

            portraitPrimaryGrid(width: width, height: primaryH)
                .frame(width: width, height: primaryH)

            horizontalRule(palette.rule)

            SlateCameraStrip(
                store: store,
                width: width,
                height: camH,
                isLandscape: false,
                palette: palette
            )
            .frame(width: width, height: camH)

            horizontalRule(palette.rule)

            HStack(spacing: 0) {
                portraitCrewStack(height: crewH)
                    .frame(width: crewW, height: crewH)

                verticalRule(palette.rule)

                VStack(spacing: 4) {
                    SlateQRBox(
                        store: store,
                        uuid: slate.shotUUID,
                        scene: slate.scene,
                        shot: slate.shot,
                        take: slate.take,
                        fps: effectiveFPS,
                        clapLatchTC: clapLatchTC,
                        size: qrSize,
                        quietZone: 5,
                        borderColor: palette.qrBorder
                    )
                    if showUUIDTag {
                        Text(String(slate.shotUUID.prefix(8)).uppercased())
                            .font(WT.mono(8.5, weight: .medium))
                            .tracking(0.6)
                            .foregroundStyle(palette.inkTertiary)
                            .lineLimit(1)
                            .accessibilityHidden(true)
                    }
                }
                .frame(width: qrCellW, height: crewH)
            }
            .frame(width: width, height: crewH)

            if hasNotes {
                horizontalRule(palette.ruleMinor)
                HStack(spacing: 8) {
                    Text("NOTES")
                        .font(.system(size: 9, weight: .semibold))
                        .tracking(1.0)
                        .foregroundStyle(palette.inkSecondary)
                        .fixedSize()
                    Text(trimmedNotes)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 10)
                .frame(width: width, height: notesH)
                .accessibilityElement(children: .combine)
            }

            if slate.showColorStrip {
                horizontalRule(palette.rule)
                SlateDisplayRefStrip(palette: palette)
                    .frame(width: width, height: refH)
            }
        }
    }

    private func portraitPrimaryGrid(width: CGFloat, height: CGFloat) -> some View {
        let slate = store.slate
        let topH = floor((height - 1) * 0.5)
        let bottomH = height - 1 - topH
        let leftW = floor((width - 1) * 0.5)
        let rightW = width - 1 - leftW
        let valueSize = min(42, max(26, floor(topH * 0.50)))

        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                primaryCell(label: "ROLL", value: SlateFormat.nonEmpty(slate.roll), valueSize: valueSize, compact: false)
                    .frame(width: leftW, height: topH)

                verticalRule(palette.rule)

                primaryCell(label: "SCENE", value: SlateFormat.nonEmpty(slate.scene), valueSize: valueSize, compact: false)
                    .frame(width: rightW, height: topH)
            }
            .frame(height: topH)

            horizontalRule(palette.rule)

            HStack(spacing: 0) {
                primaryCell(label: "SHOT", value: SlateFormat.nonEmpty(slate.shot), valueSize: valueSize, compact: false)
                    .frame(width: leftW, height: bottomH)

                verticalRule(palette.rule)

                takeCell(take: slate.take, valueSize: valueSize, compact: false)
                    .frame(width: rightW, height: bottomH)
            }
            .frame(height: bottomH)
        }
    }

    private func portraitCrewStack(height: CGFloat) -> some View {
        let slate = store.slate
        let rows: [(String, String)] = [
            ("PROD", SlateFormat.nonEmpty(slate.production)),
            ("DIR", SlateFormat.nonEmpty(slate.director)),
            ("DP", SlateFormat.nonEmpty(slate.dp)),
            ("VFX", SlateFormat.nonEmpty(slate.vfxSup)),
        ]
        return VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { idx, item in
                HStack(spacing: 8) {
                    Text(item.0)
                        .font(.system(size: 9.5, weight: .semibold))
                        .tracking(1.0)
                        .foregroundStyle(palette.inkSecondary)
                        .frame(width: 40, alignment: .leading)
                    Text(item.1)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(item.1 == "—" ? palette.inkTertiary : palette.ink)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityElement(children: .combine)

                if idx < rows.count - 1 {
                    horizontalRule(palette.ruleMinor)
                }
            }
        }
        .frame(height: height)
    }

    // MARK: - Shared Board Cells

    private func primaryCell(label: String, value: String, valueSize: CGFloat, compact: Bool) -> some View {
        VStack(spacing: compact ? 0 : 2) {
            Text(label)
                .font(.system(size: compact ? 9 : 10, weight: .semibold))
                .tracking(1.3)
                .foregroundStyle(palette.inkSecondary)
                .lineLimit(1)
            Text(value)
                .font(.system(size: valueSize, weight: .bold).monospacedDigit())
                .foregroundStyle(value == "—" ? palette.inkTertiary : palette.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.45)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, compact ? 3 : 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label) \(value)")
    }

    private func takeCell(take: Int, valueSize: CGFloat, compact: Bool) -> some View {
        let canDecrement = take > 1
        let buttonVisual: CGFloat = compact ? 30 : 32

        return HStack(spacing: 2) {
            Button {
                adjustTake(by: -1)
            } label: {
                Image(systemName: "minus")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(palette.ink)
                    .frame(width: buttonVisual, height: buttonVisual)
                    .background(palette.stepperFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(palette.stepperStroke, lineWidth: 0.75)
                    }
                    .opacity(canDecrement ? 1.0 : 0.30)
                    .frame(width: WT.hitMin, height: WT.hitMin)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WitnessPressStyle())
            .disabled(!canDecrement)
            .accessibilityLabel("Decrease take")
            .accessibilityIdentifier("slate.take_minus")

            VStack(spacing: compact ? 0 : 2) {
                Text("TAKE")
                    .font(.system(size: compact ? 9 : 10, weight: .semibold))
                    .tracking(1.3)
                    .foregroundStyle(palette.inkSecondary)
                    .lineLimit(1)
                Text("\(take)")
                    .font(.system(size: valueSize, weight: .bold).monospacedDigit())
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.45)
            }
            .frame(maxWidth: .infinity)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Take \(take)")

            Button {
                adjustTake(by: 1)
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(palette.ink)
                    .frame(width: buttonVisual, height: buttonVisual)
                    .background(palette.stepperFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(palette.stepperStroke, lineWidth: 0.75)
                    }
                    .frame(width: WT.hitMin, height: WT.hitMin)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WitnessPressStyle())
            .accessibilityLabel("Increase take")
            .accessibilityIdentifier("slate.take_plus")
        }
        .padding(.horizontal, compact ? 4 : 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func compactFieldCell(label: String, value: String, monospaced: Bool) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 8.5, weight: .semibold))
                .tracking(0.9)
                .foregroundStyle(palette.inkSecondary)
                .lineLimit(1)
            Text(value)
                .font(
                    monospaced
                        ? .system(size: 12, weight: .bold).monospacedDigit()
                        : .system(size: 12, weight: .semibold)
                )
                .foregroundStyle(value == "—" ? palette.inkTertiary : palette.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.68)
        }
        .padding(.horizontal, 7)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func horizontalRule(_ color: Color) -> some View {
        Rectangle()
            .fill(color)
            .frame(height: 1)
    }

    private func verticalRule(_ color: Color) -> some View {
        Rectangle()
            .fill(color)
            .frame(width: 1)
    }

    // MARK: - Bottom Action Bar (Always Upright)

    @ViewBuilder
    private func bottomActionBar(isLandscape: Bool) -> some View {
        if isLandscape {
            HStack(spacing: 14) {
                if let event = activeEvent {
                    landscapeSyncReadout(event)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Spacer(minLength: 0)
                }

                clapButton
                    .frame(minWidth: 260, idealWidth: 320, maxWidth: activeEvent == nil ? 380 : 320)

                if activeEvent == nil {
                    Spacer(minLength: 0)
                }
            }
            .frame(minHeight: 54)
        } else {
            VStack(spacing: 6) {
                Group {
                    if let event = activeEvent {
                        portraitSyncReadout(event)
                    } else {
                        Color.clear
                    }
                }
                .frame(height: 16)

                clapButton
                    .frame(maxWidth: .infinity)
            }
        }
    }

    private var clapButton: some View {
        Button(action: triggerClap) {
            HStack(spacing: 9) {
                Image(systemName: "bolt.fill")
                    .font(.system(size: 15, weight: .bold))
                Text("CLAP / SYNC")
                    .font(.system(size: 16, weight: .bold))
                    .tracking(1.1)
            }
            .foregroundStyle(WT.base)
            .frame(maxWidth: .infinity, minHeight: 54)
            .background(WT.ink, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(WitnessPressStyle(pressedScale: 0.97))
        .accessibilityLabel("Clap and sync slate")
        .accessibilityIdentifier("slate.clap")
    }

    private func portraitSyncReadout(_ event: SlateEvent) -> some View {
        let tc = event.timecode.isEmpty ? "—" : event.timecode
        let flash = SlateFormat.flashHostLabel(event)
        let latency = SlateFormat.audioLatencyLabel(event)
        let kind = SlateFormat.eventKindLabel(event.kind)

        return HStack(spacing: 6) {
            Circle()
                .fill(event.tHostFlashPresented != nil ? WT.ok : WT.inkTertiary)
                .frame(width: 5, height: 5)
            Text("\(tc) · \(flash) · \(latency) · \(kind)")
                .font(WT.mono(10.5, weight: .medium))
                .foregroundStyle(WT.inkSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.72)
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Last sync \(tc), \(flash), audio latency \(latency), \(kind)")
        .accessibilityIdentifier("slate.last_sync")
    }

    private func landscapeSyncReadout(_ event: SlateEvent) -> some View {
        let tc = event.timecode.isEmpty ? "—" : event.timecode
        let flash = SlateFormat.flashHostLabel(event)
        let latency = SlateFormat.audioLatencyLabel(event)
        let kind = SlateFormat.eventKindLabel(event.kind)

        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Circle()
                    .fill(event.tHostFlashPresented != nil ? WT.ok : WT.inkTertiary)
                    .frame(width: 6, height: 6)
                Text(tc)
                    .font(WT.mono(13, weight: .semibold))
                    .foregroundStyle(WT.ink)
                Text("· \(kind)")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(WT.inkSecondary)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)

            Text("\(flash) · Audio \(latency)")
                .font(WT.mono(11, weight: .regular))
                .foregroundStyle(WT.inkTertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.leading, 12)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Last sync \(tc), \(flash), audio latency \(latency), \(kind)")
        .accessibilityIdentifier("slate.last_sync")
    }

    // MARK: - Actions & Lifecycle

    private func adjustTake(by delta: Int) {
        let updatedTake = max(1, store.slate.take + delta)
        guard updatedTake != store.slate.take else { return }
        var next = store.slate
        next.take = updatedTake
        persistSlate(next)
        clearQRLatch()
        WT.hapticSelect()
    }

    private func persistSlate(_ updated: SlateMetadata, attachTo target: RecordingBundle? = nil) {
        store.slate = updated
        store.backend?.saveSlateMetadata(updated, attachTo: target)
    }

    private func triggerClap() {
        WT.hapticRigid()

        let event = store.backend?.triggerSlateClap(metadata: store.slate)
        let fallbackTC = SlateFormat.resolveTimecode(
            telemetryTC: store.telemetry.timecode,
            locked: store.telemetry.timecodeLocked,
            fps: effectiveFPS,
            at: Date()
        )
        if let event {
            lastEvent = event
            let latched = (event.timecode.isEmpty || (event.timecode == "00:00:00:00" && !store.telemetry.timecodeLocked))
                ? fallbackTC
                : event.timecode
            latchQRTimecode(latched)
        } else {
            latchQRTimecode(fallbackTC)
        }

        stickReopenTask?.cancel()
        if reduceMotion {
            isStickClosed = true
        } else {
            withAnimation(.easeIn(duration: 0.05)) {
                isStickClosed = true
            }
        }
        stickReopenTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(420))
            guard !Task.isCancelled else { return }
            withAnimation(WT.motion(WT.medium, reduce: reduceMotion)) {
                isStickClosed = false
            }
        }

        brightnessGuard.set(1.0)
        setFlashVisible(true)

        let eventID = event?.id
        let holdDuration = max(1.0 / max(1.0, effectiveFPS), 1.0 / 24.0)
        flashController.start(
            holdDuration: holdDuration,
            onFirstTick: { targetTimestamp in
                let tHost = (targetTimestamp.isFinite && targetTimestamp > 0)
                    ? targetTimestamp
                    : store.hostTimeNow()
                if let eventID {
                    store.backend?.recordSlateFlashPresented(eventID: eventID, tHost: tHost)
                    if var current = lastEvent, current.id == eventID {
                        current.tHostFlashPresented = tHost
                        lastEvent = current
                    }
                }
            },
            onComplete: {
                setFlashVisible(false)
                brightnessGuard.restore()
            }
        )
    }

    private func latchQRTimecode(_ tc: String) {
        clapQRLatchTask?.cancel()
        clapLatchTC = tc
        clapQRLatchTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            clapLatchTC = nil
        }
    }

    private func clearQRLatch() {
        clapQRLatchTask?.cancel()
        clapQRLatchTask = nil
        clapLatchTC = nil
    }

    private func setFlashVisible(_ visible: Bool) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            showFlash = visible
        }
    }

    private func cancelFlashAndRestoreBrightness() {
        flashController.cancel()
        setFlashVisible(false)
        brightnessGuard.restore()
    }

    private func tearDownTransientState() {
        cancelFlashAndRestoreBrightness()
        stickReopenTask?.cancel()
        stickReopenTask = nil
        clapQRLatchTask?.cancel()
        clapQRLatchTask = nil
    }

    private func closeSlate() {
        tearDownTransientState()
        onClose()
    }
}

// MARK: - Palette

private struct SlatePalette: Sendable {
    let isDaylight: Bool

    var board: Color { isDaylight ? Color(hex: 0xF2F2EF) : Color(hex: 0x000000) }
    var tcWell: Color { isDaylight ? Color(hex: 0xEAEAE6) : Color(hex: 0x060708) }
    var rule: Color { isDaylight ? Color(hex: 0x0A0B0C) : Color(hex: 0xF2F2EF) }
    var ruleMinor: Color {
        isDaylight ? Color(hex: 0x0A0B0C, opacity: 0.30) : Color(hex: 0xF2F2EF, opacity: 0.30)
    }
    var ink: Color { isDaylight ? Color(hex: 0x0A0B0C) : Color(hex: 0xF2F2EF) }
    var inkSecondary: Color { isDaylight ? Color(hex: 0x3D4046) : Color(hex: 0xA1A4AA) }
    var inkTertiary: Color { isDaylight ? Color(hex: 0x6B6F76) : Color(hex: 0x6B6F76) }
    var timecode: Color { isDaylight ? Color(hex: 0xD70015) : Color(hex: 0xFF453A) }
    var stampFill: Color { isDaylight ? Color(hex: 0x0A0B0C) : Color(hex: 0xF2F2EF) }
    var stampInk: Color { isDaylight ? Color(hex: 0xF2F2EF) : Color(hex: 0x000000) }
    var stepperFill: Color {
        isDaylight ? Color(hex: 0x0A0B0C, opacity: 0.07) : Color(hex: 0xF2F2EF, opacity: 0.10)
    }
    var stepperStroke: Color {
        isDaylight ? Color(hex: 0x0A0B0C, opacity: 0.28) : Color(hex: 0xF2F2EF, opacity: 0.28)
    }
    var qrBorder: Color {
        isDaylight ? Color(hex: 0x0A0B0C, opacity: 0.35) : Color.clear
    }
}

// MARK: - Clapper-Stick Assembly

private struct ClapperStickAssembly: View {
    let width: CGFloat
    let stickHeight: CGFloat
    let topClearance: CGFloat
    let angleDeg: Double
    let isLandscape: Bool
    let isDaylight: Bool

    var body: some View {
        let plateW = max(16, (stickHeight * 1.15).rounded())
        let plateH = (stickHeight * 1.56).rounded()

        VStack(spacing: 0) {
            Color.clear
                .frame(width: width, height: topClearance)

            ClapperStickCanvas(isUpper: true, isLandscape: isLandscape, isDaylight: isDaylight)
                .frame(width: width, height: stickHeight)
                .rotationEffect(.degrees(angleDeg), anchor: .bottomLeading)

            ClapperStickCanvas(isUpper: false, isLandscape: isLandscape, isDaylight: isDaylight)
                .frame(width: width, height: stickHeight)
        }
        .frame(width: width, height: topClearance + stickHeight * 2)
        .overlay(alignment: .bottomLeading) {
            ClapperHingePlate(showFasteners: stickHeight >= 18)
                .frame(width: plateW, height: plateH)
                .offset(x: 0, y: -(stickHeight - plateH * 0.5))
        }
        .accessibilityHidden(true)
    }
}

private struct ClapperStickCanvas: View {
    let isUpper: Bool
    let isLandscape: Bool
    let isDaylight: Bool

    var body: some View {
        Canvas { ctx, size in
            guard size.width > 2, size.height > 2 else { return }
            let rect = CGRect(origin: .zero, size: size)
            let shape = UnevenRoundedRectangle(
                topLeadingRadius: isUpper ? 3 : 0,
                bottomLeadingRadius: 0,
                bottomTrailingRadius: 0,
                topTrailingRadius: isUpper ? 3 : 0,
                style: .continuous
            )
            let outline = shape.path(in: rect)
            let light = Color(hex: 0xF2F2EF)
            let dark = Color(hex: 0x101214)

            ctx.drawLayer { layer in
                layer.clip(to: outline)
                layer.fill(Path(rect), with: .color(dark))

                let capW = max(20, (size.height * 1.45).rounded())
                let stripeW: CGFloat = isLandscape ? 42 : 28
                let slant = size.height * 0.9

                var x = capW
                var index = 0
                while x - slant < size.width + stripeW {
                    if index.isMultiple(of: 2) {
                        var stripe = Path()
                        if isUpper {
                            stripe.move(to: CGPoint(x: x - slant, y: 0))
                            stripe.addLine(to: CGPoint(x: x + stripeW - slant, y: 0))
                            stripe.addLine(to: CGPoint(x: x + stripeW, y: size.height))
                            stripe.addLine(to: CGPoint(x: x, y: size.height))
                        } else {
                            stripe.move(to: CGPoint(x: x, y: 0))
                            stripe.addLine(to: CGPoint(x: x + stripeW, y: 0))
                            stripe.addLine(to: CGPoint(x: x + stripeW - slant, y: size.height))
                            stripe.addLine(to: CGPoint(x: x - slant, y: size.height))
                        }
                        stripe.closeSubpath()
                        layer.fill(stripe, with: .color(light))
                    }
                    x += stripeW
                    index += 1
                }

                layer.fill(
                    Path(CGRect(x: 0, y: 0, width: capW, height: size.height)),
                    with: .color(dark)
                )
            }

            let strokeColor = isDaylight ? Color(hex: 0xF2F2EF, opacity: 0.60) : light
            let strokePath = shape.path(in: rect.insetBy(dx: 0.5, dy: 0.5))
            ctx.stroke(strokePath, with: .color(strokeColor), lineWidth: 1)
        }
    }
}

private struct ClapperHingePlate: View {
    let showFasteners: Bool

    var body: some View {
        Canvas { ctx, size in
            guard size.width > 4, size.height > 4 else { return }
            let rect = CGRect(origin: .zero, size: size)
            let radius = size.height * 0.28
            let shape = UnevenRoundedRectangle(
                topLeadingRadius: 2,
                bottomLeadingRadius: 2,
                bottomTrailingRadius: radius,
                topTrailingRadius: radius,
                style: .continuous
            )
            ctx.fill(shape.path(in: rect), with: .color(Color(hex: 0x222427)))
            ctx.stroke(
                shape.path(in: rect.insetBy(dx: 0.5, dy: 0.5)),
                with: .color(Color(hex: 0xF2F2EF, opacity: 0.65)),
                lineWidth: 0.75
            )

            let rivetR = max(2.4, size.height * 0.12)
            let cx = size.width * 0.42
            let cy = size.height * 0.5
            let outer = CGRect(x: cx - rivetR, y: cy - rivetR, width: rivetR * 2, height: rivetR * 2)
            ctx.fill(Path(ellipseIn: outer), with: .color(Color(hex: 0xA1A4AA)))

            let innerR = rivetR * 0.42
            let inner = CGRect(x: cx - innerR, y: cy - innerR, width: innerR * 2, height: innerR * 2)
            ctx.fill(Path(ellipseIn: inner), with: .color(Color(hex: 0x101214)))

            if showFasteners {
                let pinR: CGFloat = 1.35
                let px = size.width * 0.72
                for py in [size.height * 0.25, size.height * 0.75] {
                    let pin = CGRect(x: px - pinR, y: py - pinR, width: pinR * 2, height: pinR * 2)
                    ctx.fill(Path(ellipseIn: pin), with: .color(Color(hex: 0x6B6F76)))
                }
            }
        }
    }
}

// MARK: - Isolated SMPTE Timecode Well (24 Hz RTC fallback without redrawing QR/board)

private struct SlateTimecodeWell: View {
    let store: WitnessStore
    let fps: Double
    let isMOS: Bool
    let isTailSlate: Bool
    let isLandscape: Bool
    let height: CGFloat
    let palette: SlatePalette

    private var useLiveRTC: Bool {
        store.telemetry.timecode == "00:00:00:00" && !store.telemetry.timecodeLocked
    }

    var body: some View {
        let locked = store.telemetry.timecodeLocked
        let sourceName = store.telemetry.timecodeSourceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let displaySource = sourceName.isEmpty ? "RTC" : sourceName

        Group {
            if isLandscape {
                let fontSize = min(68, max(32, floor(height * 0.78)))
                ZStack {
                    timecodeDisplay(fontSize: fontSize, tracking: 1.5)
                        .padding(.horizontal, 114)

                    HStack(alignment: .center, spacing: 8) {
                        sourceTag(name: displaySource, locked: locked, stacked: true)
                            .frame(maxWidth: 98, alignment: .leading)
                        Spacer(minLength: 8)
                        stampCluster
                            .frame(maxWidth: 98, alignment: .trailing)
                    }
                    .padding(.horizontal, 12)
                }
            } else {
                let fontSize = min(56, max(34, floor(height * 0.46)))
                VStack(spacing: 4) {
                    HStack(spacing: 8) {
                        sourceTag(name: displaySource, locked: locked, stacked: false)
                        Spacer(minLength: 8)
                        stampCluster
                    }
                    .frame(minHeight: 18)

                    Spacer(minLength: 0)

                    timecodeDisplay(fontSize: fontSize, tracking: 0.4)
                        .frame(maxWidth: .infinity, alignment: .center)

                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.tcWell)
    }

    @ViewBuilder
    private func timecodeDisplay(fontSize: CGFloat, tracking: CGFloat) -> some View {
        let safeFPS = (fps.isFinite && fps > 0) ? fps : 24.0
        if useLiveRTC {
            let refreshHz = min(60.0, max(24.0, safeFPS))
            TimelineView(.animation(minimumInterval: 1.0 / refreshHz)) { context in
                let tc = SlateFormat.rtcTimecode(for: context.date, fps: safeFPS)
                timecodeText(tc, fontSize: fontSize, tracking: tracking)
            }
        } else {
            timecodeText(store.telemetry.timecode, fontSize: fontSize, tracking: tracking)
        }
    }

    private func timecodeText(_ tc: String, fontSize: CGFloat, tracking: CGFloat) -> some View {
        Text(tc)
            .font(WT.mono(fontSize, weight: .bold))
            .tracking(tracking)
            .foregroundStyle(palette.timecode)
            .lineLimit(1)
            .minimumScaleFactor(0.42)
            .accessibilityLabel("Timecode \(tc)")
            .accessibilityIdentifier("slate.timecode")
    }

    @ViewBuilder
    private func sourceTag(name: String, locked: Bool, stacked: Bool) -> some View {
        let dotColor = locked
            ? WT.ok
            : (store.telemetry.externalSyncActive ? WT.warn : palette.inkTertiary)

        if stacked {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 6, height: 6)
                    Text(name.uppercased())
                        .font(WT.mono(10, weight: .semibold))
                        .tracking(0.6)
                        .foregroundStyle(palette.inkSecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                Text(locked ? "LOCKED" : "FREE RUN")
                    .font(WT.mono(8.5, weight: .medium))
                    .tracking(0.7)
                    .foregroundStyle(palette.inkTertiary)
                    .lineLimit(1)
                    .padding(.leading, 11)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Timecode source \(name), \(locked ? "locked" : "free run")")
        } else {
            HStack(spacing: 6) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 6, height: 6)
                Text(locked ? "\(name.uppercased()) · LOCKED" : name.uppercased())
                    .font(WT.mono(10.5, weight: .semibold))
                    .tracking(0.7)
                    .foregroundStyle(palette.inkSecondary)
                    .lineLimit(1)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Timecode source \(name), \(locked ? "locked" : "free run")")
        }
    }

    private var stampCluster: some View {
        HStack(spacing: 5) {
            if isMOS {
                Text("MOS")
                    .font(WT.mono(10.5, weight: .heavy))
                    .tracking(0.9)
                    .foregroundStyle(palette.stampInk)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.stampFill, in: RoundedRectangle(cornerRadius: 3, style: .continuous))
                    .lineLimit(1)
                    .fixedSize()
            }
            if isTailSlate {
                Text("TAIL")
                    .font(WT.mono(10.5, weight: .heavy))
                    .tracking(0.9)
                    .foregroundStyle(palette.ink)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .overlay {
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .strokeBorder(palette.ink, lineWidth: 1.5)
                    }
                    .lineLimit(1)
                    .fixedSize()
            }
        }
    }
}

// MARK: - Isolated Camera Metadata Strip

private struct SlateCameraStrip: View {
    let store: WitnessStore
    let width: CGFloat
    let height: CGFloat
    let isLandscape: Bool
    let palette: SlatePalette

    private struct Item {
        let label: String
        let value: String
        let weight: CGFloat
    }

    private var items: [Item] {
        let slate = store.slate
        let camLabel = slate.cameraLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let slateFilter = slate.filter.trimmingCharacters(in: .whitespacesAndNewlines)
        let acam = store.acam
        let acamBody = acam.body.trimmingCharacters(in: .whitespacesAndNewlines)
        let useACam = store.setup.beside && !acamBody.isEmpty

        if useACam {
            let camText = camLabel.isEmpty ? acamBody : "\(camLabel) · \(acamBody)"

            let focal = acam.focalLengthMM > 0 ? "\(SlateFormat.compactNumber(acam.focalLengthMM))mm" : ""
            let stop = acam.tStop > 0 ? String(format: "T%.1f", acam.tStop) : ""
            let model = acam.lensModel.trimmingCharacters(in: .whitespacesAndNewlines)
            let lensText: String = {
                if !focal.isEmpty && !stop.isEmpty { return "\(focal) \(stop)" }
                if !model.isEmpty { return model }
                if !focal.isEmpty { return focal }
                return "—"
            }()

            let fpsText = acam.fps > 0 ? Setup.Camera.formatFPS(acam.fps) : "—"
            let shutterText = acam.shutterAngleDeg > 0 ? "\(SlateFormat.compactNumber(acam.shutterAngleDeg))°" : "—"
            let isoText = acam.iso > 0 ? "\(acam.iso)" : "—"
            let wbText: String = {
                guard acam.kelvin > 0 else { return "—" }
                if acam.tint == 0 { return "\(acam.kelvin)K" }
                return "\(acam.kelvin)K \(acam.tint > 0 ? "+" : "")\(acam.tint)"
            }()
            let rawColor = acam.colorSpace.trimmingCharacters(in: .whitespacesAndNewlines)
            let colorText = rawColor.isEmpty
                ? "—"
                : (rawColor.components(separatedBy: " / ").first ?? rawColor)
            let filterText: String = {
                if !slateFilter.isEmpty { return slateFilter }
                let nd = acam.ndFilter.trimmingCharacters(in: .whitespacesAndNewlines)
                let diff = acam.diffusionFilter.trimmingCharacters(in: .whitespacesAndNewlines)
                let parts = [nd, diff].filter { !$0.isEmpty }
                return parts.isEmpty ? "—" : parts.joined(separator: " · ")
            }()

            return [
                Item(label: "CAM", value: camText, weight: 1.05),
                Item(label: "LENS", value: lensText, weight: 1.25),
                Item(label: "FPS", value: fpsText, weight: 0.72),
                Item(label: "SHUTTER", value: shutterText, weight: 0.93),
                Item(label: "ISO", value: isoText, weight: 0.75),
                Item(label: "WB", value: wbText, weight: 0.95),
                Item(label: "COLOR", value: colorText, weight: 1.25),
                Item(label: "FILTER", value: filterText, weight: 1.10),
            ]
        } else {
            let reading = store.reading
            let active = store.activeCamera
            let camText = camLabel.isEmpty ? "—" : camLabel
            let lensText: String = {
                if reading.focalLength35mm.isFinite, reading.focalLength35mm > 0 {
                    let mm = "\(Int(reading.focalLength35mm.rounded()))mm"
                    if reading.aperture.isFinite, reading.aperture > 0 {
                        return "\(mm) \(reading.apertureLabel)"
                    }
                    return mm
                }
                return WT.lensDisplayName(active.lens)
            }()
            let fpsVal = active.fps > 0 ? active.fps : reading.fps
            let fpsText = fpsVal > 0 ? Setup.Camera.formatFPS(fpsVal) : "—"
            let shutterText = reading.shutterLabel
            let isoText = reading.iso.isFinite && reading.iso > 0 ? "\(Int(reading.iso.rounded()))" : "—"
            let wbText = reading.kelvin.isFinite && reading.kelvin > 0 ? "\(Int(reading.kelvin.rounded()))K" : "—"
            let colorText = WT.colorSpaceLabel(reading.colorSpace)
            let filterText = slateFilter.isEmpty ? "—" : slateFilter

            return [
                Item(label: "CAM", value: camText, weight: 0.85),
                Item(label: "LENS", value: lensText, weight: 1.30),
                Item(label: "FPS", value: fpsText, weight: 0.75),
                Item(label: "SHUTTER", value: shutterText, weight: 0.95),
                Item(label: "ISO", value: isoText, weight: 0.80),
                Item(label: "WB", value: wbText, weight: 0.95),
                Item(label: "COLOR", value: colorText, weight: 1.30),
                Item(label: "FILTER", value: filterText, weight: 1.10),
            ]
        }
    }

    var body: some View {
        let list = items
        if isLandscape {
            let totalWeight = list.reduce(CGFloat(0)) { $0 + $1.weight }
            let usable = max(80, width - CGFloat(list.count - 1))
            HStack(spacing: 0) {
                ForEach(Array(list.enumerated()), id: \.offset) { idx, item in
                    let isLast = idx == list.count - 1
                    cell(item, compact: true)
                        .frame(
                            width: isLast ? nil : floor(usable * (item.weight / totalWeight)),
                            height: height
                        )
                        .frame(maxWidth: isLast ? .infinity : nil)
                    if !isLast {
                        Rectangle()
                            .fill(palette.ruleMinor)
                            .frame(width: 1)
                    }
                }
            }
        } else {
            let row1H = floor((height - 1) * 0.5)
            let row2H = height - 1 - row1H
            VStack(spacing: 0) {
                portraitRow(Array(list.prefix(4)), rowHeight: row1H)
                Rectangle()
                    .fill(palette.ruleMinor)
                    .frame(height: 1)
                portraitRow(Array(list.suffix(4)), rowHeight: row2H)
            }
        }
    }

    private func portraitRow(_ rowItems: [Item], rowHeight: CGFloat) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(rowItems.enumerated()), id: \.offset) { idx, item in
                cell(item, compact: false)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if idx < rowItems.count - 1 {
                    Rectangle()
                        .fill(palette.ruleMinor)
                        .frame(width: 1)
                }
            }
        }
        .frame(height: rowHeight)
    }

    private func cell(_ item: Item, compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: compact ? 1 : 2) {
            Text(item.label)
                .font(.system(size: compact ? 8.5 : 9, weight: .semibold))
                .tracking(0.85)
                .foregroundStyle(palette.inkSecondary)
                .lineLimit(1)
            Text(item.value)
                .font(.system(size: compact ? 12 : 13, weight: .bold).monospacedDigit())
                .foregroundStyle(item.value == "—" ? palette.inkTertiary : palette.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.62)
        }
        .padding(.horizontal, compact ? 7 : 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - 1 Hz JSON QR Code (Zero 24 Hz CIImage Churn)

private struct SlateQRBox: View {
    let store: WitnessStore
    let uuid: String
    let scene: String
    let shot: String
    let take: Int
    let fps: Double
    let clapLatchTC: String?
    let size: CGFloat
    let quietZone: CGFloat
    let borderColor: Color

    @Environment(\.scenePhase) private var scenePhase
    @State private var sampledTC: String = "00:00:00:00"

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0, paused: scenePhase == .background)) { context in
            let payload = Self.makeJSONPayload(
                uuid: uuid,
                scene: scene,
                shot: shot,
                take: take,
                fps: fps,
                tc: clapLatchTC ?? sampledTC
            )
            EquatableSlateQR(payload: payload, size: size, quietZone: quietZone)
                .equatable()
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: 0.75)
                }
                .accessibilityIdentifier("slate.qr")
                .onChange(of: context.date) { _, newDate in
                    sampleTimecode(at: newDate)
                }
        }
        .onAppear {
            sampleTimecode(at: Date())
        }
    }

    private func sampleTimecode(at date: Date) {
        let next = SlateFormat.resolveTimecode(
            telemetryTC: store.telemetry.timecode,
            locked: store.telemetry.timecodeLocked,
            fps: fps,
            at: date
        )
        if next != sampledTC {
            sampledTC = next
        }
    }

    private static func makeJSONPayload(
        uuid: String,
        scene: String,
        shot: String,
        take: Int,
        fps: Double,
        tc: String
    ) -> String {
        let fpsValue: Any = {
            guard fps.isFinite, fps > 0 else { return 24 }
            if abs(fps - fps.rounded()) < 0.001 {
                return Int(fps.rounded())
            }
            return (fps * 1000.0).rounded() / 1000.0
        }()
        let dict: [String: Any] = [
            "uuid": uuid,
            "scene": scene,
            "shot": shot,
            "take": take,
            "fps": fpsValue,
            "tc": tc,
        ]
        guard JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return json
    }
}

private struct EquatableSlateQR: View, Equatable {
    let payload: String
    let size: CGFloat
    let quietZone: CGFloat

    nonisolated static func == (lhs: EquatableSlateQR, rhs: EquatableSlateQR) -> Bool {
        lhs.payload == rhs.payload && lhs.size == rhs.size && lhs.quietZone == rhs.quietZone
    }

    var body: some View {
        QRCodeView(payload: payload, size: size, quietZone: quietZone, correctionLevel: "M")
    }
}

// MARK: - Display Reference Strip (6-Step Greyscale + 6 Color Bars)

private struct SlateDisplayRefStrip: View {
    let palette: SlatePalette

    private static let greySteps: [Color] = [
        Color(hex: 0x000000),
        Color(hex: 0x333333),
        Color(hex: 0x666666),
        Color(hex: 0x999999),
        Color(hex: 0xCCCCCC),
        Color(hex: 0xFFFFFF),
    ]

    private static let colorBars: [Color] = [
        Color(.sRGB, red: 0.75, green: 0.0, blue: 0.0, opacity: 1.0),
        Color(.sRGB, red: 0.0, green: 0.75, blue: 0.0, opacity: 1.0),
        Color(.sRGB, red: 0.0, green: 0.0, blue: 0.75, opacity: 1.0),
        Color(.sRGB, red: 0.0, green: 0.75, blue: 0.75, opacity: 1.0),
        Color(.sRGB, red: 0.75, green: 0.0, blue: 0.75, opacity: 1.0),
        Color(.sRGB, red: 0.75, green: 0.75, blue: 0.0, opacity: 1.0),
    ]

    var body: some View {
        HStack(spacing: 0) {
            Text("Display ref")
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(palette.inkSecondary)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 8)
                .frame(maxHeight: .infinity)
                .background(palette.board)

            Rectangle()
                .fill(palette.rule)
                .frame(width: 1)

            ForEach(Array(Self.greySteps.enumerated()), id: \.offset) { _, color in
                Rectangle()
                    .fill(color)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Rectangle()
                .fill(palette.rule)
                .frame(width: 1)

            ForEach(Array(Self.colorBars.enumerated()), id: \.offset) { _, color in
                Rectangle()
                    .fill(color)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(height: 18)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Display ref, 6-step neutral greyscale and 6 color bars")
    }
}

// MARK: - Inline Slate Edit Sheet

private struct SlateEditSheet: View {
    let attachTargetName: String?
    let onSave: (SlateMetadata) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft: SlateMetadata
    @State private var takeText: String

    private enum SyncTone: String, CaseIterable, Hashable {
        case chirp, pop
        var label: String {
            switch self {
            case .chirp: "Chirp · 1–6 kHz"
            case .pop: "Pop · 1 kHz"
            }
        }
    }

    init(
        initial: SlateMetadata,
        attachTargetName: String?,
        onSave: @escaping (SlateMetadata) -> Void
    ) {
        self.attachTargetName = attachTargetName
        self.onSave = onSave
        var seeded = initial
        seeded.take = max(1, initial.take)
        _draft = State(initialValue: seeded)
        _takeText = State(initialValue: "\(seeded.take)")
    }

    private var syncToneBinding: Binding<SyncTone> {
        Binding(
            get: { draft.useChirp ? .chirp : .pop },
            set: { draft.useChirp = ($0 == .chirp) }
        )
    }

    private var attachFooter: String {
        if let attachTargetName, !attachTargetName.isEmpty {
            return "Encoded in the slate QR code. Saves to \(attachTargetName)."
        }
        return "Encoded in the slate QR code and applied to the next recording."
    }

    var body: some View {
        VStack(spacing: 0) {
            WitnessSheetHeader(
                title: "Edit Slate",
                subtitle: draft.shortCode,
                onClose: { dismiss() },
                closeID: "slate.edit.close"
            ) {
                Button(action: commitAndDismiss) {
                    Text("Save")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(WT.base)
                        .padding(.horizontal, 14)
                        .frame(height: 32)
                        .background(WT.ink, in: .capsule)
                        .frame(minWidth: WT.hitMin, minHeight: WT.hitMin)
                        .contentShape(Rectangle())
                }
                .buttonStyle(WitnessPressStyle())
                .accessibilityLabel("Save slate")
                .accessibilityIdentifier("slate.edit.save")
            }

            ScrollView {
                VStack(spacing: 18) {
                    WitnessSection(title: "Shot") {
                        SlateTextFieldRow(
                            title: "Roll",
                            placeholder: "A001",
                            text: $draft.roll,
                            capitalization: .characters,
                            disableAutocorrect: true,
                            accessibilityID: "slate.edit.roll"
                        )
                        WitnessDivider()
                        SlateTextFieldRow(
                            title: "Scene",
                            placeholder: "01",
                            text: $draft.scene,
                            capitalization: .characters,
                            disableAutocorrect: true,
                            accessibilityID: "slate.edit.scene"
                        )
                        WitnessDivider()
                        SlateTextFieldRow(
                            title: "Shot",
                            placeholder: "A",
                            text: $draft.shot,
                            capitalization: .characters,
                            disableAutocorrect: true,
                            accessibilityID: "slate.edit.shot"
                        )
                        WitnessDivider()
                        takeEditorRow
                        WitnessDivider()
                        SlateTextFieldRow(
                            title: "Camera",
                            placeholder: "W",
                            text: $draft.cameraLabel,
                            capitalization: .characters,
                            disableAutocorrect: true,
                            accessibilityID: "slate.edit.camera"
                        )
                        WitnessDivider()
                        SlateTextFieldRow(
                            title: "Filter",
                            placeholder: "Clear",
                            text: $draft.filter,
                            capitalization: .words,
                            disableAutocorrect: true,
                            accessibilityID: "slate.edit.filter"
                        )
                    }

                    WitnessSection(title: "Production & Crew") {
                        SlateTextFieldRow(
                            title: "Production",
                            placeholder: "Optional",
                            text: $draft.production,
                            capitalization: .words,
                            accessibilityID: "slate.edit.production"
                        )
                        WitnessDivider()
                        SlateTextFieldRow(
                            title: "Director",
                            placeholder: "Optional",
                            text: $draft.director,
                            capitalization: .words,
                            accessibilityID: "slate.edit.director"
                        )
                        WitnessDivider()
                        SlateTextFieldRow(
                            title: "DP",
                            placeholder: "Optional",
                            text: $draft.dp,
                            capitalization: .words,
                            accessibilityID: "slate.edit.dp"
                        )
                        WitnessDivider()
                        SlateTextFieldRow(
                            title: "VFX Sup",
                            placeholder: "Optional",
                            text: $draft.vfxSup,
                            capitalization: .words,
                            accessibilityID: "slate.edit.vfx"
                        )
                    }

                    WitnessSection(title: "Notes") {
                        TextField(
                            "",
                            text: $draft.notes,
                            prompt: Text("Optional take note").foregroundStyle(WT.inkTertiary),
                            axis: .vertical
                        )
                        .font(.system(size: 15))
                        .foregroundStyle(WT.ink)
                        .tint(WT.ink)
                        .lineLimit(2...5)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .frame(minHeight: 60, alignment: .topLeading)
                        .accessibilityLabel("Notes")
                        .accessibilityIdentifier("slate.edit.notes")
                    }

                    WitnessSection(title: "Sync & Display") {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Sync tone")
                                .font(.system(size: 15))
                                .foregroundStyle(WT.ink)
                            WitnessSegmentedBar(
                                items: SyncTone.allCases,
                                selection: syncToneBinding,
                                label: \.label,
                                idPrefix: "slate.edit.sync",
                                compact: true
                            )
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)

                        WitnessDivider()

                        Toggle("MOS (no sound)", isOn: $draft.isMOS)
                            .toggleStyle(.witness)
                            .font(.system(size: 15))
                            .padding(.horizontal, 14)
                            .accessibilityIdentifier("slate.edit.mos")

                        WitnessDivider()

                        Toggle("Tail slate", isOn: $draft.isTailSlate)
                            .toggleStyle(.witness)
                            .font(.system(size: 15))
                            .padding(.horizontal, 14)
                            .accessibilityIdentifier("slate.edit.tail")

                        WitnessDivider()

                        Toggle("Display ref strip", isOn: $draft.showColorStrip)
                            .toggleStyle(.witness)
                            .font(.system(size: 15))
                            .padding(.horizontal, 14)
                            .accessibilityIdentifier("slate.edit.color_strip")
                    }

                    WitnessSection(title: "Shot UUID", footer: attachFooter) {
                        HStack {
                            Text(draft.shotUUID)
                                .font(WT.mono(12, weight: .regular))
                                .foregroundStyle(WT.inkSecondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.68)
                                .textSelection(.enabled)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 14)
                        .frame(minHeight: WT.rowHeight)

                        WitnessDivider()

                        Button {
                            draft.shotUUID = UUID().uuidString
                            WT.hapticSelect()
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                    .font(.system(size: 14, weight: .medium))
                                Text("New Shot UUID")
                                    .font(.system(size: 15, weight: .medium))
                                Spacer()
                            }
                            .foregroundStyle(WT.ink)
                            .padding(.horizontal, 14)
                            .frame(minHeight: WT.hitMin)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(WitnessPressStyle(pressedScale: 0.98))
                        .accessibilityIdentifier("slate.edit.new_uuid")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
            .scrollEdgeEffectStyle(.soft, for: .vertical)
            .scrollDismissesKeyboard(.interactively)
        }
        .background(WT.sheet.ignoresSafeArea())
        .tint(WT.ink)
    }

    private var takeEditorRow: some View {
        HStack(spacing: 6) {
            Text("Take")
                .font(.system(size: 15))
                .foregroundStyle(WT.ink)

            Spacer(minLength: 8)

            Button {
                let next = max(1, draft.take - 1)
                draft.take = next
                takeText = "\(next)"
                WT.hapticSelect()
            } label: {
                Image(systemName: "minus")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(WT.ink)
                    .frame(width: 30, height: 30)
                    .background(WT.elevated, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .opacity(draft.take > 1 ? 1.0 : 0.35)
                    .frame(width: WT.hitMin, height: WT.hitMin)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WitnessPressStyle())
            .disabled(draft.take <= 1)
            .accessibilityLabel("Decrease take")
            .accessibilityIdentifier("slate.edit.take_minus")

            TextField(
                "",
                text: $takeText,
                prompt: Text("1").foregroundStyle(WT.inkTertiary)
            )
            .font(.system(size: 16, weight: .semibold).monospacedDigit())
            .foregroundStyle(WT.ink)
            .tint(WT.ink)
            .multilineTextAlignment(.center)
            .keyboardType(.numberPad)
            .frame(width: 52, height: 32)
            .background(WT.base, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(WT.hairlineSoft, lineWidth: WT.hairlineWidth)
            }
            .onChange(of: takeText) { _, newValue in
                let digits = Self.asciiDigits(from: newValue)
                if digits != newValue {
                    takeText = digits
                }
                if let parsed = Int(digits), parsed >= 1 {
                    draft.take = parsed
                }
            }
            .accessibilityLabel("Take number")
            .accessibilityIdentifier("slate.edit.take")

            Button {
                let next = min(9999, draft.take + 1)
                draft.take = next
                takeText = "\(next)"
                WT.hapticSelect()
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(WT.ink)
                    .frame(width: 30, height: 30)
                    .background(WT.elevated, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .frame(width: WT.hitMin, height: WT.hitMin)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WitnessPressStyle())
            .accessibilityLabel("Increase take")
            .accessibilityIdentifier("slate.edit.take_plus")
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .frame(minHeight: WT.rowHeight)
    }

    private static func asciiDigits(from text: String) -> String {
        String(text.compactMap { ch -> Character? in
            guard let value = ch.wholeNumberValue, (0...9).contains(value) else { return nil }
            return Character("\(value)")
        }.prefix(4))
    }

    private func commitAndDismiss() {
        var cleaned = draft
        let digits = Self.asciiDigits(from: takeText)
        if let parsed = Int(digits), parsed >= 1 {
            cleaned.take = parsed
        } else {
            cleaned.take = 1
        }
        if cleaned.shotUUID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            cleaned.shotUUID = UUID().uuidString
        }
        onSave(cleaned)
        dismiss()
    }
}

private struct SlateTextFieldRow: View {
    let title: String
    let placeholder: String
    @Binding var text: String
    var capitalization: TextInputAutocapitalization = .sentences
    var disableAutocorrect: Bool = false
    let accessibilityID: String

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 15))
                .foregroundStyle(WT.ink)
                .frame(width: 96, alignment: .leading)

            TextField(
                "",
                text: $text,
                prompt: Text(placeholder).foregroundStyle(WT.inkTertiary)
            )
            .font(.system(size: 15).monospacedDigit())
            .foregroundStyle(WT.ink)
            .tint(WT.ink)
            .multilineTextAlignment(.trailing)
            .textInputAutocapitalization(capitalization)
            .autocorrectionDisabled(disableAutocorrect)
            .frame(minHeight: WT.hitMin)
            .accessibilityLabel(title)
            .accessibilityIdentifier(accessibilityID)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: WT.rowHeight)
    }
}

// MARK: - CADisplayLink 1-Frame Flash Helper (Weak Proxy, No Retain Cycle)

@MainActor
private final class SlateFlashController {
    @MainActor
    private final class WeakProxy: NSObject {
        weak var owner: SlateFlashController?

        init(owner: SlateFlashController) {
            self.owner = owner
        }

        @objc func handleTick(_ link: CADisplayLink) {
            owner?.tick(link)
        }
    }

    nonisolated(unsafe) private var displayLink: CADisplayLink?
    private var firstTimestamp: CFTimeInterval?
    private var holdDuration: CFTimeInterval = 1.0 / 24.0
    private var onFirstTick: ((CFTimeInterval) -> Void)?
    private var onComplete: (() -> Void)?

    func start(
        holdDuration: CFTimeInterval = 1.0 / 24.0,
        onFirstTick: @escaping (CFTimeInterval) -> Void,
        onComplete: @escaping () -> Void
    ) {
        cancel()
        self.firstTimestamp = nil
        self.holdDuration = max(1.0 / 24.0, holdDuration.isFinite ? holdDuration : (1.0 / 24.0))
        self.onFirstTick = onFirstTick
        self.onComplete = onComplete

        let proxy = WeakProxy(owner: self)
        let link = CADisplayLink(target: proxy, selector: #selector(WeakProxy.handleTick(_:)))
        link.add(to: .main, forMode: .common)
        self.displayLink = link
    }

    private func tick(_ link: CADisplayLink) {
        let now = (link.targetTimestamp.isFinite && link.targetTimestamp > 0)
            ? link.targetTimestamp
            : CACurrentMediaTime()
        guard let startedAt = firstTimestamp else {
            firstTimestamp = now
            let first = onFirstTick
            onFirstTick = nil
            first?(now)
            return
        }
        if now - startedAt >= holdDuration {
            let done = onComplete
            cancel()
            done?()
        }
    }

    func cancel() {
        displayLink?.invalidate()
        displayLink = nil
        onFirstTick = nil
        onComplete = nil
        firstTimestamp = nil
    }

    deinit {
        displayLink?.invalidate()
    }
}

// MARK: - Formatting Helpers

private enum SlateFormat {
    static func nonEmpty(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "—" : trimmed
    }

    static func compactNumber(_ value: Double) -> String {
        guard value.isFinite else { return "—" }
        if abs(value - value.rounded()) < 0.05 {
            return "\(Int(value.rounded()))"
        }
        return String(format: "%.1f", value)
    }

    static func rtcTimecode(for date: Date, fps: Double) -> String {
        let nominal = max(1, Int(fps.isFinite && fps > 0 ? fps.rounded() : 24))
        let comps = Calendar.current.dateComponents([.hour, .minute, .second, .nanosecond], from: date)
        let h = comps.hour ?? 0
        let m = comps.minute ?? 0
        let s = comps.second ?? 0
        let frac = min(max(Double(comps.nanosecond ?? 0) / 1_000_000_000.0, 0), 0.999_999)
        let f = min(nominal - 1, max(0, Int(frac * Double(nominal))))
        return String(format: "%02d:%02d:%02d:%02d", h, m, s, f)
    }

    static func resolveTimecode(telemetryTC: String, locked: Bool, fps: Double, at date: Date) -> String {
        if telemetryTC == "00:00:00:00" && !locked {
            return rtcTimecode(for: date, fps: fps)
        }
        return telemetryTC
    }

    static func flashHostLabel(_ event: SlateEvent) -> String {
        if let t = event.tHostFlashPresented, t.isFinite {
            return String(format: "tHost %.3fs", t)
        }
        return "Flash logged"
    }

    static func audioLatencyLabel(_ event: SlateEvent) -> String {
        let ms = event.outputLatencyS * 1000.0
        guard ms.isFinite, ms >= 0 else { return "— ms" }
        return String(format: "%.1f ms", ms)
    }

    static func eventKindLabel(_ kind: String) -> String {
        switch kind {
        case "head_clap": "Head clap"
        case "tail_clap": "Tail clap"
        case "chirp": "Chirp"
        case "pop": "1 kHz pop"
        default: kind.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}
