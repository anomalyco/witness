import Foundation
import RealityKit
import SwiftUI
import os

/// Wraps RealityKit's `ObjectCaptureSession` and on-device `PhotogrammetrySession` (`.reduced` only on iOS).
/// Always preserves raw `scan/object/images/` so users can run `.full` reconstruction on macOS.
@MainActor
final class ObjectCaptureEngine {
    static var isSupported: Bool {
        ObjectCaptureSession.isSupported
    }

    static let macReconstructionNote = "Photos saved. Build the 3D model on a Mac."

    static var isPhotogrammetrySupported: Bool {
        PhotogrammetrySession.isSupported
    }

    private(set) var session: ObjectCaptureSession?
    private var pendingCancellingSession: ObjectCaptureSession?
    var isCancellingForDetach: Bool { pendingCancellingSession != nil }
    private(set) var snapshot = ObjectCaptureSnapshot()

    var onSnapshot: ((ObjectCaptureSnapshot) -> Void)?
    var onCompleted: ((URL?) -> Void)?

    private var objectDir: URL?
    private var imagesDir: URL?
    private var checkpointDir: URL?
    private var observerTasks: [Task<Void, Never>] = []
    private var flipTask: Task<Void, Never>?
    private var reconstructionTask: Task<Void, Never>?
    private var photogrammetry: PhotogrammetrySession?

    private var reconstructOnDevice = true
    private var isAutoCapture = true
    private var passCount = 1
    private var didFlip = false
    private var isCancelled = false
    private var didHandleCaptureComplete = false
    private var didEmitCompletion = false
    private var pendingStartDetecting = false
    private var startedAt: Date?
    private var generation: UInt64 = 0

    func start(objectDir: URL) {
        let t0 = ClockSync.hostTimeNow()
        AppLogger.info("object", "open enter")
        _ = teardownActive(cancelReconstruction: true)
        pendingCancellingSession = nil
        generation &+= 1
        let gen = generation

        self.objectDir = objectDir
        self.imagesDir = nil
        self.passCount = 1
        self.didFlip = false
        self.isCancelled = false
        self.didHandleCaptureComplete = false
        self.didEmitCompletion = false
        self.pendingStartDetecting = false
        self.reconstructOnDevice = true
        self.startedAt = Date()

        guard ObjectCaptureSession.isSupported else {
            didHandleCaptureComplete = true
            snapshot = ObjectCaptureSnapshot(
                stage: .unsupported,
                isAutoCapture: isAutoCapture,
                errorMessage: "Object scan isn't available on this iPhone."
            )
            emitSnapshot()
            return
        }

        let fm = FileManager.default
        let imgDir = objectDir.appending(path: "images", directoryHint: .isDirectory)
        let ckptDir = fm.temporaryDirectory.appending(
            path: "witness-object-ckpt-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )

        do {
            try fm.createDirectory(at: objectDir, withIntermediateDirectories: true)
            // ObjectCaptureSession requires an empty imagesDirectory on start.
            if fm.fileExists(atPath: imgDir.path) {
                let existing = (try? fm.contentsOfDirectory(atPath: imgDir.path)) ?? []
                if !existing.isEmpty {
                    let backup = objectDir.appending(
                        path: "images_prev_\(Int(Date().timeIntervalSince1970))",
                        directoryHint: .isDirectory
                    )
                    try fm.moveItem(at: imgDir, to: backup)
                }
            }
            try fm.createDirectory(at: imgDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: ckptDir, withIntermediateDirectories: true)
        } catch {
            AppLogger.error("object", "failed to prepare directories: \(error.localizedDescription)")
            didHandleCaptureComplete = true
            snapshot = ObjectCaptureSnapshot(
                stage: .failed,
                isAutoCapture: isAutoCapture,
                errorMessage: error.localizedDescription
            )
            emitSnapshot()
            return
        }

        self.imagesDir = imgDir
        self.checkpointDir = ckptDir

        let newSession = ObjectCaptureSession()
        newSession.isAutoCaptureEnabled = isAutoCapture
        self.session = newSession

        let maxShots = newSession.maximumNumberOfInputImages > 0 ? newSession.maximumNumberOfInputImages : 200
        snapshot = ObjectCaptureSnapshot(
            stage: .idle,
            shotsTaken: 0,
            maxShots: maxShots,
            passCount: 1,
            feedback: [],
            reconstructionProgress: 0,
            canCaptureShot: false,
            isAutoCapture: isAutoCapture,
            outputURL: nil,
            errorMessage: nil
        )
        emitSnapshot()

        attachObservers(to: newSession, generation: gen)

        var config = ObjectCaptureSession.Configuration()
        config.checkpointDirectory = ckptDir
        config.isOverCaptureEnabled = true
        newSession.start(imagesDirectory: imgDir, configuration: config)
        AppLogger.info("object", "ObjectCaptureSession started in \(Int(((ClockSync.hostTimeNow() - t0) * 1000).rounded())) ms -> \(imgDir.path)")
    }

    func startDetecting() {
        guard let session else { return }
        if case .initializing = session.state {
            pendingStartDetecting = true
            AppLogger.info("object", "startDetecting() deferred until session reaches .ready")
            return
        }
        pendingStartDetecting = false
        if !session.startDetecting() {
            AppLogger.warn("object", "startDetecting() ignored in state \(String(describing: session.state))")
        }
    }

    func resetDetection() {
        guard let session else { return }
        session.resetDetection()
    }

    func startCapturing() {
        guard let session else { return }
        session.startCapturing()
    }

    func requestShot() {
        guard let session, session.canRequestImageCapture else { return }
        session.requestImageCapture()
    }

    func beginNewPass(flipped: Bool) {
        guard let session, case .capturing = session.state else { return }
        if !flipped {
            passCount += 1
            session.beginNewScanPass()
            snapshot.passCount = passCount
            snapshot.stage = .capturing
            emitSnapshot()
            return
        }

        // RealityKit traps on a flip until the asynchronous pause has completed.
        guard flipTask == nil else { return }
        let gen = generation
        flipTask = Task { @MainActor [weak self] in
            if !session.isPaused {
                session.pause()
                _ = await Self.waitForPaused(true, session: session, timeout: .seconds(3))
            }
            guard let self, !Task.isCancelled, self.generation == gen,
                  self.session === session, !self.isCancelled else { return }
            guard session.isPaused, case .capturing = session.state else {
                session.resume()
                AppLogger.warn("object", "Skipping flip: pause timed out or capture state changed")
                self.flipTask = nil
                return
            }

            self.passCount += 1
            self.didFlip = true
            session.beginNewScanPassAfterFlip()
            session.resume()
            self.snapshot.passCount = self.passCount
            self.snapshot.stage = .capturing
            self.emitSnapshot()

            _ = await Self.waitForPaused(false, session: session, timeout: .seconds(3))
            if self.generation == gen {
                self.flipTask = nil
            }
        }
    }

    private static func waitForPaused(_ target: Bool, session: ObjectCaptureSession, timeout: Duration) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while session.isPaused != target {
            guard !Task.isCancelled, clock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    func setAutoCapture(_ enabled: Bool) {
        isAutoCapture = enabled
        session?.isAutoCaptureEnabled = enabled
        snapshot.isAutoCapture = enabled
        emitSnapshot()
    }

    func finish(reconstructOnDevice: Bool) {
        self.reconstructOnDevice = reconstructOnDevice
        guard !isCancelled else { return }
        guard let session else {
            if !didHandleCaptureComplete, objectDir != nil, imagesDir != nil {
                handleCaptureCompleted(generation: generation)
            }
            return
        }

        switch session.state {
        case .completed:
            handleCaptureCompleted(generation: generation)
        case .capturing:
            session.finish()
        case .finishing:
            break
        case .initializing, .ready, .detecting:
            if session.numberOfShotsTaken > 0 {
                session.finish()
            } else {
                AppLogger.info("object", "finish() called with 0 shots; closing without reconstruction")
                let gen = generation
                didHandleCaptureComplete = true
                pendingStartDetecting = false
                cancelObservers()
                let ckpt = checkpointDir
                checkpointDir = nil
                session.cancel()
                self.session = nil
                if let ckpt {
                    Self.removeCheckpointDir(ckpt, afterSessionCancels: session)
                }
                snapshot.stage = .completed
                snapshot.outputURL = nil
                snapshot.canCaptureShot = false
                snapshot.feedback = []
                emitSnapshot()
                emitCompletion(nil, generation: gen)
            }
        case .failed:
            break
        @unknown default:
            session.finish()
        }
    }

    func cancel() {
        isCancelled = true
        generation &+= 1
        teardownActive(cancelReconstruction: true, armHandoff: true)
        snapshot = ObjectCaptureSnapshot(
            stage: .idle,
            shotsTaken: 0,
            maxShots: snapshot.maxShots,
            passCount: 1,
            feedback: [],
            reconstructionProgress: 0,
            canCaptureShot: false,
            isAutoCapture: isAutoCapture,
            outputURL: nil,
            errorMessage: nil
        )
        emitSnapshot()
        AppLogger.info("object", "ObjectCaptureEngine cancelled")
    }

    /// Cancels the active session while its preview is still mounted.
    /// The coordinator still awaits completion and records handoff settle in `close()`.
    func beginCancelForDetach() {
        guard let session, reconstructionTask == nil else { return }
        switch session.state {
        case .finishing, .completed, .failed:
            return
        default:
            // A preview can detach before the first camera start notification arrives.
            ARKitHandoffGate.beginPause(wasStarting: true)
        }
        isCancelled = true
        generation &+= 1
        if let cancelling = teardownActive(cancelReconstruction: false) {
            pendingCancellingSession = cancelling
        }
    }

    func close() async {
        let t0 = ClockSync.hostTimeNow()
        AppLogger.info("object", "close enter")
        isCancelled = true
        generation &+= 1
        let recon = reconstructionTask
        let cancellingSession = teardownActive(cancelReconstruction: true, armHandoff: true)
            ?? pendingCancellingSession
        pendingCancellingSession = nil
        snapshot = ObjectCaptureSnapshot(
            stage: .idle,
            shotsTaken: 0,
            maxShots: snapshot.maxShots,
            passCount: 1,
            feedback: [],
            reconstructionProgress: 0,
            canCaptureShot: false,
            isAutoCapture: isAutoCapture,
            outputURL: nil,
            errorMessage: nil
        )
        emitSnapshot()
        // Wait briefly for ObjectCaptureSession.cancel() to release its internal ARSession/camera
        // before handing ownership to the next camera owner.
        if let cancellingSession {
            await Self.waitForSessionCancel(cancellingSession, timeoutSeconds: 1.2)
            ARKitHandoffGate.markPaused(settleSeconds: ARKitHandoffGate.midStartupSettleSeconds)
        }
        // PhotogrammetrySession does not own the camera and cleans up its own checkpoint on exit;
        // never block SessionCoordinator teardown indefinitely if pg.outputs stalls.
        if let recon {
            await Self.awaitTaskBounded(recon, timeoutSeconds: 1.0, label: "reconstruction")
        }
        AppLogger.info("object", "ObjectCaptureEngine closed in \(Int(((ClockSync.hostTimeNow() - t0) * 1000).rounded())) ms")
    }

    // MARK: - Observers

    private func attachObservers(to s: ObjectCaptureSession, generation gen: UInt64) {
        observerTasks = [
            Task { [weak self] in
                for await state in s.stateUpdates {
                    guard !Task.isCancelled, let self, self.generation == gen else { break }
                    self.handleState(state, generation: gen)
                }
            },
            Task { [weak self] in
                for await feedback in s.feedbackUpdates {
                    guard !Task.isCancelled, let self, self.generation == gen else { break }
                    self.snapshot.feedback = feedback
                        .compactMap(Self.describeFeedback)
                        .sorted { $0.priority < $1.priority }
                        .map(\.text)
                    self.emitSnapshot()
                }
            },
            Task { [weak self] in
                for await count in s.numberOfShotsTakenUpdates {
                    guard !Task.isCancelled, let self, self.generation == gen else { break }
                    self.snapshot.shotsTaken = count
                    self.emitSnapshot()
                }
            },
            Task { [weak self] in
                for await canCapture in s.canRequestImageCaptureUpdates {
                    guard !Task.isCancelled, let self, self.generation == gen else { break }
                    self.snapshot.canCaptureShot = canCapture
                    self.emitSnapshot()
                }
            },
            Task { [weak self] in
                for await completed in s.userCompletedScanPassUpdates {
                    guard !Task.isCancelled, let self, self.generation == gen else { break }
                    if completed, self.snapshot.stage == .capturing {
                        self.snapshot.stage = .passDone
                        self.emitSnapshot()
                    }
                }
            },
        ]
    }

    private func handleState(_ state: ObjectCaptureSession.CaptureState, generation gen: UInt64) {
        guard !isCancelled, generation == gen else { return }
        switch state {
        case .initializing:
            snapshot.stage = .idle
            emitSnapshot()
        case .ready:
            snapshot.stage = .ready
            snapshot.errorMessage = nil
            emitSnapshot()
            if pendingStartDetecting {
                pendingStartDetecting = false
                startDetecting()
            }
        case .detecting:
            pendingStartDetecting = false
            snapshot.stage = .detecting
            emitSnapshot()
        case .capturing:
            if let s = session, s.userCompletedScanPass {
                snapshot.stage = .passDone
            } else {
                snapshot.stage = .capturing
            }
            emitSnapshot()
        case .finishing:
            snapshot.canCaptureShot = false
            snapshot.feedback = []
            if reconstructOnDevice {
                snapshot.stage = .reconstructing
                snapshot.reconstructionProgress = 0
            }
            emitSnapshot()
        case .completed:
            handleCaptureCompleted(generation: gen)
        case .failed(let error):
            if case ObjectCaptureSession.Error.cancelled = error {
                AppLogger.info("object", "ObjectCaptureSession cancelled externally")
                pendingStartDetecting = false
                didHandleCaptureComplete = true
                cancelObservers()
                session = nil
                removeCheckpointDir()
                snapshot.stage = .failed
                snapshot.canCaptureShot = false
                snapshot.feedback = []
                snapshot.errorMessage = "Object scan was cancelled."
                emitSnapshot()
                emitCompletion(nil, generation: gen)
                return
            }
            AppLogger.error("object", "ObjectCaptureSession failed: \(error.localizedDescription)")
            pendingStartDetecting = false
            didHandleCaptureComplete = true
            cancelObservers()
            session = nil
            removeCheckpointDir()
            snapshot.stage = .failed
            snapshot.canCaptureShot = false
            snapshot.feedback = []
            snapshot.errorMessage = error.localizedDescription
            emitSnapshot()
            emitCompletion(nil, generation: gen)
        @unknown default:
            break
        }
    }

    // MARK: - Completion & On-Device Reconstruction

    private func handleCaptureCompleted(generation gen: UInt64) {
        guard !didHandleCaptureComplete, !isCancelled, generation == gen else { return }
        didHandleCaptureComplete = true

        // Release ObjectCaptureSession before starting PhotogrammetrySession to free camera & GPU memory.
        let finalShots = max(snapshot.shotsTaken, session?.numberOfShotsTaken ?? 0)
        cancelObservers()
        session = nil
        snapshot.shotsTaken = finalShots
        snapshot.canCaptureShot = false
        snapshot.feedback = []

        guard let objectDir, let imagesDir else {
            removeCheckpointDir()
            snapshot.stage = .completed
            emitSnapshot()
            emitCompletion(nil, generation: gen)
            return
        }

        let imageCount = Self.countImageFiles(in: imagesDir)
        let shouldReconstruct = reconstructOnDevice && PhotogrammetrySession.isSupported && imageCount > 0
        let ckpt = checkpointDir
        let passes = passCount
        let flipped = didFlip
        let startDate = startedAt ?? Date()

        guard shouldReconstruct else {
            let needsMac = reconstructOnDevice && !PhotogrammetrySession.isSupported && imageCount > 0
            let note: String? = needsMac
                ? "On-device photogrammetry unavailable; raw images preserved for Mac reconstruction."
                : nil
            Self.writeInfoJSON(
                objectDir: objectDir,
                imageCount: imageCount,
                shotsTaken: finalShots,
                passCount: passes,
                didFlip: flipped,
                reconstructed: false,
                outputFilename: nil,
                stitchingIncomplete: false,
                skippedSamples: 0,
                invalidSamples: 0,
                startedAt: startDate,
                note: note
            )
            removeCheckpointDir()
            snapshot.stage = .completed
            snapshot.reconstructionProgress = 0
            snapshot.outputURL = nil
            snapshot.errorMessage = needsMac ? Self.macReconstructionNote : nil
            emitSnapshot()
            emitCompletion(nil, generation: gen)
            return
        }

        let outputURL = objectDir.appending(path: "object.usdz")
        try? FileManager.default.removeItem(at: outputURL)

        snapshot.stage = .reconstructing
        snapshot.reconstructionProgress = 0
        snapshot.errorMessage = nil
        emitSnapshot()

        reconstructionTask = Task.detached(priority: .userInitiated) { [weak self] in
            if Task.isCancelled {
                Self.removeDirectory(ckpt)
                await MainActor.run { [weak self] in
                    self?.clearCheckpointDirRef(ckpt)
                }
                return
            }

            var pgConfig = PhotogrammetrySession.Configuration()
            pgConfig.isObjectMaskingEnabled = true
            pgConfig.featureSensitivity = .normal
            pgConfig.sampleOrdering = .unordered
            if let ckpt, FileManager.default.fileExists(atPath: ckpt.path) {
                pgConfig.checkpointDirectory = ckpt
            }

            let pg: PhotogrammetrySession
            do {
                pg = try PhotogrammetrySession(input: imagesDir, configuration: pgConfig)
            } catch {
                await MainActor.run { [weak self] in
                    if let self {
                        self.finishReconstruction(
                            generation: gen,
                            objectDir: objectDir,
                            checkpointDir: ckpt,
                            imageCount: imageCount,
                            shotsTaken: finalShots,
                            passes: passes,
                            flipped: flipped,
                            startedAt: startDate,
                            producedURL: nil,
                            error: error,
                            stitchingIncomplete: false,
                            skipped: 0,
                            invalid: 0
                        )
                    } else {
                        Self.removeDirectory(ckpt)
                    }
                }
                return
            }

            let registered: Bool = await MainActor.run { [weak self] in
                guard !Task.isCancelled, let self, !self.isCancelled, self.generation == gen else {
                    return false
                }
                self.photogrammetry = pg
                return true
            }
            guard registered, !Task.isCancelled else {
                pg.cancel()
                Self.removeDirectory(ckpt)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.clearCheckpointDirRef(ckpt)
                    if self.generation == gen {
                        self.photogrammetry = nil
                        self.reconstructionTask = nil
                    }
                }
                return
            }

            var producedURL: URL?
            var requestError: Error?
            var stitchingIncomplete = false
            var skippedCount = 0
            var invalidCount = 0
            var wasCancelled = false

            do {
                try await withTaskCancellationHandler {
                    guard !Task.isCancelled else {
                        wasCancelled = true
                        pg.cancel()
                        return
                    }
                    // iOS PhotogrammetrySession supports `.reduced` detail ONLY; raw images stay in `images/` for Mac `.full`.
                    try pg.process(requests: [.modelFile(url: outputURL, detail: .reduced)])
                    if Task.isCancelled {
                        wasCancelled = true
                        pg.cancel()
                        return
                    }
                    for try await output in pg.outputs {
                        if Task.isCancelled {
                            wasCancelled = true
                            pg.cancel()
                            break
                        }
                        switch output {
                        case .requestProgress(_, let fraction):
                            let clamped = min(max(fraction, 0), 1)
                            await MainActor.run { [weak self] in
                                guard let self, !self.isCancelled, self.generation == gen else { return }
                                self.snapshot.reconstructionProgress = clamped
                                self.emitSnapshot()
                            }
                        case .requestComplete(_, let result):
                            if case .modelFile(let url) = result {
                                producedURL = url
                            }
                        case .requestError(_, let err):
                            requestError = err
                            AppLogger.error("object", "photogrammetry request error: \(err.localizedDescription)")
                        case .processingComplete:
                            break
                        case .processingCancelled:
                            wasCancelled = true
                        case .stitchingIncomplete:
                            stitchingIncomplete = true
                            AppLogger.warn("object", "photogrammetry stitching incomplete")
                        case .skippedSample(let id):
                            skippedCount += 1
                            AppLogger.debug("object", "skipped sample \(id)")
                        case .invalidSample(let id, let reason):
                            invalidCount += 1
                            AppLogger.warn("object", "invalid sample \(id): \(reason)")
                        case .inputComplete, .automaticDownsampling, .requestProgressInfo:
                            break
                        @unknown default:
                            break
                        }
                        if case .processingComplete = output { break }
                        if case .processingCancelled = output { break }
                    }
                } onCancel: {
                    pg.cancel()
                }
            } catch {
                if !Task.isCancelled {
                    requestError = error
                } else {
                    wasCancelled = true
                }
            }

            let taskCancelled = Task.isCancelled
            let finalProducedURL = producedURL
            let finalRequestError = requestError
            let finalStitchingIncomplete = stitchingIncomplete
            let finalSkipped = skippedCount
            let finalInvalid = invalidCount
            let finalWasCancelled = wasCancelled

            await MainActor.run { [weak self] in
                guard let self else {
                    Self.removeDirectory(ckpt)
                    return
                }
                if taskCancelled || self.isCancelled || self.generation != gen {
                    self.removeCheckpointDir(ckpt)
                    if self.generation == gen {
                        self.photogrammetry = nil
                        self.reconstructionTask = nil
                    }
                    return
                }
                let effectiveURL = finalWasCancelled ? nil : finalProducedURL
                let effectiveError: Error? = finalWasCancelled
                    ? (finalRequestError ?? CancellationError())
                    : finalRequestError
                self.finishReconstruction(
                    generation: gen,
                    objectDir: objectDir,
                    checkpointDir: ckpt,
                    imageCount: imageCount,
                    shotsTaken: finalShots,
                    passes: passes,
                    flipped: flipped,
                    startedAt: startDate,
                    producedURL: effectiveURL,
                    error: effectiveError,
                    stitchingIncomplete: finalStitchingIncomplete,
                    skipped: finalSkipped,
                    invalid: finalInvalid
                )
            }
        }
    }

    private func finishReconstruction(
        generation gen: UInt64,
        objectDir: URL,
        checkpointDir ckpt: URL?,
        imageCount: Int,
        shotsTaken: Int,
        passes: Int,
        flipped: Bool,
        startedAt: Date,
        producedURL: URL?,
        error: Error?,
        stitchingIncomplete: Bool,
        skipped: Int,
        invalid: Int
    ) {
        removeCheckpointDir(ckpt)
        guard generation == gen else { return }
        photogrammetry = nil
        reconstructionTask = nil
        guard !isCancelled else { return }

        let validURL: URL? = producedURL.flatMap {
            FileManager.default.fileExists(atPath: $0.path) ? $0 : nil
        }

        Self.writeInfoJSON(
            objectDir: objectDir,
            imageCount: imageCount,
            shotsTaken: shotsTaken,
            passCount: passes,
            didFlip: flipped,
            reconstructed: validURL != nil,
            outputFilename: validURL?.lastPathComponent,
            stitchingIncomplete: stitchingIncomplete,
            skippedSamples: skipped,
            invalidSamples: invalid,
            startedAt: startedAt,
            note: (error is CancellationError) ? "Reconstruction was cancelled; raw images kept for Mac." : error?.localizedDescription
        )

        if let validURL {
            snapshot.stage = .completed
            snapshot.reconstructionProgress = 1.0
            snapshot.outputURL = validURL
            snapshot.errorMessage = nil
            if stitchingIncomplete {
                AppLogger.warn("object", "stitching incomplete for \(validURL.lastPathComponent); raw images kept for Mac")
            }
            AppLogger.info("object", "reconstructed \(validURL.lastPathComponent) from \(imageCount) images")
        } else {
            snapshot.stage = .failed
            snapshot.outputURL = nil
            snapshot.errorMessage = (error is CancellationError)
                ? "3D model cancelled. Photos were saved."
                : (error?.localizedDescription ?? "Couldn't build the 3D model. Photos were saved for Mac.")
            AppLogger.error("object", "reconstruction failed: \(snapshot.errorMessage ?? "")")
        }
        emitSnapshot()
        emitCompletion(validURL, generation: gen)
    }

    // MARK: - Helpers

    @discardableResult
    private func teardownActive(cancelReconstruction: Bool, armHandoff: Bool = false) -> ObjectCaptureSession? {
        pendingStartDetecting = false
        cancelObservers()
        let ckpt = checkpointDir
        checkpointDir = nil
        var cancellingSession: ObjectCaptureSession?
        if let s = session {
            switch s.state {
            case .completed, .failed:
                break
            default:
                if armHandoff {
                    let wasStarting = if case .initializing = s.state { true } else { false }
                    ARKitHandoffGate.beginPause(wasStarting: wasStarting)
                }
                s.cancel()
                cancellingSession = s
            }
            session = nil
        }
        let hasActiveReconstruction = reconstructionTask != nil
        if cancelReconstruction {
            photogrammetry?.cancel()
            photogrammetry = nil
            reconstructionTask?.cancel()
            reconstructionTask = nil
        }
        // Defer deleting checkpointDir while an async cancel is still draining.
        // When reconstructionTask is active, it owns cleanup of its captured ckpt on exit.
        if hasActiveReconstruction {
            return cancellingSession
        } else if let cancellingSession, let ckpt {
            Self.removeCheckpointDir(ckpt, afterSessionCancels: cancellingSession)
        } else if let ckpt {
            Task.detached(priority: .utility) { Self.removeDirectory(ckpt) }
        }
        return cancellingSession
    }

    private static func isTerminal(_ state: ObjectCaptureSession.CaptureState) -> Bool {
        switch state {
        case .completed, .failed:
            return true
        default:
            return false
        }
    }

    private static func waitForSessionCancel(_ session: ObjectCaptureSession, timeoutSeconds: Double) async {
        guard !isTerminal(session.state) else { return }
        let updates = session.stateUpdates
        // Poll alongside stateUpdates so a transition between the state check and stream
        // subscription (or a fresh stream that omits the terminal update) cannot stall 1.2 s.
        let poller = Task { @MainActor in
            while !Task.isCancelled, !isTerminal(session.state) {
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        let waiter = Task { @MainActor in
            var iterator = updates.makeAsyncIterator()
            if isTerminal(session.state) {
                poller.cancel()
                return
            }
            while !Task.isCancelled, let state = await iterator.next() {
                if isTerminal(state) {
                    poller.cancel()
                    return
                }
            }
        }
        await awaitTaskBounded(poller, timeoutSeconds: timeoutSeconds, label: "session.cancel")
        waiter.cancel()
        poller.cancel()
    }

    private static func awaitTaskBounded(_ task: Task<Void, Never>, timeoutSeconds: Double, label: String) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let done = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable (Bool) -> Void = { timedOut in
                let should = done.withLock { f -> Bool in
                    if f { return false }
                    f = true
                    return true
                }
                guard should else { return }
                if timedOut {
                    AppLogger.warn("object", "close() timed out waiting for \(label) after \(String(format: "%.1f", timeoutSeconds))s")
                }
                cont.resume()
            }
            let timer = DispatchWorkItem { finish(true) }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(
                deadline: .now() + max(0.1, timeoutSeconds),
                execute: timer
            )
            Task {
                _ = await task.result
                timer.cancel()
                finish(false)
            }
        }
    }

    private func cancelObservers() {
        flipTask?.cancel()
        flipTask = nil
        for t in observerTasks { t.cancel() }
        observerTasks.removeAll()
    }

    private func removeCheckpointDir() {
        removeCheckpointDir(checkpointDir)
    }

    private func removeCheckpointDir(_ dir: URL?) {
        guard let dir else { return }
        clearCheckpointDirRef(dir)
        Self.removeDirectory(dir)
    }

    private func clearCheckpointDirRef(_ dir: URL?) {
        if let dir, checkpointDir == dir {
            checkpointDir = nil
        }
    }

    nonisolated private static func removeDirectory(_ dir: URL?) {
        guard let dir else { return }
        try? FileManager.default.removeItem(at: dir)
    }

    private static func removeCheckpointDir(_ dir: URL, afterSessionCancels session: ObjectCaptureSession) {
        Task { @MainActor in
            switch session.state {
            case .completed, .failed:
                removeDirectory(dir)
                return
            default:
                break
            }
            let waiter = Task { @MainActor in
                for await state in session.stateUpdates {
                    if case .completed = state { break }
                    if case .failed = state { break }
                }
            }
            let timeout = Task {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                waiter.cancel()
            }
            _ = await waiter.result
            timeout.cancel()
            removeDirectory(dir)
        }
    }

    private func emitSnapshot() {
        onSnapshot?(snapshot)
    }

    private func emitCompletion(_ url: URL?, generation gen: UInt64) {
        guard !didEmitCompletion, !isCancelled, generation == gen else { return }
        didEmitCompletion = true
        onCompleted?(url)
    }

    private static func countImageFiles(in dir: URL) -> Int {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        let exts: Set<String> = ["heic", "heif", "jpg", "jpeg", "png", "dng", "tif", "tiff"]
        return items.filter { exts.contains($0.pathExtension.lowercased()) }.count
    }

    private static func writeInfoJSON(
        objectDir: URL,
        imageCount: Int,
        shotsTaken: Int,
        passCount: Int,
        didFlip: Bool,
        reconstructed: Bool,
        outputFilename: String?,
        stitchingIncomplete: Bool,
        skippedSamples: Int,
        invalidSamples: Int,
        startedAt: Date,
        note: String?
    ) {
        var info: [String: Any] = [
            "kind": "object_capture",
            "schema": 1,
            "started_at": SafeJSON.isoString(startedAt),
            "completed_at": SafeJSON.isoString(),
            "images_dir": "images",
            "images_preserved": true,
            "mac_full_ready": imageCount > 0,
            "image_count": imageCount,
            "shots_taken": shotsTaken,
            "pass_count": passCount,
            "flipped": didFlip,
            "reconstructed_on_device": reconstructed,
            "detail": reconstructed ? "reduced" : "none",
            "stitching_incomplete": stitchingIncomplete,
            "skipped_samples": skippedSamples,
            "invalid_samples": invalidSamples,
        ]
        if let outputFilename { info["model_file"] = outputFilename }
        if let note, !note.isEmpty { info["note"] = note }
        SafeJSON.write(info, to: objectDir.appending(path: "info.json"))
    }

    private static func describeFeedback(_ fb: ObjectCaptureSession.Feedback) -> (priority: Int, text: String)? {
        switch fb {
        case .environmentTooDark: (0, "Too dark to scan. Add light.")
        case .objectNotDetected: (1, "Point at an object")
        case .outOfFieldOfView: (2, "Center the object")
        case .objectTooClose: (3, "Move farther away")
        case .objectTooFar: (4, "Move closer")
        case .movingTooFast: (5, "Move slower to take photos")
        case .overCapturing: (6, "Move to a new angle")
        case .environmentLowLight, .objectNotFlippable: nil
        @unknown default: nil
        }
    }
}
