import Foundation
import Testing
@testable import VoiceInk

struct CustomEndpointLivePreviewTests {
    /// Words of `duration` seconds each, laid end to end from `start`.
    private func timedWords(_ text: String, start: Double = 0, duration: Double = 0.5) -> [TimedWord] {
        text.split(separator: " ").enumerated().map { index, word in
            let wordStart = start + Double(index) * duration
            return TimedWord(text: String(word), startTime: wordStart, endTime: wordStart + duration)
        }
    }

    @Test func wavHeaderDescribes16kMonoPCM() {
        let pcm = Data(repeating: 0x7F, count: 3_200)
        let wav = CustomEndpointPreviewStreamingProvider.wavData(fromPCM16: pcm, sampleRate: 16_000)

        func uint32(at offset: Int) -> UInt32 {
            wav.subdata(in: offset..<(offset + 4)).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        }
        func uint16(at offset: Int) -> UInt16 {
            wav.subdata(in: offset..<(offset + 2)).withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }
        }

        #expect(wav.count == 44 + pcm.count)
        #expect(String(data: wav.subdata(in: 0..<4), encoding: .ascii) == "RIFF")
        #expect(uint32(at: 4) == UInt32(36 + pcm.count))
        #expect(String(data: wav.subdata(in: 8..<16), encoding: .ascii) == "WAVEfmt ")
        #expect(uint16(at: 20) == 1)
        #expect(uint16(at: 22) == 1)
        #expect(uint32(at: 24) == 16_000)
        #expect(uint32(at: 28) == 32_000)
        #expect(uint16(at: 34) == 16)
        #expect(String(data: wav.subdata(in: 36..<40), encoding: .ascii) == "data")
        #expect(uint32(at: 40) == UInt32(pcm.count))
        #expect(wav.subdata(in: 44..<wav.count) == pcm)
    }

    @Test func stitcherConfirmsStableSentencesAndMovesWindowStart() {
        let stitcher = CustomEndpointPreviewStitcher(windowSeconds: 30)
        let words = timedWords("One two three. Four five six. Seven eight nine. Ten eleven twelve.")

        #expect(stitcher.windowStart(endingAt: 6) == 0)

        var preview = ""
        for _ in 0..<4 {
            preview = stitcher.process(words: words)
        }

        #expect(preview == "One two three. Four five six. Seven eight nine. Ten eleven twelve.")
        // The first two sentences are confirmed, so the next window starts at "Seven".
        #expect(stitcher.retainedAudioStart == 3.0)
        #expect(stitcher.windowStart(endingAt: 7) == 3.0)
    }

    @Test func stitcherFreezesOlderWordsWhenWindowIsFull() {
        let stitcher = CustomEndpointPreviewStitcher(windowSeconds: 4)
        let words = timedWords("a b c d e f g h i j k l")  // 0 s to 6 s, no sentence ends

        _ = stitcher.process(words: words)

        // 6 s of unconfirmed audio exceeds the 4 s window: freeze words ending by 4 s.
        #expect(stitcher.windowStart(endingAt: 6) == 4.0)

        let nextPass = timedWords("i j k l m", start: 4.0)
        let preview = stitcher.process(words: nextPass)
        #expect(preview == "a b c d e f g h i j k l m")
    }

    @Test func stitcherKeepsPreviewThroughSilentPass() {
        let stitcher = CustomEndpointPreviewStitcher(windowSeconds: 12)
        _ = stitcher.process(words: timedWords("hello there"))
        #expect(stitcher.process(words: []) == "")

        // A later pass still sees the words; nothing was lost.
        #expect(stitcher.process(words: timedWords("hello there friend")) == "hello there friend")
    }

    @Test func customModelLivePreviewDefaultsOffForExistingModels() throws {
        let legacyJSON = """
            {
              "id": "6E7C1D52-6A2B-4D7E-9C55-1F2B3A4C5D6E",
              "name": "jiko",
              "displayName": "Jiko",
              "description": "Custom transcription model",
              "apiEndpoint": "http://127.0.0.1:8120/v1/audio/transcriptions",
              "modelName": "parakeet",
              "isMultilingualModel": true,
              "supportedLanguages": {"auto": "Auto-detect"}
            }
            """
        let model = try JSONDecoder().decode(CustomCloudModel.self, from: Data(legacyJSON.utf8))
        #expect(model.isLivePreviewEnabled == false)
        #expect(model.supportsStreaming == false)
    }

    @Test func customModelLivePreviewRoundTrips() throws {
        let model = CustomCloudModel(
            name: "jiko",
            displayName: "Jiko",
            description: "Custom transcription model",
            apiEndpoint: "http://127.0.0.1:8120/v1/audio/transcriptions",
            modelName: "parakeet",
            supportedLanguages: ["auto": "Auto-detect"],
            isLivePreviewEnabled: true
        )
        let decoded = try JSONDecoder().decode(CustomCloudModel.self, from: JSONEncoder().encode(model))
        #expect(decoded.isLivePreviewEnabled)
        #expect(decoded.supportsStreaming)
        #expect(TranscriptionRealtimeSupport.isAvailable(for: decoded))
    }
}
