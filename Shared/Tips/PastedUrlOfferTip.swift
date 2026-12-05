#if os(iOS)
import TipKit
import SwiftUI

/// Shown once, from the seventh day Roam is opened, to point out the ways to
/// send a video link to the TV that show no banner and no paste prompt.
struct PasteVideoLinkTip: Tip {
    @Parameter static var usageDays: Int = 0

    var title: Text {
        Text("Send a video to your TV")
    }

    var image: Image? {
        Image(systemName: "play.rectangle")
    }

    var message: Text? {
        Text(
            "Copy a YouTube, Netflix or Hulu link, then pinch out with three fingers on the remote to play it on your TV. You can also drag a link onto the remote.",
            comment: "Tip explaining three-finger paste and drag and drop of video links onto the remote"
        )
    }

    var rules: [Rule] {
        #Rule(Self.$usageDays) {
            $0 >= 7
        }
    }

    var options: [any TipOption] {
        MaxDisplayCount(1)
    }

    /// Counts each calendar day the app comes to the foreground.
    @MainActor
    static func recordAppOpen(defaults: UserDefaults = .standard, now: Date = .now) {
        let today = Calendar.current.startOfDay(for: now)
        if let last = defaults.object(forKey: UserDefaultKeys.lastUsageDay) as? Date, last >= today {
            return
        }
        defaults.set(today, forKey: UserDefaultKeys.lastUsageDay)
        let days = defaults.integer(forKey: UserDefaultKeys.usageDayCount) + 1
        defaults.set(days, forKey: UserDefaultKeys.usageDayCount)
        usageDays = days
    }
}
#endif
