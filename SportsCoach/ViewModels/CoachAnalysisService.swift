/*
 * SportsCoach – CoachAnalysisService.swift
 *
 * Sends a window of frames from the glasses camera + a coaching question to
 * qwen2.5vl:7b running locally on mac2 via Ollama, and streams the response.
 *
 * Current setup
 * ─────────────
 * • Model:   qwen2.5vl-8k (qwen2.5vl:7b with num_ctx 8192)
 * • Server:  mac2 — 16 GB RAM, 100% GPU (Apple Silicon unified memory)
 * • Host:    http://192.168.1.139:11434
 *
 * Why qwen2.5vl?
 * ──────────────
 * It is the only locally-runnable open model with first-class support for
 * multiple images in a single prompt and explicit temporal/motion reasoning.
 * It was trained on video understanding tasks by treating ordered frame
 * sequences as a proxy for video — exactly what we do here.
 *
 * Frame sampling strategy
 * ────────────────────────
 * FrameBuffer retains the last 8 frames sampled at 2-second intervals.
 * At question-send time the 4 frames ending 8 seconds before send are
 * selected — skipping the most recent frames captured while the user
 * looked down at their phone to type the question.
 *
 * Timeline:
 *   oldest ←  f1  f2  f3  f4  f5  f6  f7  f8  → newest (send time)
 *                         ↑_____________↑
 *                     skip these (user typing)
 *             ↑_______↑
 *         send these 4 (athlete in action)
 *
 * Token budget per request (observed from server logs):
 *   1,032 tokens/frame × 4 frames = ~4,128 image tokens
 *   + ~200 text tokens (system prompt + question)
 *   = ~4,300 total — fits within the 8,192 context window.
 *
 * mac2 setup (one-time)
 * ──────────────────────
 *  1. brew install ollama
 *  2. ollama pull qwen2.5vl:7b
 *  3. echo 'FROM qwen2.5vl:7b'        >  ~/Modelfile
 *     echo 'PARAMETER num_ctx 8192'   >> ~/Modelfile
 *     ollama create qwen2.5vl-8k -f ~/Modelfile
 *  4. OLLAMA_NUM_GPU=999 OLLAMA_HOST=0.0.0.0 ollama serve
 *
 * Privacy
 * ────────
 * Frames and questions leave the iPhone but never leave your local network.
 */

import Foundation
import UIKit
import Network
import Darwin    // getifaddrs, IFF_UP, IFF_RUNNING, IFF_LOOPBACK
import os

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "SportsCoach", category: "CoachAnalysis")

// MARK: - Configuration

enum OllamaConfig {
    /// UserDefaults key for the persisted host string.
    static let hostDefaultsKey = "ollama_host_url"

    /// Fallback used only when the user has never saved a value.
    /// Updated to mac2 — 16 GB RAM, running qwen2.5vl at 100% GPU.
    /// Find mac2's IP with: System Settings → Wi-Fi → Details → IP Address
    static let defaultHostString = "http://192.168.1.139:11435"

    /// Live host URL — reads from UserDefaults so the user can change it
    /// in-app without a rebuild. Falls back to `defaultHostString`.
    /// Migrates the old port-11434 default to 11435 automatically.
    static var hostURL: URL {
        let stored = UserDefaults.standard.string(forKey: hostDefaultsKey) ?? ""
        // Migrate old default port if the user never customised the URL.
        if stored == "http://192.168.1.139:11434" || stored.isEmpty {
            return URL(string: defaultHostString)!
        }
        return URL(string: stored) ?? URL(string: defaultHostString)!
    }

    /// Ollama model tag. Must be a multimodal (vision) model.
    ///
    /// Current model: qwen2.5vl-coach — qwen2.5vl:7b with num_ctx 8192,
    /// running on mac2 (16 GB RAM, 100% GPU).
    ///
    /// qwen2.5vl uses dynamic resolution tiling with an internal detail pass
    /// + thumbnail pass. Token counts are NOT predictable from pixel dimensions
    /// alone — they depend on aspect ratio and internal upscaling.
    ///
    /// Observed directly from server logs (256 px max, 16:9 widescreen input):
    ///   decoding image batch 1/3, n_tokens_batch = 512
    ///   decoding image batch 2/3, n_tokens_batch = 512
    ///   decoding image batch 3/3, n_tokens_batch = 8
    ///   → 512 + 512 + 8 = 1,032 tokens per frame
    ///
    /// This is why we hit the 4,096 context limit despite estimating ~256
    /// tokens/frame — and why the context window was raised to 8,192.
    ///   3 frames → 3,238 tokens total at 151 tokens/s prefill ✅
    ///   4 frames → ~4,300 tokens — fits 8,192, overflows default 4,096.
    ///
    /// Modelfile (run once on mac2):
    ///   echo 'FROM qwen2.5vl:7b' > ~/Modelfile
    ///   echo 'PARAMETER num_ctx 8192' >> ~/Modelfile
    ///   ollama create qwen2.5vl-8k -f ~/Modelfile
    ///   OLLAMA_NUM_GPU=999 OLLAMA_HOST=0.0.0.0 ollama serve
    static let model = "qwen2.5vl-8k"

    /// JPEG compression quality for each transmitted frame.
    /// 0.4 is sufficient for motion/posture analysis and reduces payload size.
    static let imageJPEGQuality: CGFloat = 0.4

    /// Maximum pixel dimension before JPEG compression.
    /// Smaller = fewer tokens per frame (see token budget in file header).
    /// 256 px is sufficient for technique analysis (gait, posture, swing arc).
    /// Raise to 512 only if fine detail is needed (e.g. grip, foot placement),
    /// but be aware this will roughly double the token count per frame.
    static let maxImageDimension: CGFloat = 256

    /// Maximum number of frames to send per request.
    /// 4 frames × 2 s = 8-second activity window.
    /// Token budget: ~1,032 tokens/frame × 4 frames = ~4,128 image tokens
    /// + ~200 text tokens = ~4,300 total — fits within the 8,192 context window.
    static let maxFramesPerRequest: Int = 4

    /// How many seconds before question-send time to look back when selecting
    /// frames. Skips the most recent frames captured while the user looked down
    /// at their phone to type the question.
    /// At 2 s/frame, 8 s = 4 frames skipped from the end of the buffer.
    static let frameLookbackSkipSeconds: TimeInterval = 8

    /// Request timeout. At 100% GPU on mac2, qwen2.5vl processes 4 frames
    /// at 256 px and generates 80 tokens in roughly 10–15 s total. 120 s gives
    /// ample headroom for cold-start model loading on the first request.
    static let timeoutSeconds: TimeInterval = 120
}

// MARK: - Ollama request / response types

/// Chat-style request — required by qwen2.5vl and all modern Ollama vision models.
private struct OllamaChatRequest: Encodable {
    let model: String
    let messages: [OllamaMessage]
    let stream: Bool
    let options: Options

    struct Options: Encodable {
        /// Hard cap on generated tokens.
        /// The system prompt asks for 3 bullets under 60 words ≈ ~80 tokens.
        /// With CPU/GPU split offloading, generation runs at ~3 t/s so every
        /// extra token costs ~330 ms. Keep this tight.
        /// At 100% GPU this rises to ~20 t/s — 80 tokens ≈ 4 s.
        let num_predict: Int
    }

    struct OllamaMessage: Encodable {
        let role: String
        let content: String
        let images: [String]?
    }
}

private struct OllamaWarmRequest: Encodable {
    let model: String
    let messages: [OllamaChatRequest.OllamaMessage]
    let stream: Bool
    let keep_alive: String
    let options: Options

    struct Options: Encodable {
        let num_predict: Int
    }
}

private struct OllamaChatResponseChunk: Decodable {
    struct Message: Decodable {
        let content: String
    }
    let message: Message?
    let done: Bool
    let error: String?   // Ollama surfaces errors inline in the stream
}

// MARK: - Service

/// Streams coaching feedback from a multimodal SLM (qwen2.5vl) on mac2.
final class CoachAnalysisService: @unchecked Sendable {

    /// Actor that owns the URLSession used for real analysis requests,
    /// satisfying Swift strict-concurrency requirements for the mutable session.
    private actor AnalysisSessionActor {
        private var session: URLSession = AnalysisSessionActor.makeSession()

        func currentSession() -> URLSession { session }

        func invalidateAndRebuild() {
            session.finishTasksAndInvalidate()
            session = AnalysisSessionActor.makeSession()
            logger.info("[session] URLSession rebuilt")
        }

        private static func makeSession() -> URLSession {
            let config = URLSessionConfiguration.default
            config.allowsCellularAccess = false
            config.allowsExpensiveNetworkAccess = false
            config.allowsConstrainedNetworkAccess = false
            config.waitsForConnectivity = true
            config.timeoutIntervalForRequest = OllamaConfig.timeoutSeconds
            config.timeoutIntervalForResource = OllamaConfig.timeoutSeconds + 120
            config.httpShouldUsePipelining = false
            return URLSession(configuration: config)
        }
    }

    private static let sessionActor = AnalysisSessionActor()

    /// Rebuilds the URLSession used for analysis requests, clearing any
    /// cached endpoint failures left by cancelled warm requests.
    static func rebuildAnalysisSession() async {
        await sessionActor.invalidateAndRebuild()
    }

    // MARK: - Radio contention deadlock breaker
    //
    // While the glasses stream video over Wi-Fi Direct, their P2P radio
    // activity causes the kernel to mark TCP connections to other LAN hosts
    // as failing (ENETUNREACH / nw_endpoint_flow_failed "already failing").
    // A successful TCP connection to ANY reachable local host resets this
    // kernel state for the en0 interface. We use the router (192.168.1.1:80)
    // as a lightweight always-available probe target — it doesn't matter if
    // HTTP returns an error, only that the TCP handshake completes.

    /// Attempts to open a TCP connection to the router on en0.
    /// A successful handshake resets the kernel's failed-endpoint cache for
    /// the en0 interface, unblocking subsequent connections to mac2.
    /// Fires up to `attempts` times with `interval` seconds between tries.
    static func breakRadioDeadlock(
        routerIP: String = "192.168.1.1",
        attempts: Int = 5,
        interval: TimeInterval = 0.5
    ) async {
        logger.info("[deadlock] 🔧 Firing router TCP probes to reset kernel endpoint cache")
        guard let ifName = infrastructureWiFiInterfaceName() else {
            logger.warning("[deadlock] ⚠️ No infrastructure Wi-Fi interface found")
            return
        }

        // Get the NWInterface for en0.
        let ifaceQueue = DispatchQueue(label: "com.sportscoach.deadlock.iface")
        let iface: NWInterface? = await withCheckedContinuation {
            (cont: CheckedContinuation<NWInterface?, Never>) in
            final class Once: @unchecked Sendable {
                private var done = false; private let q: DispatchQueue
                init(_ q: DispatchQueue) { self.q = q }
                func go(_ c: CheckedContinuation<NWInterface?, Never>,
                        m: NWPathMonitor, v: NWInterface?) {
                    q.async { [self] in guard !done else { return }; done = true; m.cancel(); c.resume(returning: v) }
                }
            }
            let once = Once(ifaceQueue)
            let mon = NWPathMonitor(requiredInterfaceType: .wifi)
            mon.pathUpdateHandler = { path in
                once.go(cont, m: mon, v: path.availableInterfaces.first { $0.name == ifName })
            }
            mon.start(queue: ifaceQueue)
            ifaceQueue.asyncAfter(deadline: .now() + 2) { once.go(cont, m: mon, v: nil) }
        }

        guard let iface else {
            logger.warning("[deadlock] ⚠️ Could not resolve NWInterface for \(ifName)")
            return
        }

        for attempt in 1...attempts {
            guard !Task.isCancelled else { return }

            let params = NWParameters.tcp
            params.requiredInterface = iface
            let conn = NWConnection(
                host: NWEndpoint.Host(routerIP),
                port: 80,
                using: params
            )
            let probeQueue = DispatchQueue(label: "com.sportscoach.deadlock.probe.\(attempt)")

            let success = await withCheckedContinuation {
                (cont: CheckedContinuation<Bool, Never>) in
                final class OnceProbe: @unchecked Sendable {
                    private var done = false; private let q: DispatchQueue
                    init(_ q: DispatchQueue) { self.q = q }
                    func go(_ c: CheckedContinuation<Bool, Never>,
                            conn: NWConnection, result: Bool) {
                        q.async { [self] in guard !done else { return }; done = true; conn.cancel(); c.resume(returning: result) }
                    }
                }
                let once = OnceProbe(probeQueue)
                conn.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        logger.info("[deadlock] ✅ Router probe \(attempt) succeeded — kernel cache should be reset")
                        once.go(cont, conn: conn, result: true)
                    case .failed:
                        logger.warning("[deadlock] ⚠️ Router probe \(attempt) failed")
                        once.go(cont, conn: conn, result: false)
                    case .cancelled:
                        once.go(cont, conn: conn, result: false)
                    default: break
                    }
                }
                conn.start(queue: probeQueue)
                // Timeout each probe after 1s.
                probeQueue.asyncAfter(deadline: .now() + 1) {
                    once.go(cont, conn: conn, result: false)
                }
            }

            if success { return }   // One success is enough to reset the cache.
            if attempt < attempts {
                try? await Task.sleep(for: .seconds(interval))
            }
        }
        logger.warning("[deadlock] ⚠️ All router probes failed — radio contention may be severe")
    }

    // MARK: - Interface-forced HTTP POST via NWConnection
    //
    // URLSession shares nwsd's endpoint failure cache across all sessions in
    // the process. When the glasses Wi-Fi Direct interface is active, nwsd
    // marks 192.168.1.139:11434 as "already failing" and blocks ALL URLSession
    // requests to that endpoint — even from fresh sessions — until the P2P
    // interface goes away.
    //
    // NWConnection with NWParameters.requiredInterface bypasses nwsd's shared
    // endpoint failure cache and opens a TCP connection directly on the named
    // interface (en0), ignoring any cached failure state for that endpoint.
    // This is the only supported API that pins a connection to a specific
    // network interface on iOS.

    /// Returns the name of the first active 802.11 infrastructure interface
    /// (e.g. "en0") — skipping P2P, AWDL, loopback, and inactive interfaces.
    static func infrastructureWiFiInterfaceName() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var ptr = first
        while true {
            let flags = Int32(ptr.pointee.ifa_flags)
            let name  = String(cString: ptr.pointee.ifa_name)
            let isUp      = (flags & IFF_UP)      != 0
            let isRunning = (flags & IFF_RUNNING)  != 0
            let isLoop    = (flags & IFF_LOOPBACK) != 0
            let isWiFi    = name.hasPrefix("en")
            let isP2P     = name.hasPrefix("p2p") || name.hasPrefix("awdl") || name.hasPrefix("llw")
            if isUp && isRunning && !isLoop && isWiFi && !isP2P {
                return name
            }
            guard let next = ptr.pointee.ifa_next else { break }
            ptr = next
        }
        return nil
    }

    /// Sends `body` as an HTTP/1.1 POST to `url` over the named network
    /// interface, bypassing URLSession and nwsd's shared endpoint failure
    /// cache. Returns streamed NDJSON content via AsyncThrowingStream.
    static func forcedInterfacePOST(
        url: URL,
        body: Data,
        interface interfaceName: String,
        timeout: TimeInterval
    ) async throws -> AsyncThrowingStream<String, Error> {
        // Obtain the NWInterface object for the named interface from a path
        // monitor — NWInterface has no public name-based initialiser.
        // Use a serial queue to serialise the single-shot resume safely.
        let ifaceQueue = DispatchQueue(label: "com.sportscoach.ifacefinder")
        let iface: NWInterface? = await withCheckedContinuation {
            (continuation: CheckedContinuation<NWInterface?, Never>) in
            final class OnceIface: @unchecked Sendable {
                private var done = false
                private let q: DispatchQueue
                init(_ q: DispatchQueue) { self.q = q }
                func resolve(_ cont: CheckedContinuation<NWInterface?, Never>,
                             monitor: NWPathMonitor, value: NWInterface?) {
                    q.async { [self] in
                        guard !done else { return }
                        done = true
                        monitor.cancel()
                        cont.resume(returning: value)
                    }
                }
            }
            let once = OnceIface(ifaceQueue)
            let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
            monitor.pathUpdateHandler = { path in
                let match = path.availableInterfaces.first { $0.name == interfaceName }
                once.resolve(continuation, monitor: monitor, value: match)
            }
            monitor.start(queue: ifaceQueue)
            // Timeout in case no path update fires.
            ifaceQueue.asyncAfter(deadline: .now() + 3) {
                once.resolve(continuation, monitor: monitor, value: nil)
            }
        }

        guard let iface else {
            logger.warning("[nwconn] ⚠️ Could not find NWInterface for '\(interfaceName)' — falling back to URLSession")
            throw CoachAnalysisError.invalidResponse
        }

        // Build NWParameters pinned to the named interface.
        let params = NWParameters.tcp
        params.requiredInterface = iface
        params.expiredDNSBehavior = .allow
        params.serviceClass = .responsiveData

        let host = NWEndpoint.Host(url.host ?? "")
        let port = NWEndpoint.Port(integerLiteral: UInt16(url.port ?? 80))
        let connection = NWConnection(host: host, port: port, using: params)

        // Build the raw HTTP/1.1 request bytes.
        let path   = url.path.isEmpty ? "/" : url.path
        let header = "POST \(path) HTTP/1.1\r\nHost: \(url.host ?? ""):\(url.port ?? 80)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var requestData = Data(header.utf8)
        requestData.append(body)

        // Serial queue used to serialise the single-shot connection state resume.
        let connQueue = DispatchQueue(label: "com.sportscoach.nwconn")

        // Capture everything needed inside the stream closure as sendable-safe
        // value types or reference types with known thread safety.
        let capturedConnection = connection
        let capturedRequest = requestData
        let capturedIfName = interfaceName

        return AsyncThrowingStream { continuation in
            Task {
                do {
                    // Start the connection and wait for ready/failed.
                    try await withCheckedThrowingContinuation {
                        (cont: CheckedContinuation<Void, Error>) in
                        final class OnceConn: @unchecked Sendable {
                            private var done = false
                            private let q: DispatchQueue
                            init(_ q: DispatchQueue) { self.q = q }
                            func resume(_ cont: CheckedContinuation<Void, Error>,
                                        result: Result<Void, Error>) {
                                q.async { [self] in
                                    guard !done else { return }
                                    done = true
                                    switch result {
                                    case .success: cont.resume()
                                    case .failure(let e): cont.resume(throwing: e)
                                    }
                                }
                            }
                        }
                        let once = OnceConn(connQueue)
                        capturedConnection.stateUpdateHandler = { state in
                            switch state {
                            case .ready:
                                once.resume(cont, result: .success(()))
                            case .failed(let error):
                                once.resume(cont, result: .failure(error))
                            case .cancelled:
                                once.resume(cont, result: .failure(CancellationError()))
                            default:
                                break
                            }
                        }
                        capturedConnection.start(queue: connQueue)
                    }

                    logger.info("[nwconn] ✅ Connected via \(capturedIfName)")

                    // Send the request.
                    try await withCheckedThrowingContinuation {
                        (cont: CheckedContinuation<Void, Error>) in
                        capturedConnection.send(content: capturedRequest,
                                        completion: .contentProcessed { error in
                            if let error { cont.resume(throwing: error) }
                            else { cont.resume() }
                        })
                    }

                    // Read response line by line and yield NDJSON chunks.
                    var buffer = Data()
                    var headersDone = false
                    var accumulated = ""

                    while true {
                        let chunk = try await withCheckedThrowingContinuation {
                            (cont: CheckedContinuation<Data?, Error>) in
                            capturedConnection.receive(minimumIncompleteLength: 1,
                                               maximumLength: 65536) { data, _, isComplete, error in
                                if let error { cont.resume(throwing: error); return }
                                if isComplete && (data == nil || data!.isEmpty) {
                                    cont.resume(returning: nil); return
                                }
                                cont.resume(returning: data)
                            }
                        }

                        guard let chunk else { break }
                        buffer.append(chunk)

                        // Skip HTTP headers and validate status code.
                        if !headersDone {
                            if let range = buffer.range(of: Data("\r\n\r\n".utf8)) {
                                // Extract the status line (first line of headers).
                                let headerSection = buffer[buffer.startIndex..<range.lowerBound]
                                if let headerStr = String(data: headerSection, encoding: .utf8),
                                   let statusLine = headerStr.components(separatedBy: "\r\n").first {
                                    // HTTP/1.1 200 OK  or  HTTP/1.1 500 Internal Server Error
                                    let parts = statusLine.components(separatedBy: " ")
                                    if parts.count >= 2, let code = Int(parts[1]), code != 200 {
                                        logger.error("[nwconn] ❌ HTTP \(code) — retrying via deadlock breaker")
                                        throw CoachAnalysisError.httpError(code)
                                    }
                                }
                                buffer = buffer[range.upperBound...]
                                headersDone = true
                            } else { continue }
                        }

                        // Parse complete NDJSON lines.
                        while let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                            let lineData = buffer[buffer.startIndex...newline]
                            buffer = buffer[buffer.index(after: newline)...]
                            guard let line = String(data: lineData, encoding: .utf8)?
                                    .trimmingCharacters(in: .whitespacesAndNewlines),
                                  !line.isEmpty,
                                  let jsonData = line.data(using: .utf8),
                                  let parsed = try? JSONDecoder().decode(
                                    OllamaChatResponseChunk.self, from: jsonData)
                            else { continue }

                            if let err = parsed.error {
                                throw CoachAnalysisError.ollamaError(err)
                            }
                            if let content = parsed.message?.content, !content.isEmpty {
                                accumulated += content
                                continuation.yield(accumulated)
                            }
                            if parsed.done {
                                capturedConnection.cancel()
                                continuation.finish()
                                return
                            }
                        }
                    }
                    capturedConnection.cancel()
                    continuation.finish()
                } catch {
                    connection.cancel()
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    /// Waits until the iPhone is connected to the home LAN (router reachable).
    /// When the glasses connect, iOS may switch en0 to the glasses' Wi-Fi Direct
    /// network (RB wifi), making 192.168.1.x unreachable even though Wi-Fi shows
    /// as connected. We verify by probing the router — if reachable, we're on
    /// the right network.
    static func waitForHomeNetwork(
        routerIP: String = "192.168.1.1",
        timeout: TimeInterval = 30
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        var attempt = 0
        while Date() < deadline {
            guard !Task.isCancelled else { return }
            attempt += 1
            if await probeRouterReachable(routerIP: routerIP) {
                if attempt > 1 {
                    logger.info("[homeNet] ✅ Home network reachable after \(attempt) attempt(s)")
                }
                return
            }
            logger.info("[homeNet] ⏳ Not on home network yet (attempt \(attempt)) — waiting 1s…")
            try? await Task.sleep(for: .seconds(1))
        }
        logger.warning("[homeNet] ⚠️ Timed out waiting for home network — proceeding anyway")
    }

    /// Returns true if the router responds to a TCP connection on en0.
    /// Public so CoachChatViewModel can use it for network status display.
    static func probeRouterReachable(routerIP: String = "192.168.1.1") async -> Bool {
        guard let ifName = infrastructureWiFiInterfaceName() else { return false }
        let ifaceQueue = DispatchQueue(label: "com.sportscoach.homenet.iface")
        let iface: NWInterface? = await withCheckedContinuation {
            (cont: CheckedContinuation<NWInterface?, Never>) in
            final class Once: @unchecked Sendable {
                private var done = false; private let q: DispatchQueue
                init(_ q: DispatchQueue) { self.q = q }
                func go(_ c: CheckedContinuation<NWInterface?, Never>,
                        m: NWPathMonitor, v: NWInterface?) {
                    q.async { [self] in guard !done else { return }; done = true; m.cancel(); c.resume(returning: v) }
                }
            }
            let once = Once(ifaceQueue)
            let mon = NWPathMonitor(requiredInterfaceType: .wifi)
            mon.pathUpdateHandler = { path in
                once.go(cont, m: mon, v: path.availableInterfaces.first { $0.name == ifName })
            }
            mon.start(queue: ifaceQueue)
            ifaceQueue.asyncAfter(deadline: .now() + 2) { once.go(cont, m: mon, v: nil) }
        }
        guard let iface else { return false }

        let probeQueue = DispatchQueue(label: "com.sportscoach.homenet.probe")
        let params = NWParameters.tcp
        params.requiredInterface = iface
        let conn = NWConnection(host: NWEndpoint.Host(routerIP), port: 80, using: params)
        return await withCheckedContinuation {
            (cont: CheckedContinuation<Bool, Never>) in
            final class OnceProbe: @unchecked Sendable {
                private var done = false; private let q: DispatchQueue
                init(_ q: DispatchQueue) { self.q = q }
                func go(_ c: CheckedContinuation<Bool, Never>, conn: NWConnection, v: Bool) {
                    q.async { [self] in guard !done else { return }; done = true; conn.cancel(); c.resume(returning: v) }
                }
            }
            let once = OnceProbe(probeQueue)
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:     once.go(cont, conn: conn, v: true)
                case .failed:    once.go(cont, conn: conn, v: false)
                case .cancelled: once.go(cont, conn: conn, v: false)
                default: break
                }
            }
            conn.start(queue: probeQueue)
            probeQueue.asyncAfter(deadline: .now() + 2) { once.go(cont, conn: conn, v: false) }
        }
    }

    /// Waits until a Wi-Fi infrastructure path (en0 — home router) is
    /// available to reach the Ollama host, then returns. If the only
    /// satisfied path is via a P2P/AWDL interface (glasses Wi-Fi Direct),
    /// this suspends until the real Wi-Fi path comes up or the timeout fires.
    ///
    /// This prevents `nw_endpoint_flow_failed` errors that occur when iOS
    /// routes the first connection attempt through the glasses interface.
    static func waitForInfrastructureWiFi(timeout: TimeInterval = 10) async {
        // NWPathMonitor with .wifi required gives us paths that use 802.11
        // infrastructure mode — it does NOT match P2P or AWDL interfaces.
        let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
        // All monitor callbacks and the timeout fire on this serial queue,
        // so access to `continuation` is naturally serialised — no locks needed.
        let queue = DispatchQueue(label: "com.sportscoach.pathmonitor")

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            // Wrap in a class so we can share the "already resumed" flag safely
            // across the two closures without Swift complaining about captured vars.
            final class ResumeOnce: @unchecked Sendable {
                private var resumed = false
                private let queue: DispatchQueue
                init(queue: DispatchQueue) { self.queue = queue }

                func resume(_ continuation: CheckedContinuation<Void, Never>,
                            monitor: NWPathMonitor,
                            reason: String) {
                    queue.async { [self] in
                        guard !self.resumed else { return }
                        self.resumed = true
                        monitor.cancel()
                        logger.info("[pathMonitor] \(reason)")
                        continuation.resume()
                    }
                }
            }

            let once = ResumeOnce(queue: queue)

            monitor.pathUpdateHandler = { path in
                guard path.status == .satisfied,
                      path.usesInterfaceType(.wifi) else { return }
                // NWPathMonitor(.wifi) excludes P2P, but double-check that at
                // least one interface is infrastructure Wi-Fi (type == .wifi),
                // not .other (AWDL / Wi-Fi Direct).
                let hasInfraWiFi = path.availableInterfaces.contains { $0.type == .wifi }
                guard hasInfraWiFi else { return }
                once.resume(continuation, monitor: monitor,
                            reason: "✅ Infrastructure Wi-Fi path available — proceeding")
            }
            monitor.start(queue: queue)

            // Timeout fallback — don't block forever if Wi-Fi is flaky.
            queue.asyncAfter(deadline: .now() + timeout) {
                once.resume(continuation, monitor: monitor,
                            reason: "⚠️ Timed out waiting for infrastructure Wi-Fi — proceeding anyway")
            }
        }
    }

    /// Separate URLSession used exclusively for ping and cache-warm requests.
    /// Created fresh each time via makeWarmSession() so that a cancelled or
    /// failed warm can never leave stale nw_connection handles that contaminate
    /// subsequent requests. Each call returns a new session backed by a new
    /// TCP connection pool — call finishTasksAndInvalidate() when done.
    private static func makeWarmSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.allowsCellularAccess = false
        config.allowsExpensiveNetworkAccess = false
        config.allowsConstrainedNetworkAccess = false
        config.waitsForConnectivity = false   // fail fast, let warmCache retry
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config)
    }

    // MARK: - Availability probe

    static func checkAvailability() async -> Bool {
        let url = OllamaConfig.hostURL.appendingPathComponent("api/tags")
        logger.info("[Availability] Probing \(url.absoluteString)")
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.httpMethod = "HEAD"
        let session = makeWarmSession()
        defer { session.finishTasksAndInvalidate() }
        let reachable = (try? await session.data(for: request)) != nil
        logger.info("[Availability] Result: \(reachable ? "✅ reachable" : "❌ unreachable")")
        return reachable
    }

    static func encodeFramesToBase64(_ images: [UIImage]) -> [String] {
        encodeFrames(images)
    }

    /// Sends a minimal text-only request to load the model into VRAM as early
    /// as possible — fired as soon as the server is confirmed reachable, before
    /// the user starts recording. By the time they approve frames, the model
    /// is already loaded and the cache warm completes much faster.
    func pingModelLoad() async {
        logger.info("[pingModelLoad] 🏓 Pinging model to trigger load into VRAM")
        let body = OllamaWarmRequest(
            model: OllamaConfig.model,
            messages: [
                .init(role: "user", content: "Hi", images: nil)
            ],
            stream: false,
            keep_alive: "24h",
            options: .init(num_predict: 1)
        )
        let targetURL = OllamaConfig.hostURL.appendingPathComponent("api/chat")
        var request = URLRequest(url: targetURL, timeoutInterval: OllamaConfig.timeoutSeconds)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let encoded = try? JSONEncoder().encode(body) else { return }
        request.httpBody = encoded
        // Fresh session per request — ping connections must never bleed into
        // the wifiSession pool used by analyse().
        let session = Self.makeWarmSession()
        defer { session.finishTasksAndInvalidate() }
        if let (_, response) = try? await session.data(for: request),
           let http = response as? HTTPURLResponse {
            logger.info("[pingModelLoad] \(http.statusCode == 200 ? "✅ Model loaded into VRAM" : "⚠️ Ping returned HTTP \(http.statusCode)")")
        }
    }

    func warmCache(base64Frames: [String]) async {
        guard !base64Frames.isEmpty else { return }

        // Wait 5s before the first attempt. The glasses Wi-Fi Direct connection
        // establishes itself right as the app starts streaming, and during that
        // window (~3-5s) the iPhone's Wi-Fi stack is briefly disrupted, causing
        // every connection to 192.168.1.139:11434 to fail with -1004. Waiting
        // until the glasses connection has stabilised gives the first attempt a
        // clean shot at the server rather than poisoning nwsd's endpoint cache.
        try? await Task.sleep(for: .seconds(5))
        guard !Task.isCancelled else { return }

        logger.info("[warmCache] 🔥 Warming cache (\(base64Frames.count) frame(s))")

        // The warm prompt MUST use the exact same user-content structure as the
        // real analyse() request so the image tokens sit at the same token offset
        // in both sequences. Ollama's KV-cache reuse is LCP-based: if the text
        // preamble before the images differs by even one token, f_sim drops and
        // the server re-encodes the images from scratch (expensive, ~30s).
        //
        // buildPrompt() emits:
        //   "<N> frames … each captured <K> seconds apart …\n\nCoaching question: <Q>"
        //
        // We use a fixed placeholder question so the token prefix up to and
        // including the image embeddings is byte-identical to the real request.
        let warmUserContent = Self.buildPrompt(
            frameCount: base64Frames.count,
            intervalSeconds: FrameBuffer.sampleInterval,
            question: "analyse technique"   // placeholder — text after images doesn't affect cache
        )
        let body = OllamaWarmRequest(
            model: OllamaConfig.model,
            messages: [
                .init(role: "system", content: Self.coachSystemPrompt, images: nil),
                .init(role: "user", content: warmUserContent, images: base64Frames)
            ],
            stream: false,
            keep_alive: "24h",
            options: .init(num_predict: 1)
        )
        let targetURL = OllamaConfig.hostURL.appendingPathComponent("api/chat")
        // Warm requests are speculative — use a short timeout so a network
        // hiccup fails fast and retries, rather than holding the server slot
        // for the full 120s OllamaConfig.timeoutSeconds.
        var request = URLRequest(url: targetURL, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let encoded = try? JSONEncoder().encode(body) else { return }
        request.httpBody = encoded

        // Retry up to 3 times — on a cold start Ollama returns 400 while the
        // model is loading (~15s). A fresh URLSession per attempt ensures no
        // stale nw_connection handles carry over between retries.
        // Exponential backoff (5s, 10s) gives nwsd time to clear its endpoint
        // failure cache between attempts — hammering the same endpoint on short
        // retries extends the cooldown rather than clearing it.
        let retryDelays: [TimeInterval] = [5, 10]
        for attempt in 1...3 {
            guard !Task.isCancelled else {
                logger.info("[warmCache] 🛑 Cancelled before attempt \(attempt) — freeing server slot")
                return
            }
            // Gate on home network before firing — if the iPhone switched to
            // the glasses' RB wifi, 192.168.1.x is unreachable until it
            // reconnects to SINHA-5G.
            await Self.waitForHomeNetwork(timeout: 5)
            guard !Task.isCancelled else { return }
            let session = Self.makeWarmSession()
            do {
                let (_, response) = try await session.data(for: request)
                session.finishTasksAndInvalidate()
                if let http = response as? HTTPURLResponse {
                    if http.statusCode == 200 {
                        logger.info("[warmCache] ✅ Cache warm complete (attempt \(attempt))")
                        return
                    } else {
                        logger.warning("[warmCache] ⚠️ Attempt \(attempt) failed — HTTP \(http.statusCode). \(attempt < 3 ? "Retrying…" : "Giving up.")")
                    }
                }
            } catch {
                // Invalidate immediately so the failed TCP handle is released
                // before the retry, preventing nw_endpoint_flow contamination.
                session.invalidateAndCancel()
                let delay = attempt <= retryDelays.count ? retryDelays[attempt - 1] : 10
                logger.warning("[warmCache] ⚠️ Attempt \(attempt) network error: \(error.localizedDescription). \(attempt < 3 ? "Retrying in \(Int(delay))s…" : "Giving up.")")
            }
            if attempt < 3 {
                let delay = attempt <= retryDelays.count ? retryDelays[attempt - 1] : 10
                try? await Task.sleep(for: .seconds(delay))
            }
            guard !Task.isCancelled else { return }
        }
    }
    
    // MARK: - Analysis

    /// Analyse a window of frames from the glasses stream and stream a coaching response.
    ///
    /// - Parameters:
    ///   - frames: Ordered array of UIImages from FrameBuffer (oldest → newest).
    ///             All frames are included in the prompt so the model can reason
    ///             about motion across time. Pass an empty array or single frame
    ///             if the buffer hasn't filled yet — the model degrades gracefully.
    ///   - question: The user's coaching question.
    /// - Returns: AsyncThrowingStream of accumulated text snapshots (same contract
    ///            as before — each yield replaces the chat bubble text).
    func analyse(
        frames: [UIImage],
        base64Frames: [String]? = nil,
        question: String
    ) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            Task {
                do {
                    logger.info("[analyse] ▶ question='\(question)'")
                    logger.info("[analyse] Frame buffer snapshot: \(frames.count) frame(s)")
                    if frames.isEmpty {
                        logger.warning("[analyse] ⚠️ No frames in buffer — model will answer from text only. Is the stream running?")
                    }

                    let encodedFrames: [String]
                    if let preEncoded = base64Frames, !preEncoded.isEmpty {
                        encodedFrames = preEncoded
                        logger.info("[analyse] Reusing \(preEncoded.count) pre-encoded frame(s) (cache hit likely)")
                    } else {
                        let toEncode = frames.count > OllamaConfig.maxFramesPerRequest
                            ? Array(frames.suffix(OllamaConfig.maxFramesPerRequest))
                            : frames
                        encodedFrames = Self.encodeFrames(toEncode)
                        logger.info("[analyse] Encoded \(encodedFrames.count) frame(s) fresh")
                    }

                    let userContent = Self.buildPrompt(
                        frameCount: encodedFrames.count,
                        intervalSeconds: FrameBuffer.sampleInterval,
                        question: question
                    )

                    // qwen2.5vl and all modern Ollama vision models require
                    // the chat endpoint with a messages array, not api/generate.
                    let body = OllamaChatRequest(
                        model: OllamaConfig.model,
                        messages: [
                            .init(role: "system", content: Self.coachSystemPrompt, images: nil),
                            .init(role: "user",   content: userContent, images: encodedFrames.isEmpty ? nil : encodedFrames)
                        ],
                        stream: true,
                        options: .init(num_predict: 80)
                    )

                    let targetURL = OllamaConfig.hostURL.appendingPathComponent("api/chat")
                    logger.info("[analyse] POST \(targetURL.absoluteString) model='\(OllamaConfig.model)'")

                    let bodyData = try JSONEncoder().encode(body)
                    if let bodySize = Optional(bodyData.count) {
                        logger.info("[analyse] Request body size: \(bodySize) bytes (~\(bodySize / 1024) KB)")
                    }

                    // Use NWConnection with requiredInterface to bypass nwsd's
                    // shared endpoint failure cache, which the glasses Wi-Fi
                    // Direct interface poisons for all URLSession requests.
                    if let ifName = Self.infrastructureWiFiInterfaceName() {
                        logger.info("[analyse] Using NWConnection on interface \(ifName) to bypass nwsd failure cache")

                        // Wait until the iPhone is on the home LAN first.
                        await Self.waitForHomeNetwork()

                        // Retry loop: on first failure, fire router TCP probes
                        // to reset the kernel's cached endpoint failure, then
                        // retry the real connection. One retry is enough — if
                        // the router probe succeeds, the deadlock is broken.
                        for attempt in 1...2 {
                            do {
                                let stream = try await Self.forcedInterfacePOST(
                                    url: targetURL,
                                    body: bodyData,
                                    interface: ifName,
                                    timeout: OllamaConfig.timeoutSeconds
                                )
                                for try await snapshot in stream {
                                    continuation.yield(snapshot)
                                }
                                continuation.finish()
                                return
                            } catch {
                                if attempt == 1 {
                                    logger.warning("[analyse] ⚠️ NWConnection attempt \(attempt) failed: \(error.localizedDescription) — breaking radio deadlock")
                                    await Self.breakRadioDeadlock()
                                    logger.info("[analyse] 🔁 Retrying after deadlock break")
                                } else {
                                    throw error
                                }
                            }
                        }
                    }

                    // Fallback: URLSession (used when no infrastructure Wi-Fi
                    // interface is found, e.g. simulator).
                    var request = URLRequest(url: targetURL,
                                            timeoutInterval: OllamaConfig.timeoutSeconds)
                    request.httpMethod = "POST"
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    request.httpBody = bodyData

                    // Wait until iPhone is on home LAN before firing.
                    await Self.waitForHomeNetwork()

                    // Attempt the request, retrying once on connection-level failures.
                    let (asyncBytes, response): (URLSession.AsyncBytes, URLResponse)
                    do {
                        (asyncBytes, response) = try await Self.sessionActor.currentSession().bytes(for: request)
                    } catch let error as NSError
                        where error.domain == NSURLErrorDomain &&
                              [NSURLErrorNetworkConnectionLost,
                               NSURLErrorCannotConnectToHost,
                               NSURLErrorNotConnectedToInternet,
                               NSURLErrorTimedOut].contains(error.code) {
                        logger.warning("[analyse] ⚠️ Connection error (\(error.code)) — rebuilding session and retrying once")
                        await Self.sessionActor.invalidateAndRebuild()
                        try await Task.sleep(for: .seconds(2))
                        await Self.waitForHomeNetwork()
                        logger.info("[analyse] 🔁 Retrying after session rebuild")
                        (asyncBytes, response) = try await Self.sessionActor.currentSession().bytes(for: request)
                    }

                    guard let http = response as? HTTPURLResponse else {
                        logger.error("[analyse] ❌ Response was not HTTPURLResponse")
                        throw CoachAnalysisError.invalidResponse
                    }

                    logger.info("[analyse] HTTP status: \(http.statusCode)")

                    guard http.statusCode == 200 else {
                        logger.error("[analyse] ❌ HTTP error \(http.statusCode)")
                        throw CoachAnalysisError.httpError(http.statusCode)
                    }

                    // Accumulate NDJSON tokens into a growing snapshot.
                    var accumulated = ""
                    var tokenCount = 0
                    var lineCount = 0
                    for try await line in asyncBytes.lines {
                        lineCount += 1
                        if lineCount <= 3 {
                            logger.info("[analyse] Raw line \(lineCount): \(line)")
                        }
                        guard !line.isEmpty,
                              let data = line.data(using: .utf8),
                              let chunk = try? JSONDecoder().decode(
                                OllamaChatResponseChunk.self, from: data)
                        else { continue }

                        // Surface any inline error Ollama puts in the stream.
                        if let err = chunk.error {
                            logger.error("[analyse] ❌ Ollama stream error: \(err)")
                            throw CoachAnalysisError.ollamaError(err)
                        }

                        if let content = chunk.message?.content, !content.isEmpty {
                            accumulated += content
                            tokenCount += 1
                            if tokenCount == 1 {
                                logger.info("[analyse] ✅ First token received")
                            }
                            continuation.yield(accumulated)
                        }

                        if chunk.done {
                            logger.info("[analyse] ✅ Stream complete — \(tokenCount) token(s), \(accumulated.count) chars, \(lineCount) raw lines total")
                            break
                        }
                    }
                    continuation.finish()

                } catch {
                    logger.error("[analyse] ❌ Error: \(error.localizedDescription)")
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    // MARK: - Private helpers

    private static let coachSystemPrompt = """
        You are an expert sports coach specialising in technique analysis. \
        The user is watching a live video stream from smart glasses worn by or \
        pointed at an athlete. You will receive one or more images captured as \
        sequential frames from that stream. \
        Analyse the athlete's technique and provide feedback. \
        IMPORTANT: Keep your response to 3 bullet points maximum, under 60 words total. \
        Be direct and specific. No introductions or conclusions.
        """

    /// Builds the user-facing prompt that tells the model how many frames it is
    /// seeing and at what interval, so it can calibrate its temporal reasoning.
    private static func buildPrompt(
        frameCount: Int,
        intervalSeconds: TimeInterval,
        question: String
    ) -> String {
        let frameDescription: String
        switch frameCount {
        case 0:
            frameDescription = "No video frames are available right now."
        case 1:
            frameDescription = "1 frame from the athlete's live camera is attached."
        default:
            let windowSeconds = Int(Double(frameCount - 1) * intervalSeconds)
            frameDescription = """
                \(frameCount) frames from the athlete's live camera are attached \
                in chronological order, each captured \(Int(intervalSeconds)) seconds \
                apart (covering the last ~\(windowSeconds) seconds of activity).
                """
        }

        return "\(frameDescription)\n\nCoaching question: \(question)"
    }

    /// Encodes all frames as Base64 JPEG strings for the Ollama `images` array.
    private static func encodeFrames(_ images: [UIImage]) -> [String] {
        images.compactMap { image in
            let resized = resizeIfNeeded(image, maxDimension: OllamaConfig.maxImageDimension)
            guard let data = resized.jpegData(compressionQuality: OllamaConfig.imageJPEGQuality)
            else { return nil }
            return data.base64EncodedString()
        }
    }

    /// DEBUG — saves a frame to Photos at the exact resolution and quality sent
    /// to the model. Call once per frame to verify what the model receives.
    /// Requires NSPhotoLibraryAddUsageDescription in Info.plist.
    /// Remove calls to this once you're happy with image quality.
    static func saveDebugFrame(_ image: UIImage) {
        let resized = resizeIfNeeded(image, maxDimension: OllamaConfig.maxImageDimension)
        guard let data = resized.jpegData(compressionQuality: OllamaConfig.imageJPEGQuality),
              let roundTripped = UIImage(data: data) else { return }
        UIImageWriteToSavedPhotosAlbum(roundTripped, nil, nil, nil)
        logger.info("[debug] Saved frame to Photos — \(Int(resized.size.width))×\(Int(resized.size.height)) px, \(data.count / 1024) KB")
    }

    private static func resizeIfNeeded(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let pw = image.size.width  * image.scale
        let ph = image.size.height * image.scale
        guard pw > maxDimension || ph > maxDimension else { return image }

        let ratio = min(maxDimension / pw, maxDimension / ph)
        let newSize = CGSize(width: pw * ratio, height: ph * ratio)
        return UIGraphicsImageRenderer(size: newSize).image { _ in
            image.draw(in: CGRect(origin: .zero, size: newSize))
        }
    }
}

// MARK: - Errors

enum CoachAnalysisError: LocalizedError {
    case invalidResponse
    case httpError(Int)
    case ollamaError(String)

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "The coaching server returned an unexpected response. Check Ollama is running on your Mac Mini."
        case .httpError(let code):
            return "The coaching server returned HTTP \(code). Check the Ollama logs on your Mac Mini."
        case .ollamaError(let message):
            return "Ollama error: \(message)"        }
    }
}
