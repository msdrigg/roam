import Foundation

enum UserDefaultKeys {
    // Requesting review
    static let userMajorActionCount: String = "userMajorAction"
    static let appVersionAtLastReviewRequest: String = "appVersionAtLastReviewRequest"
    static let dateOfLastReviewRequest: String = "dateOfLastReviewRequest"

    // App settings
    static let shouldScanIPRangeAutomatically: String = "scanIPAutomatically"
    static let shouldControlVolumeWithHWButtons: String = "controlVolumeWithHWButtons"
    static let showMenuBar: String = "showMenuBar"
    static let customAccentColor: String = "customAccentColor"
    static let networkPermissionBannerDismissed = "networkPermissionBannerDismissed"
    static let networkExpensiveBannerDismissed = "networkExpensiveBannerDismissed"
    static let localNetworkPermissionGranted = "localNetworkPermissionGranted"
    static let macosKeysWindowHorizontal = "macosKeysWindowHorizontal"
    static let deviceSortOrder = "deviceSortOrder"
    /// Debug override for headphones mode: "auto", "mobile-sas" or "datagram".
    static let privateListeningTransport = "privateListeningTransport"
    /// Debug override for voice commands, a `VoiceCommandRoute` raw value.
    static let voiceCommandRoute = "voiceCommandRoute"
    static let mobileSASGuid = "mobileSASGuid"
    static let watchPrivateListeningEnabled = "watchPrivateListeningEnabled"

    // Tips
    static let headphonesModeUsed = "headphonesModeUsed"
    static let audioInteractionCount = "audioInteractionCount"
    static let volumeOverHDMIHintShown = "volumeOverHDMIHintShown"
    static let headphonesModePromoShown = "headphonesModePromoShown"
    static let muteTapCount = "muteTapCount"
    static let timedMuteUsed = "timedMuteUsed"
    static let timedMuteHintShown = "timedMuteHintShown"
    static let usageDayCount = "usageDayCount"
    static let lastUsageDay = "lastUsageDay"

    // Timed mute
    static let pendingTimedMute = "pendingTimedMute"

    // Touch pad
    static let touchPadEnabled = "touchPadEnabled"
    static let touchPadCoachShown = "touchPadCoachShown"
    static let touchPadSwipeCount = "touchPadSwipeCount"

    // Tip jar / cosmetic unlocks
    static let cosmeticsGrandfathered = "cosmeticsGrandfathered"
    static let didEvaluateCosmeticsGrandfathering = "didEvaluateCosmeticsGrandfathering"
    static let developerCosmeticsUnlock = "developerCosmeticsUnlock"
    static let dateOfLastEntitlementRefresh = "dateOfLastEntitlementRefresh"
    static let alternateAppIcon = "alternateAppIcon"
    static let phoneSidebarHidden = "phoneSidebarHidden"
    static let phoneHasShownSidebar = "phoneHasShownSidebar"

    // Messaging
    static let lastTypingTime = "lastTypingTime"
    static let lastSupportTypingTime = "lastSupportTypingTime"
    static let lastApnsRequestTime = "lastApnsRequestTime"
    static let hasSentFirstMessage = "hasSentFirstMessage"
    static let deviceSidebarHidden = "deviceSidebarHidden"

    // Records
    static let firstInstallVersion: String = "firstInstallVersion"
    static let alreadyResetHideShortcut: String = "alreadyResetHideShortcut"
    static let didMigrateFileDataToGRDB: String = "didMigrateFileDataToGRDB"
}
