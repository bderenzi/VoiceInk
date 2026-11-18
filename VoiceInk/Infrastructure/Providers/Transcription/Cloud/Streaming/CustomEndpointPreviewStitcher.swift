import Foundation

/// Stitches overlapping window transcripts from a batch-only endpoint into one running preview.
///
/// Each pass re-transcribes the audio from the first unconfirmed word to "now", exactly like the
/// on-device Parakeet preview, and the shared `WordAgreementEngine` confirms words that stay stable
/// across passes. Because every pass is a network upload, the window is also capped: when the
/// unconfirmed span grows past `windowSeconds`, the older half of the last hypothesis is frozen into
/// the preview and the agreement engine restarts from there.
final class CustomEndpointPreviewStitcher {
    let windowSeconds: Double

    private let agreementEngine: WordAgreementEngine
    private var frozenParts: [String] = []
    private var anchorTime: Double = 0
    private var lastPassWords: [TimedWord] = []

    init(windowSeconds: Double, config: AgreementConfig = AgreementConfig()) {
        self.windowSeconds = windowSeconds
        self.agreementEngine = WordAgreementEngine(config: config)
    }

    /// Start (seconds on the recording timeline) of the audio still needed by future passes.
    var retainedAudioStart: Double {
        let engineSeek =
            agreementEngine.hypothesisStartTime > 0
            ? agreementEngine.hypothesisStartTime
            : agreementEngine.confirmedEndTime
        return max(anchorTime, engineSeek)
    }

    func reset() {
        agreementEngine.reset()
        frozenParts = []
        anchorTime = 0
        lastPassWords = []
    }

    /// Start of the audio to upload for a pass ending at `endTime`. Slides the window when the
    /// unconfirmed span would exceed `windowSeconds`.
    func windowStart(endingAt endTime: Double) -> Double {
        if endTime - retainedAudioStart > windowSeconds {
            slideWindow(endingAt: endTime)
        }
        return retainedAudioStart
    }

    /// Feeds one pass. `words` must already be on the recording timeline. Returns the preview text.
    func process(words: [TimedWord]) -> String {
        if !words.isEmpty {
            lastPassWords = words
        }
        let result = agreementEngine.processTranscriptionResult(words: words)
        return compose(result.fullText)
    }

    // MARK: - Private

    private func slideWindow(endingAt endTime: Double) {
        let freezeBefore = endTime - windowSeconds / 2
        let committedEnd = max(anchorTime, agreementEngine.confirmedEndTime)
        let unconfirmed = lastPassWords.filter { $0.endTime > committedEnd }
        let toFreeze = unconfirmed.filter { $0.endTime <= freezeBefore }
        let kept = unconfirmed.filter { $0.endTime > freezeBefore }

        let confirmedText = agreementEngine.confirmedText
        if !confirmedText.isEmpty {
            frozenParts.append(confirmedText)
        }
        if !toFreeze.isEmpty {
            frozenParts.append(toFreeze.map(\.text).joined(separator: " "))
        }

        anchorTime = kept.first?.startTime ?? max(freezeBefore, toFreeze.last?.endTime ?? committedEnd)
        agreementEngine.reset()
        lastPassWords = kept
    }

    private func compose(_ engineText: String) -> String {
        (frozenParts + [engineText])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
