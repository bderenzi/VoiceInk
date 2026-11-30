import Foundation

/// Adapts the live preview cadence to how fast the endpoint answers.
///
/// Some OpenAI-compatible models (for example Whisper-style models that always process a 30 s window)
/// take seconds per request no matter how short the audio is. For those, a preview every second only
/// piles up work. The pacer:
///
/// - backs off: the next interval is `max(configured, backoffFactor × smoothed latency)`, and it comes
///   back to the configured interval when requests are fast again;
/// - gives up: after `slowPassLimit` slow passes in a row (latency above `slowThreshold`), it says to
///   stop the preview for this recording.
///
/// It has no clock or network of its own, so it is easy to test.
struct CustomEndpointPreviewPacer {
    enum Decision: Equatable {
        case keepGoing
        case stop
    }

    static let backoffFactor = 1.5
    /// Weight of the newest latency in the smoothed value.
    static let smoothing = 0.5

    let configuredInterval: TimeInterval
    let slowThreshold: TimeInterval
    let slowPassLimit: Int

    private(set) var smoothedLatency: TimeInterval?
    private(set) var consecutiveSlowPasses = 0
    /// Latencies of the current run of slow passes, for the log.
    private(set) var slowLatencies: [TimeInterval] = []

    init(configuredInterval: TimeInterval, slowThreshold: TimeInterval, slowPassLimit: Int = 2) {
        self.configuredInterval = configuredInterval
        self.slowThreshold = slowThreshold
        self.slowPassLimit = max(1, slowPassLimit)
    }

    /// Seconds from the start of one preview pass to the start of the next.
    var interval: TimeInterval {
        guard let smoothedLatency else { return configuredInterval }
        return max(configuredInterval, Self.backoffFactor * smoothedLatency)
    }

    /// Records how long one preview request took (a success, or a failure that took this long).
    mutating func record(latency: TimeInterval) -> Decision {
        if let previous = smoothedLatency {
            smoothedLatency = Self.smoothing * latency + (1 - Self.smoothing) * previous
        } else {
            smoothedLatency = latency
        }

        if latency > slowThreshold {
            consecutiveSlowPasses += 1
            slowLatencies.append(latency)
        } else {
            consecutiveSlowPasses = 0
            slowLatencies.removeAll()
        }
        return consecutiveSlowPasses >= slowPassLimit ? .stop : .keepGoing
    }

    mutating func reset() {
        smoothedLatency = nil
        consecutiveSlowPasses = 0
        slowLatencies.removeAll()
    }
}
