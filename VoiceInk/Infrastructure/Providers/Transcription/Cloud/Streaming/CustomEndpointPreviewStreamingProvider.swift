import Foundation
import os

/// Live preview for custom OpenAI-compatible endpoints, which have no streaming API.
///
/// While recording, this re-uploads a short window of recent audio on a fixed cadence and stitches
/// the results with the same word-agreement logic as the on-device Parakeet preview. At most one
/// request is in flight; ticks that come due while a request is running are skipped. Preview
/// failures are logged and otherwise ignored.
///
/// The cadence adapts to the endpoint (`CustomEndpointPreviewPacer`): slow requests stretch the
/// interval, and two slow requests in a row turn the preview off for the rest of the recording.
///
/// The provider never produces the final transcript: `stopDisposition` is always
/// `.useBatchFallback`, so the final text is the normal single upload of the full recording.
final class CustomEndpointPreviewStreamingProvider: StreamingTranscriptionProvider {

    private let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "CustomEndpointPreview")
    private let service = OpenAICompatibleTranscriptionService()
    private var eventsContinuation: AsyncStream<StreamingTranscriptionEvent>.Continuation?

    private(set) var transcriptionEvents: AsyncStream<StreamingTranscriptionEvent>

    private static let sampleRate = 16_000
    private static let bytesPerSample = MemoryLayout<Int16>.size
    private static let minimumWindowSamples = sampleRate  // 1 s
    private static let minimumNewSamples = sampleRate / 2  // 0.5 s
    private let maxConsecutiveFailures = 5

    private let interval: TimeInterval
    private let windowSeconds: Double
    private let slowThreshold: TimeInterval
    private let requestTimeout: TimeInterval

    // 16 kHz mono PCM16 little-endian, as delivered by the recorder.
    private var pcmBuffer = Data()
    // Samples trimmed from the buffer front; subtract from absolute indices for buffer-relative access.
    private var trimmedSampleCount = 0
    private let bufferLock = NSLock()

    private var model: CustomCloudModel?
    private var language: String?
    private let stitcher: CustomEndpointPreviewStitcher
    private var previewTask: Task<Void, Never>?
    private var lastPassSampleCount = 0
    private var requestsWordTimestamps = true
    private var consecutiveFailures = 0
    private var lastPreviewText = ""
    private var pacer: CustomEndpointPreviewPacer

    private var passCount = 0
    private var totalLatency: TimeInterval = 0
    private var maxLatency: TimeInterval = 0

    var stopDisposition: StreamingStopDisposition { .useBatchFallback }

    init(
        interval: TimeInterval = CustomEndpointLivePreviewSettings.interval,
        windowSeconds: Double = CustomEndpointLivePreviewSettings.windowSeconds,
        slowThreshold: TimeInterval = CustomEndpointLivePreviewSettings.slowThreshold
    ) {
        self.interval = interval
        self.windowSeconds = windowSeconds
        self.slowThreshold = slowThreshold
        // A preview that takes longer than a few ticks is no longer useful. Wait a little past the slow
        // threshold so that a slow endpoint is measured as slow instead of only timing out.
        self.requestTimeout = max(3, interval * 4, slowThreshold + 1)
        self.pacer = CustomEndpointPreviewPacer(configuredInterval: interval, slowThreshold: slowThreshold)
        self.stitcher = CustomEndpointPreviewStitcher(windowSeconds: windowSeconds)

        var continuation: AsyncStream<StreamingTranscriptionEvent>.Continuation!
        transcriptionEvents = AsyncStream { continuation = $0 }
        eventsContinuation = continuation
    }

    deinit {
        previewTask?.cancel()
        eventsContinuation?.finish()
    }

    func connect(model: any TranscriptionModel, language: String?) async throws {
        guard let customModel = model as? CustomCloudModel else {
            throw StreamingTranscriptionError.connectionFailed("Live preview requires a custom transcription model")
        }

        self.model = customModel
        self.language = language
        bufferLock.withLock {
            pcmBuffer = Data()
            trimmedSampleCount = 0
        }
        stitcher.reset()
        lastPassSampleCount = 0
        requestsWordTimestamps = true
        consecutiveFailures = 0
        lastPreviewText = ""
        pacer.reset()
        passCount = 0
        totalLatency = 0
        maxLatency = 0

        startPreviewLoop()

        eventsContinuation?.yield(.sessionStarted)
        logger.notice(
            "Custom endpoint live preview started for \(customModel.displayName, privacy: .public) interval=\(self.interval, format: .fixed(precision: 2), privacy: .public)s window=\(self.windowSeconds, format: .fixed(precision: 1), privacy: .public)s slowThreshold=\(self.slowThreshold, format: .fixed(precision: 1), privacy: .public)s"
        )
    }

    func sendAudioChunk(_ data: Data) async throws {
        bufferLock.withLock {
            pcmBuffer.append(data)
        }
    }

    /// Preview-only provider: finalization always goes through the batch upload.
    func commit() async throws {
        await stopPreviewLoop()
        throw StreamingTranscriptionError.notConnected
    }

    func disconnect() async {
        await stopPreviewLoop()

        if passCount > 0 {
            let averageLatency = totalLatency / Double(passCount)
            logger.notice(
                "Custom endpoint live preview stopped passes=\(self.passCount, privacy: .public) avgLatency=\(averageLatency, format: .fixed(precision: 3), privacy: .public)s maxLatency=\(self.maxLatency, format: .fixed(precision: 3), privacy: .public)s"
            )
        }

        model = nil
        language = nil
        bufferLock.withLock {
            pcmBuffer = Data()
            trimmedSampleCount = 0
        }
        stitcher.reset()

        eventsContinuation?.finish()
    }

    // MARK: - WAV

    /// Wraps 16-bit mono little-endian PCM in a minimal WAV container.
    static func wavData(fromPCM16 pcm: Data, sampleRate: Int) -> Data {
        var data = Data(capacity: 44 + pcm.count)

        func appendASCII(_ string: String) { data.append(contentsOf: Array(string.utf8)) }
        func appendUInt32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func appendUInt16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }

        appendASCII("RIFF")
        appendUInt32(UInt32(36 + pcm.count))
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendUInt32(16)  // fmt chunk size
        appendUInt16(1)  // PCM
        appendUInt16(1)  // mono
        appendUInt32(UInt32(sampleRate))
        appendUInt32(UInt32(sampleRate * bytesPerSample))  // byte rate
        appendUInt16(UInt16(bytesPerSample))  // block align
        appendUInt16(16)  // bits per sample
        appendASCII("data")
        appendUInt32(UInt32(pcm.count))
        data.append(pcm)
        return data
    }

    // MARK: - Private

    private func startPreviewLoop() {
        previewTask?.cancel()
        let interval = self.interval
        previewTask = Task { [weak self] in
            var delay = interval
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                } catch {
                    break
                }
                guard !Task.isCancelled, let self else { break }

                let started = Date()
                let shouldContinue = await self.runPreviewPass()
                guard shouldContinue else { break }

                // Keep a steady cadence; ticks that came due during a slow request are skipped. The
                // pacer stretches the interval while the endpoint is slow.
                let currentInterval = self.pacer.interval
                let elapsed = Date().timeIntervalSince(started)
                delay = currentInterval - elapsed.truncatingRemainder(dividingBy: currentInterval)
            }
        }
    }

    private func stopPreviewLoop() async {
        previewTask?.cancel()
        await previewTask?.value
        previewTask = nil
    }

    /// Runs one preview pass. Returns false when the preview should stop for this recording.
    private func runPreviewPass() async -> Bool {
        guard let model else { return false }

        let totalSamples = bufferLock.withLock {
            trimmedSampleCount + pcmBuffer.count / Self.bytesPerSample
        }
        guard totalSamples - lastPassSampleCount >= Self.minimumNewSamples else { return true }
        guard totalSamples >= Self.minimumWindowSamples else { return true }

        let sampleRate = Double(Self.sampleRate)
        let endTime = Double(totalSamples) / sampleRate
        let usesWordTimestamps = requestsWordTimestamps
        let requestedStart =
            usesWordTimestamps
            ? stitcher.windowStart(endingAt: endTime)
            : max(0, endTime - windowSeconds)

        guard let window = bufferLock.withLock({ () -> (Data, Int)? in
            let startSample = max(trimmedSampleCount, Int(requestedStart * sampleRate))
            let startOffset = (startSample - trimmedSampleCount) * Self.bytesPerSample
            let endOffset = (totalSamples - trimmedSampleCount) * Self.bytesPerSample
            guard endOffset - startOffset >= Self.minimumWindowSamples * Self.bytesPerSample,
                endOffset <= pcmBuffer.count
            else {
                return nil
            }
            let base = pcmBuffer.startIndex
            return (pcmBuffer.subdata(in: (base + startOffset)..<(base + endOffset)), startSample)
        }) else {
            return true
        }

        let (windowPCM, windowStartSample) = window
        let windowStartTime = Double(windowStartSample) / sampleRate
        let wav = Self.wavData(fromPCM16: windowPCM, sampleRate: Self.sampleRate)
        let started = Date()

        do {
            let response = try await service.transcribePreviewWindow(
                wavData: wav,
                model: model,
                language: language,
                includeWordTimestamps: usesWordTimestamps,
                timeout: requestTimeout
            )
            try Task.checkCancellation()

            let latency = Date().timeIntervalSince(started)
            passCount += 1
            totalLatency += latency
            maxLatency = max(maxLatency, latency)
            consecutiveFailures = 0
            lastPassSampleCount = totalSamples

            let responseText = response.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let previewText: String
            if usesWordTimestamps, let words = response.words, !(words.isEmpty && !responseText.isEmpty) {
                let timedWords = words.compactMap { word -> TimedWord? in
                    let text = word.word.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { return nil }
                    return TimedWord(
                        text: text,
                        startTime: windowStartTime + word.start,
                        endTime: windowStartTime + word.end
                    )
                }
                previewText = stitcher.process(words: timedWords)
                trimBuffer(before: stitcher.retainedAudioStart)
            } else {
                if usesWordTimestamps {
                    logger.notice("Endpoint returned no word timestamps; live preview shows the recent window only")
                    requestsWordTimestamps = false
                }
                previewText = responseText
                trimBuffer(before: endTime - windowSeconds)
            }

            // Show this pass's text even when the pacer stops the preview after it.
            let decision = recordLatency(latency)

            logger.debug(
                "Preview pass audio=\(Double(windowPCM.count / Self.bytesPerSample) / sampleRate, format: .fixed(precision: 2), privacy: .public)s latency=\(latency, format: .fixed(precision: 3), privacy: .public)s"
            )

            if !previewText.isEmpty, previewText != lastPreviewText {
                lastPreviewText = previewText
                eventsContinuation?.yield(.partial(text: previewText))
            }
            return decision == .keepGoing
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                return false
            }

            if usesWordTimestamps,
                case .apiRequestFailed(let statusCode, _)? = error as? CloudTranscriptionError,
                [400, 415, 422].contains(statusCode)
            {
                // Some OpenAI-compatible servers reject verbose_json or timestamp_granularities.
                logger.notice(
                    "Endpoint rejected word timestamps (HTTP \(statusCode, privacy: .public)); retrying live preview without them"
                )
                requestsWordTimestamps = false
                return true
            }

            // A request that failed only after a long wait (usually a timeout) also counts as slow.
            let elapsed = Date().timeIntervalSince(started)
            if elapsed > slowThreshold, recordLatency(elapsed) == .stop {
                return false
            }

            consecutiveFailures += 1
            logger.notice(
                "Live preview request failed (\(self.consecutiveFailures, privacy: .public)/\(self.maxConsecutiveFailures, privacy: .public)): \(error.localizedDescription, privacy: .public)"
            )
            if consecutiveFailures >= maxConsecutiveFailures {
                logger.notice("Live preview paused for this recording after repeated failures")
                return false
            }
            return true
        }
    }

    /// Feeds one request's latency to the pacer and logs when the cadence changes or the preview stops.
    private func recordLatency(_ latency: TimeInterval) -> CustomEndpointPreviewPacer.Decision {
        let previousInterval = pacer.interval
        let decision = pacer.record(latency: latency)

        if decision == .stop {
            let observed = pacer.slowLatencies.map { String(format: "%.1f s", $0) }.joined(separator: ", ")
            logger.notice(
                "Live preview turned off for this recording: \(self.pacer.slowPassLimit, privacy: .public) requests in a row took longer than \(self.slowThreshold, format: .fixed(precision: 1), privacy: .public) s (\(observed, privacy: .public)). The endpoint is too slow for a live preview; the final transcript is not affected."
            )
        } else if abs(pacer.interval - previousInterval) >= 0.25 {
            logger.notice(
                "Live preview interval now \(self.pacer.interval, format: .fixed(precision: 2), privacy: .public)s (last request \(latency, format: .fixed(precision: 2), privacy: .public)s, configured \(self.interval, format: .fixed(precision: 2), privacy: .public)s)"
            )
        }
        return decision
    }

    private func trimBuffer(before time: Double) {
        let trimPoint = max(0, Int(time * Double(Self.sampleRate)))
        bufferLock.withLock {
            let samplesToTrim = min(trimPoint - trimmedSampleCount, pcmBuffer.count / Self.bytesPerSample)
            guard samplesToTrim > 0 else { return }
            pcmBuffer.removeFirst(samplesToTrim * Self.bytesPerSample)
            trimmedSampleCount += samplesToTrim
        }
    }
}
