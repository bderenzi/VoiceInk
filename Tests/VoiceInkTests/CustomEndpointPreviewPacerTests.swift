import Foundation
import Testing
@testable import VoiceInk

struct CustomEndpointPreviewPacerTests {
    private func pacer(interval: TimeInterval = 1, threshold: TimeInterval = 3) -> CustomEndpointPreviewPacer {
        CustomEndpointPreviewPacer(configuredInterval: interval, slowThreshold: threshold)
    }

    @Test func fastEndpointKeepsConfiguredInterval() {
        var pacer = pacer()
        for _ in 0..<20 {
            #expect(pacer.record(latency: 0.1) == .keepGoing)
        }
        #expect(pacer.interval == 1)
        #expect(pacer.consecutiveSlowPasses == 0)
    }

    @Test func slowPassesStretchTheInterval() {
        var pacer = pacer()
        #expect(pacer.record(latency: 2) == .keepGoing)
        #expect(abs(pacer.interval - 3) < 0.0001)  // 1.5 × 2 s
        #expect(pacer.record(latency: 2) == .keepGoing)
        #expect(abs(pacer.interval - 3) < 0.0001)
    }

    @Test func intervalRecoversWhenEndpointIsFastAgain() {
        var pacer = pacer()
        _ = pacer.record(latency: 2.5)
        #expect(pacer.interval > 3)
        var previous = pacer.interval
        for _ in 0..<8 {
            _ = pacer.record(latency: 0.1)
            #expect(pacer.interval <= previous)
            previous = pacer.interval
        }
        #expect(pacer.interval == 1)
    }

    @Test func twoSlowPassesInARowStopThePreview() {
        var pacer = pacer()
        #expect(pacer.record(latency: 5) == .keepGoing)
        #expect(pacer.record(latency: 6) == .stop)
        #expect(pacer.slowLatencies == [5, 6])
    }

    @Test func aFastPassBetweenSlowOnesResetsTheCount() {
        var pacer = pacer()
        #expect(pacer.record(latency: 5) == .keepGoing)  // e.g. a cold start
        #expect(pacer.record(latency: 0.4) == .keepGoing)
        #expect(pacer.record(latency: 5) == .keepGoing)
        #expect(pacer.consecutiveSlowPasses == 1)
        #expect(pacer.record(latency: 5) == .stop)
    }

    @Test func latencyAtTheThresholdIsNotSlow() {
        var pacer = pacer(threshold: 3)
        for _ in 0..<5 {
            #expect(pacer.record(latency: 3) == .keepGoing)
        }
        #expect(abs(pacer.interval - 4.5) < 0.0001)
    }

    @Test func resetForgetsEarlierPasses() {
        var pacer = pacer()
        _ = pacer.record(latency: 5)
        pacer.reset()
        #expect(pacer.interval == 1)
        #expect(pacer.record(latency: 5) == .keepGoing)
    }

    @Test func slowThresholdSettingIsClamped() {
        let key = CustomEndpointLivePreviewSettings.slowThresholdKey
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: key)
        defer {
            if let saved { defaults.set(saved, forKey: key) } else { defaults.removeObject(forKey: key) }
        }

        defaults.removeObject(forKey: key)
        #expect(CustomEndpointLivePreviewSettings.slowThreshold == 3)
        defaults.set(0.2, forKey: key)
        #expect(CustomEndpointLivePreviewSettings.slowThreshold == 1)
        defaults.set(60.0, forKey: key)
        #expect(CustomEndpointLivePreviewSettings.slowThreshold == 15)
        defaults.set(5.0, forKey: key)
        #expect(CustomEndpointLivePreviewSettings.slowThreshold == 5)
    }
}
