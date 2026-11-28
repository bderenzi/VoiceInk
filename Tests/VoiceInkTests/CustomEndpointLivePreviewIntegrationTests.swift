import Foundation
import Testing
@testable import VoiceInk

/// Runs the live preview against a real OpenAI-compatible server. Skipped unless both are set:
///   VOICEINK_PREVIEW_TEST_URL   e.g. http://127.0.0.1:8120/v1/audio/transcriptions
///   VOICEINK_PREVIEW_TEST_WAV   a 16 kHz mono 16-bit WAV file
/// With xcodebuild, pass them as TEST_RUNNER_VOICEINK_PREVIEW_TEST_URL / _WAV.
struct CustomEndpointLivePreviewIntegrationTests {
    private static let env = ProcessInfo.processInfo.environment
    private static let isConfigured =
        env["VOICEINK_PREVIEW_TEST_URL"] != nil && env["VOICEINK_PREVIEW_TEST_WAV"] != nil

    @Test(.enabled(if: isConfigured))
    func previewStreamsPartialsFromRealServer() async throws {
        let endpoint = try #require(Self.env["VOICEINK_PREVIEW_TEST_URL"])
        let wavURL = URL(fileURLWithPath: try #require(Self.env["VOICEINK_PREVIEW_TEST_WAV"]))
        let wav = try Data(contentsOf: wavURL)
        let pcm = wav.subdata(in: 44..<wav.count)  // `say --data-format=LEI16@16000` writes a 44-byte header

        let model = CustomCloudModel(
            name: "preview-integration", displayName: "Preview integration", description: "test",
            apiEndpoint: endpoint, modelName: "parakeet", supportedLanguages: ["auto": "Auto-detect"],
            isLivePreviewEnabled: true)
        let provider = CustomEndpointPreviewStreamingProvider(interval: 0.5, windowSeconds: 12)

        var partials: [String] = []
        let collector = Task {
            var seen: [String] = []
            for await event in provider.transcriptionEvents {
                if case .partial(let text) = event { seen.append(text) }
            }
            return seen
        }

        try await provider.connect(model: model, language: nil)
        // Feed the recording at 4x real time in 100 ms chunks.
        let chunkBytes = 3_200
        var offset = 0
        while offset < pcm.count {
            let end = min(offset + chunkBytes, pcm.count)
            try await provider.sendAudioChunk(pcm.subdata(in: offset..<end))
            offset = end
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        try await Task.sleep(nanoseconds: 1_500_000_000)
        await provider.disconnect()
        partials = await collector.value

        print("live preview partials: \(partials.count); last: \(partials.last ?? "")")
        #expect(partials.count >= 3)
        let last = try #require(partials.last).lowercased()
        #expect(last.split(separator: " ").count >= 10)
        #expect(provider.stopDisposition == .useBatchFallback)
    }
}
