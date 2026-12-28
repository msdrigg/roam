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
    static let voiceSearchEnabled = "voiceSearchEnabled"
    static let mobileSASGuid = "mobileSASGuid"
    /// Per-device mobile-SAS audio sync offset in milliseconds (`[deviceId: Int]`).
    static let mobileSASDeviceOffsets = "mobileSASDeviceOffsets"
    static let pendingAudioSessions = "pendingAudioSessions"
    static let watchPrivateListeningEnabled = "watchPrivateListeningEnabled"

    // Tips
    static let headphonesModeUsed = "headphonesModeUsed"
    static let headphonesModeStartCount = "headphonesModeStartCount"
    static let audioSyncTipShown = "audioSyncTipShown"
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

    // Automated log collection, switched per user from the support Discord
    static let automatedLogCollectionEnabled = "automatedLogCollectionEnabled"
    /// `FileLogEntry.t` of the newest line the backend has accepted.
    static let automatedLogUploadCursor = "automatedLogUploadCursor"

    // Touch pad
    static let touchPadEnabled = "touchPadEnabled"
    static let touchPadCoachShown = "touchPadCoachShown"
    static let touchPadSwipeCount = "touchPadSwipeCount"

    // Tip jar / cosmetic unlocks
    static let cosmeticsGrandfathered = "cosmeticsGrandfathered"
    static let didEvaluateCosmeticsGrandfathering = "didEvaluateCosmeticsGrandfathering"
    static let developerCosmeticsUnlock = "developerCosmeticsUnlock"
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

public enum ReviewPromptPolicy {
    public static let standardMinimumActions = 10
    public static let standardMinimumDays = 2
    public static let singleDayMinimumActions = 20
    public static let delightMinimumActions = 6
    public static let versionCooldownDays = 30
    public static let sameVersionCooldownDays = 120

    public static func shouldPrompt(
        defaults: UserDefaults = .standard,
        isDelightMoment: Bool = false,
        currentVersion: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
        now: Date = .now,
        calendar: Calendar = .current
    ) -> Bool {
        guard let currentVersion, !currentVersion.isEmpty else {
            return false
        }

        let actionCount = defaults.integer(forKey: UserDefaultKeys.userMajorActionCount)
        let usageDays = defaults.integer(forKey: UserDefaultKeys.usageDayCount)

        let engaged: Bool
        if isDelightMoment {
            engaged = actionCount >= delightMinimumActions
        } else {
            engaged = (actionCount >= standardMinimumActions && usageDays >= standardMinimumDays)
                || actionCount >= singleDayMinimumActions
        }
        guard engaged else {
            return false
        }

        if let lastDate = defaults.object(forKey: UserDefaultKeys.dateOfLastReviewRequest) as? Date {
            let lastVersion = defaults.string(forKey: UserDefaultKeys.appVersionAtLastReviewRequest)
            let cooldownDays = (currentVersion == lastVersion) ? sameVersionCooldownDays : versionCooldownDays
            if let nextEligible = calendar.date(byAdding: .day, value: cooldownDays, to: lastDate),
                nextEligible > now
            {
                return false
            }
        }

        return true
    }

    /// Records a confirmed successful interaction and returns true when the app
    /// should present the system review sheet.
    @discardableResult
    public static func recordActionAndShouldPrompt(
        weight: Int = 1,
        isDelightMoment: Bool = false,
        defaults: UserDefaults = .standard,
        currentVersion: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
        now: Date = .now,
        calendar: Calendar = .current
    ) -> Bool {
        let count = defaults.integer(forKey: UserDefaultKeys.userMajorActionCount) + max(1, weight)
        defaults.set(count, forKey: UserDefaultKeys.userMajorActionCount)

        guard
            shouldPrompt(
                defaults: defaults,
                isDelightMoment: isDelightMoment,
                currentVersion: currentVersion,
                now: now,
                calendar: calendar
            )
        else {
            return false
        }

        defaults.set(currentVersion, forKey: UserDefaultKeys.appVersionAtLastReviewRequest)
        defaults.set(now, forKey: UserDefaultKeys.dateOfLastReviewRequest)
        return true
    }
}
