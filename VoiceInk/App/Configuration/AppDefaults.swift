import Foundation

enum CleanupSettingsKeys {
    static let isTranscriptionCleanupEnabled = "IsTranscriptionCleanupEnabled"
    static let transcriptionRetentionMinutes = "TranscriptionRetentionMinutes"
    static let isAudioCleanupEnabled = "IsAudioCleanupEnabled"
    static let audioRetentionPeriod = "AudioRetentionPeriod"
    static let lastAutomaticAudioCleanupDate = "AudioCleanupLastAutomaticCleanupDate"
}

enum RecorderDisplaySettingsKeys {
    static let showLiveTranscript = "ShowLiveTranscript"
}

enum CloudTranscriptionSettings {
    static let timeoutKey = "CloudTranscriptionTimeout"
    static let defaultTimeout = 30

    static var timeout: TimeInterval {
        let stored = UserDefaults.standard.integer(forKey: timeoutKey)
        return TimeInterval(stored > 0 ? stored : defaultTimeout)
    }
}

/// Tuning for the live preview of custom OpenAI-compatible models. There is no UI for these;
/// they can be overridden with `defaults write` and are clamped to safe ranges.
enum CustomEndpointLivePreviewSettings {
    static let intervalKey = "CustomEndpointLivePreviewInterval"
    static let windowKey = "CustomEndpointLivePreviewWindowSeconds"
    static let defaultInterval: TimeInterval = 1.0
    static let defaultWindowSeconds: Double = 12
    static let slowThresholdKey = "CustomEndpointLivePreviewSlowThreshold"
    static let defaultSlowThreshold: TimeInterval = 3

    /// Seconds between preview requests.
    static var interval: TimeInterval {
        let stored = UserDefaults.standard.double(forKey: intervalKey)
        return stored > 0 ? min(max(stored, 0.5), 5) : defaultInterval
    }

    /// Longest stretch of recent audio sent in one preview request.
    static var windowSeconds: Double {
        let stored = UserDefaults.standard.double(forKey: windowKey)
        return stored > 0 ? min(max(stored, 5), 30) : defaultWindowSeconds
    }

    /// A preview request slower than this (seconds) counts as slow. After two slow requests in a row
    /// the preview turns itself off for that recording.
    static var slowThreshold: TimeInterval {
        let stored = UserDefaults.standard.double(forKey: slowThresholdKey)
        return stored > 0 ? min(max(stored, 1), 15) : defaultSlowThreshold
    }
}

enum OnboardingSettings {
    static let completedV2Key = "hasCompletedOnboardingV2"
    static let preparedV2Key = "hasPreparedOnboardingV2"
}

enum AppDefaults {
    static func registerDefaults() {
        AutoLearnSettings.registerDefaults()
        UserDefaults.standard.register(defaults: [
            // Onboarding & General
            OnboardingSettings.completedV2Key: false,
            OnboardingSettings.preparedV2Key: false,
            "enableAnnouncements": true,

            // Clipboard
            "restoreClipboardAfterPaste": true,
            "clipboardRestoreDelay": 2.0,
            SmartPunctuation.settingsKey: false,
            "useAppleScriptPaste": false,

            // Audio & Media
            "isSystemMuteEnabled": true,
            "audioResumptionDelay": 0.0,
            "isPauseMediaEnabled": false,
            CustomSoundManager.SoundType.start.builtInSoundKey: CustomSoundManager.SoundType.start.defaultBuiltInSound
                .rawValue,
            CustomSoundManager.SoundType.stop.builtInSoundKey: CustomSoundManager.SoundType.stop.defaultBuiltInSound
                .rawValue,

            // Recording & Transcription
            "IsTextFormattingEnabled": true,
            "IsVADEnabled": true,
            "SelectedLanguage": "en",
            "AppendTrailingSpace": true,
            "RecorderType": "mini",
            RecorderDisplaySettingsKeys.showLiveTranscript: true,
            CloudTranscriptionSettings.timeoutKey: CloudTranscriptionSettings.defaultTimeout,

            // Cleanup
            CleanupSettingsKeys.isTranscriptionCleanupEnabled: false,
            CleanupSettingsKeys.transcriptionRetentionMinutes: 1440,
            CleanupSettingsKeys.isAudioCleanupEnabled: false,
            CleanupSettingsKeys.audioRetentionPeriod: 7,

            // UI & Behavior
            "IsMenuBarOnly": false,
            AppAppearancePreference.userDefaultsKey: AppAppearancePreference.system.rawValue,
            AppLanguagePreference.userDefaultsKey: AppLanguagePreference.systemValue,
            // Enhancement
            "SkipShortEnhancement": false,
            "ShortEnhancementWordThreshold": 3,
            EnhancementRequestSettings.timeoutKey: EnhancementRequestSettings.defaultTimeoutSeconds,
            EnhancementRequestSettings.retryOnTimeoutKey: EnhancementRequestSettings.defaultRetryOnTimeout,

            // Model
            "PrewarmModelOnWake": true,

        ])

        PasteMethod.migrateLegacyUserDefaultIfNeeded()
    }
}
