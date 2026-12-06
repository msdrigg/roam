import SwiftUI

struct WatchOSNote: View {
    var body: some View {
        Form {
            Section("Permissive Mode") {
                Text(
                    // swiftlint:disable:next line_length
                    "Due to WatchOS limitations, you may need to enable \"Permissive\" Network Access on your Roku TV. You can do this by going to **Settings > System > Advanced system settings > Control by mobile apps > Network**",
                    comment: "WatchOS indicator showing that watchOS can't auto-discover TV's due to network restrictions"
                )
            }

            Section("Manually Adding TVs") {
                Text(
                    "Additionally, WatchOS prevents us from discovering TV's on the local network.",
                    comment: "WatchOS indicator showing that watchOS can't auto-discover TV's due to network restrictions"
                )

                Text(
                    // swiftlint:disable:next line_length
                    "To work around this limitation, first discover devices on the iPhone app and then the devices will be transferred in the background from the iPhone to the watch (or you can manually add the TV if you can get it's IP address).",
                    comment: "Description of watchOS discovery alternatives"
                )
            }

            Section("Headphones mode") {
                Text(
                    "WatchOS doesn't let the watch receive TV audio directly, so headphones mode only works while your watch is connected to your iPhone, which relays the audio.",
                    comment: "WatchOS note explaining that watch headphones mode needs the iPhone connection"
                )
            }
        }
    }
}

#Preview(
    "WatchOS Note"
) {
    WatchOSNote()
}
