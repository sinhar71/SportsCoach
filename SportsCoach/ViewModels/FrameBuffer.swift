/*
 * SportsCoach – FrameBuffer.swift
 *
 * A fixed-capacity rolling buffer of UIImages sampled from the live glasses
 * camera stream. The buffer is filled by CameraViewModel on a configurable
 * interval and drained by CoachAnalysisService when the user sends a question.
 *
 * Design
 * ───────
 * • A new frame is accepted only if at least `sampleInterval` seconds have
 *   elapsed since the last accepted frame. At 24 fps input and a 2-second
 *   interval, that means ~1 frame accepted per 48 frames delivered — negligible
 *   CPU overhead.
 * • The buffer is capped at `capacity` frames (default 8). When full, the
 *   oldest frame is evicted so the buffer always holds the most recent window.
 * • Thread-safe via an OSAllocatedUnfairLock so it can be written from the
 *   videoFramePublisher callback (off main actor) and read from the chat send
 *   path (main actor).
 * • `snapshot()` returns a copy of the current frames array so the caller holds
 *   a stable set of images even if new frames arrive during encoding.
 */

import Foundation
import UIKit
import os

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "SportsCoach", category: "FrameBuffer")

final class FrameBuffer: Sendable {

    // MARK: - Configuration

    /// How many seconds must elapse between accepted frames.
    /// 2.0 → 1 frame per 2 s → 8 frames covers a 16-second window.
    static let sampleInterval: TimeInterval = 2.0

    /// Maximum number of frames retained. Oldest are evicted when full.
    static let capacity: Int = 8

    // MARK: - State

    private struct State {
        var frames: [UIImage] = []
        var lastSampleDate: Date = .distantPast
    }

    private let lock = OSAllocatedUnfairLock(uncheckedState: State())

    // MARK: - Init

    init() {}

    // MARK: - Public API

    /// Offer a new frame. Accepted only if `sampleInterval` has elapsed since
    /// the last accepted frame. Thread-safe; call from any thread.
    func offer(_ image: UIImage) {
        lock.withLockUnchecked { state in
            let now = Date()
            guard now.timeIntervalSince(state.lastSampleDate) >= Self.sampleInterval else {
                return
            }
            state.lastSampleDate = now
            // Log frame dimensions on the first accepted frame.
            if state.frames.isEmpty {
                let w = Int(image.size.width  * image.scale)
                let h = Int(image.size.height * image.scale)
                let bytesPerFrame = w * h * 4   // 32BGRA = 4 bytes/pixel
                let mbPerSec = Double(bytesPerFrame * 24) / 1_000_000
                print("[FrameBuffer] 📐 Stream resolution: \(w)×\(h)px | \(bytesPerFrame / 1024)KB/frame (raw 32BGRA) | ~\(String(format: "%.1f", mbPerSec))MB/s at 24fps")
                logger.info("[FrameBuffer] 📐 Stream resolution: \(w)×\(h)px | \(bytesPerFrame / 1024)KB/frame (raw 32BGRA) | ~\(String(format: "%.1f", mbPerSec))MB/s at 24fps")
            }
            state.frames.append(image)
            if state.frames.count > Self.capacity {
                state.frames.removeFirst()
            }
        }
    }

    /// Returns a stable snapshot of the current frame window (oldest → newest).
    /// Thread-safe; call from any thread.
    func snapshot() -> [UIImage] {
        lock.withLockUnchecked { $0.frames }
    }

    /// Returns a snapshot with the most recent `count` frames dropped.
    /// Use this to skip frames captured while the user looked down at their
    /// phone to type a question. Thread-safe; call from any thread.
    func snapshot(droppingLast count: Int) -> [UIImage] {
        lock.withLockUnchecked {
            let frames = $0.frames
            guard count > 0, count < frames.count else { return frames }
            return Array(frames.dropLast(count))
        }
    }

    /// Clears all buffered frames. Call when streaming stops.
    func clear() {
        lock.withLockUnchecked { $0.frames.removeAll() }
    }

    /// Number of frames currently buffered.
    var count: Int {
        lock.withLockUnchecked { $0.frames.count }
    }
}
