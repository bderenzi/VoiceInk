import Foundation

/// Name of the app's folder under ~/Library/Application Support.
///
/// The Acompa build (`ACOMPA_BUILD`, bundle id `com.acompahealth.voiceink`) keeps its stores,
/// recordings and models in its own folder so it can run next to the official VoiceInk without
/// both apps writing the same SwiftData stores.
enum AppStorageLocation {
    #if ACOMPA_BUILD
        static let directoryName = "com.acompahealth.voiceink"
    #else
        static let directoryName = "com.prakashjoshipax.VoiceInk"
    #endif
}
