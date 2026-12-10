/*
 * SportsCoach – CoachChatViewModel.swift
 *
 * Observable state for the coaching chat sheet.
 *
 * Responsibilities
 * ─────────────────
 * • Owns the visible message history.
 * • Drives model availability checks and surfaces friendly error states.
 * • Submits questions to CoachAnalysisService, receiving streaming snapshots
 *   and updating the latest coach bubble in-place.
 * • Accepts a confirmed frame set from FramePreviewSheet via setFrames(), then
 *   immediately fires a background cache-warm request so the server pre-processes
 *   the images before the user types their first question (cutting first-question
 *   latency from ~30s to ~3s via Ollama's KV-cache reuse).
 * • Retains the last sent frames so follow-up questions reuse the same footage
 *   without needing the camera to be actively streaming.
 */

import Foundation
import Observation
import UIKit
import os

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "SportsCoach", category: "CoachChat")

@Observable
@MainActor
final class CoachChatViewModel {

    // MARK: - Server availability

    /// Tracks whether the Ollama server on the Mac Mini is reachable.
    enum ServerAvailability {
        case unknown       // Not yet checked
        case checking      // Probe in-flight
        case available     // Server responded
        case unavailable   // Server unreachable
    }

    // MARK: - Public state

    /// All messages shown in the chat list (oldest first).
    private(set) var messages: [ChatMessage] = []

    /// `true` while the model is streaming a response.
    private(set) var isAnalysing: Bool = false

    /// Surfaced so the view can show connection status and a retry button.
    private(set) var serverAvailability: ServerAvailability = .unknown

    /// The SSID of the Wi-Fi network the iPhone is currently connected to.
    /// Nil if unknown or permission not granted. Updated periodically.
    private(set) var currentSSID: String? = nil

    /// Non-empty when a non-streaming error should be displayed.
    var errorMessage: String = ""
    var showError: Bool = false

    /// Exposes past sessions for the history sheet.
    var historyStore: ChatHistoryStore { _historyStore }
    private let _historyStore = ChatHistoryStore()

    // MARK: - Dependencies

    /// Weak reference to the camera view-model so we can snapshot the latest
    /// frame at question-send time without creating a retain cycle.
    weak var cameraViewModel: CameraViewModel?

    // MARK: - Private

    private let service = CoachAnalysisService()
    private var currentSession = ChatSession()

    /// The last set of frames successfully sent to the model. Retained so that
    /// follow-up questions reuse the same footage without needing the camera to
    /// be actively streaming. Cleared when `clearHistory()` is called.
    @ObservationIgnored private var lastSentFrames: [UIImage] = []

    /// Pre-encoded Base64 strings matching `lastSentFrames`, cached so that
    /// both the warm request and real requests use byte-identical data — which
    /// is what triggers Ollama's KV-cache hit.
    @ObservationIgnored private var lastSentBase64Frames: [String] = []

    @ObservationIgnored private var analysisTask: Task<Void, Never>?

    /// Monotonically increasing counter — incremented on every send() call.
    /// Each Task captures its own generation value; if the counter has moved
    /// on by the time a Task tries to write results, it silently discards them.
    /// This prevents duplicate responses when send() is called twice before the
    /// first Task has set isAnalysing = true (e.g. during sheet transitions).
    @ObservationIgnored private var sendGeneration: Int = 0

    /// Background cache-warming task started when the user confirms frames.
    /// Runs a minimal prompt (num_predict=1) so the server processes the images
    /// and stores their KV state before the user types their real question.
    @ObservationIgnored private var cacheWarmTask: Task<Void, Never>?
    /// Set to true when warmCache completes successfully — used to show
    /// a faster placeholder text since the first token should arrive quickly.
    @ObservationIgnored private var cacheIsWarm: Bool = false

    // MARK: - Init

    init(cameraViewModel: CameraViewModel? = nil) {
        self.cameraViewModel = cameraViewModel
        // Probe the server immediately on init so the UI shows status right away.
        Task { await checkServerAvailability() }
    }

    /// Convenience initialiser for SwiftUI previews and tests.
    /// Skips the server probe and pre-populates the message history.
    init(previewMessages: [ChatMessage]) {
        self.messages = previewMessages
        self.serverAvailability = .available
    }

    // MARK: - Server probe

    func checkServerAvailability() async {
        serverAvailability = .checking
        await refreshSSID()
        let reachable = await CoachAnalysisService.checkAvailability()
        serverAvailability = reachable ? .available : .unavailable
    }

    /// Refreshes the network status label shown under the globe icon.
    /// Uses a router TCP probe rather than NEHotspotNetwork (which requires
    /// the Access WiFi Information entitlement and spams the console without it).
    /// Sets currentSSID to a descriptive string the view can display directly.
    func refreshSSID() async {
        let onHomeLAN = await CoachAnalysisService.probeRouterReachable()
        currentSSID = onHomeLAN ? "Home Wi-Fi ✓" : "Not on home Wi-Fi"
    }

    // MARK: - Frame injection + cache warming

    /// Called when the chat sheet opens for a new session.
    /// Shows a welcome message and ensures the model is loaded.
    func prepareNewSession() {
        guard messages.isEmpty else { return }
        messages.append(ChatMessage(
            role: .coach,
            text: "👋 Hi! I'm your AI sports coach. Ask me any questions regarding the recorded play.\n\n📶 Wait for the Wi-Fi icon (top right) to show a green ✓ before sending your first question.",
            isStreaming: false
        ))
    }

    /// Called by FramePreviewSheet when the user approves the captured frames.
    /// Encodes the frames once, caches the bytes, then fires a background
    /// cache-warm request so the server is ready before the first question.
    func setFrames(_ frames: [UIImage]) {
        // Encode once — both warm and real requests MUST use the same bytes.
        let base64 = CoachAnalysisService.encodeFramesToBase64(frames)
        lastSentFrames = frames
        lastSentBase64Frames = base64
        logger.info("[setFrames] Pre-loaded \(frames.count) frame(s) — starting cache warm")
        startCacheWarm(base64Frames: base64)
    }

    /// Fires a minimal background request (num_predict=1, stream=false) so the
    /// server processes the images and caches the KV state. The response is
    /// silently discarded. When the real question arrives, Ollama detects the
    /// matching KV prefix (f_sim ≈ 0.998) and skips image re-encoding, cutting
    /// first-question latency from ~30s to ~3s.
    private func startCacheWarm(base64Frames: [String]) {
        cacheWarmTask?.cancel()
        cacheIsWarm = false
        cacheWarmTask = Task {
            await service.warmCache(base64Frames: base64Frames)
            // warmCache returns after success or giving up — check if it
            // actually succeeded by seeing if the task wasn't cancelled.
            if !Task.isCancelled {
                cacheIsWarm = true
            }
        }
    }

    // MARK: - Public API

    /// Sends a coaching question. Uses pre-confirmed frames if available,
    /// otherwise falls back to the live frame buffer.
    func send(question: String) {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        logger.info("[send] Called with question='\(trimmed)'")

        guard !trimmed.isEmpty else {
            logger.warning("[send] Skipped — question is empty")
            return
        }
        guard !isAnalysing else {
            logger.warning("[send] Skipped — already analysing")
            return
        }

        // Determine which frames and base64 strings to use.
        // Priority: pre-confirmed frames from FramePreviewSheet → live buffer fallback.
        let frames: [UIImage]
        let base64Frames: [String]?

        if !lastSentBase64Frames.isEmpty {
            // Reuse exact bytes cached at setFrames() time — guarantees cache hit.
            frames = lastSentFrames
            base64Frames = lastSentBase64Frames
            logger.info("[send] Using \(self.lastSentFrames.count) pre-confirmed frame(s) (cache hit likely)")
        } else {
            // Fall back to live buffer (e.g. user sent question without stopping recording).
            let skipFrames = Int(OllamaConfig.frameLookbackSkipSeconds / FrameBuffer.sampleInterval)
            let freshFrames = cameraViewModel?.frameBuffer.snapshot(droppingLast: skipFrames) ?? []
            logger.info("[send] Frame buffer count: \(freshFrames.count) (dropped last \(skipFrames) frame(s))")
            frames = freshFrames
            base64Frames = nil  // Will be encoded fresh inside analyse()
            if !freshFrames.isEmpty {
                lastSentFrames = freshFrames
            }
        }

        if frames.isEmpty && (base64Frames ?? []).isEmpty {
            logger.warning("[send] ⚠️ No frames available")
            messages.append(ChatMessage(role: .user, text: trimmed))
            messages.append(ChatMessage(
                role: .coach,
                text: "⚠️ No video frames captured yet. Stop recording first, or make sure the camera stream has been running for a few seconds.",
                isStreaming: false
            ))
            return
        }

        // Append the user's message immediately for responsive feel.
        messages.append(ChatMessage(role: .user, text: trimmed))

        // Reserve a coach bubble that will be filled token-by-token.
        // If the warm cache succeeded the first token arrives in ~3s.
        // If it didn't (cold start), image encoding takes ~28s — warn the user.
        let placeholderText = cacheIsWarm
            ? "⏳ Analysing footage…"
            : "⏳ Analysing footage… (first query may take ~30s while the AI processes your frames)"
        var coachMessage = ChatMessage(role: .coach, text: placeholderText, isStreaming: true)
        messages.append(coachMessage)
        let coachId = coachMessage.id

        isAnalysing = true
        sendGeneration &+= 1
        let myGeneration = sendGeneration
        logger.info("[send] Starting analysis task (coachMessageId=\(coachId), generation=\(myGeneration))")

        // Cancel any in-flight warm request unconditionally before firing the
        // real request. Two cases:
        //  • Warm already finished → cancel() on a completed Task is a no-op,
        //    cache is hot, real request gets f_sim ≈ 0.997.
        //  • Warm still running   → Swift cancellation propagates into the
        //    URLSession task and aborts the TCP connection, freeing the server's
        //    single inference slot. We wait 1s for Ollama to notice the dropped
        //    connection and mark the slot idle before firing the real request.
        let warmWasRunning: Bool
        if let warm = cacheWarmTask, !warm.isCancelled {
            warm.cancel()
            cacheWarmTask = nil
            warmWasRunning = true
        } else {
            warmWasRunning = false
        }

        analysisTask = Task {
            // If a newer send() was called while we were suspended (e.g. during
            // the 1s warm-drain sleep), discard this task's results silently.
            guard sendGeneration == myGeneration else {
                logger.warning("[send] generation=\(myGeneration) superseded — discarding")
                return
            }

            if warmWasRunning {
                // Wait for the OS to expire its cached nw_endpoint failure
                // for 192.168.x.x:11434. The warm's cancelled connection
                // leaves an "already failing" entry in the process-level
                // endpoint table that persists across URLSession instances.
                // Empirically 3s is enough for it to clear.
                logger.info("[send] 🛑 Cancelled in-flight warm — waiting 3s for endpoint failure cache to clear")
                try? await Task.sleep(for: .seconds(3))
                // Check both cancellation (clearHistory/cancelAnalysis) and
                // generation (a newer send() fired during the sleep).
                // try? on Task.sleep swallows CancellationError so we must
                // check isCancelled explicitly here.
                guard !Task.isCancelled, sendGeneration == myGeneration else {
                    logger.info("[send] generation=\(myGeneration) cancelled/superseded during sleep — discarding")
                    return
                }
                // Rebuild the analysis session so the real request opens a
                // completely fresh connection unaffected by the warm's failures.
                await CoachAnalysisService.rebuildAnalysisSession()
                logger.info("[send] ▶ Proceeding with analysis (fresh session)")
            } else {
                guard !Task.isCancelled, sendGeneration == myGeneration else { return }
                logger.info("[send] ✅ Warm already complete — cache hit expected")
            }

            let stream = service.analyse(frames: frames, base64Frames: base64Frames, question: trimmed)
            do {
                var yieldCount = 0
                for try await snapshot in stream {
                    yieldCount += 1
                    if yieldCount == 1 {
                        logger.info("[send] First yield received from stream (generation=\(myGeneration))")
                    }
                    guard sendGeneration == myGeneration else { break }
                    if let idx = messages.firstIndex(where: { $0.id == coachId }) {
                        messages[idx].text = snapshot
                    }
                }
                // Only finalise if we're still the current generation.
                guard sendGeneration == myGeneration else { return }
                if let idx = messages.firstIndex(where: { $0.id == coachId }) {
                    messages[idx].isStreaming = false
                }
                currentSession.messages = messages
                _historyStore.save(currentSession)
                logger.info("[send] ✅ Analysis complete (\(yieldCount) yield(s))")
            } catch let error as CoachAnalysisError {
                guard sendGeneration == myGeneration else { return }
                logger.error("[send] ❌ CoachAnalysisError: \(error.localizedDescription)")
                removeStreamingBubble(id: coachId)
                if case .httpError = error {
                    await checkServerAvailability()
                }
                showError(error.localizedDescription)
            } catch {
                guard sendGeneration == myGeneration else { return }
                logger.error("[send] ❌ Unknown error: \(error.localizedDescription)")
                handleUnknownError(error, coachMessageId: coachId)
            }
            if sendGeneration == myGeneration { isAnalysing = false }
        }
    }

    /// Cancels any in-flight analysis and removes the incomplete coach bubble.
    func cancelAnalysis() {
        sendGeneration &+= 1   // invalidates any task that checks this after a suspension
        analysisTask?.cancel()
        analysisTask = nil
        isAnalysing = false
        messages.removeAll { $0.role == .coach && $0.isStreaming }
    }

    /// Clears the entire conversation history and starts a fresh session.
    func clearHistory() {
        cacheWarmTask?.cancel()
        cacheWarmTask = nil
        cancelAnalysis()   // also increments sendGeneration
        if !messages.isEmpty {
            currentSession.messages = messages
            _historyStore.save(currentSession)
        }
        currentSession = ChatSession()
        lastSentFrames = []
        lastSentBase64Frames = []
        cacheIsWarm = false
        messages.removeAll()
    }

    func dismissError() {
        showError = false
        errorMessage = ""
    }

    // MARK: - Error handling

    private func handleUnknownError(_ error: Error, coachMessageId: UUID) {
        removeStreamingBubble(id: coachMessageId)
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorNotConnectedToInternet {
            showError("Make sure your iPhone is connected to the same Wi-Fi network as your computer. The coaching server is only reachable over Wi-Fi.")
        } else {
            showError("Something went wrong: \(error.localizedDescription)")
        }
    }

    private func removeStreamingBubble(id: UUID) {
        messages.removeAll { $0.id == id }
    }

    private func showError(_ message: String) {
        errorMessage = message
        showError = true
    }
}
