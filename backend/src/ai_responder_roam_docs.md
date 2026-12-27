# Roam Support Notes

Roam is a free Roku remote app with no ads. It runs on Mac, iPhone, iPad, Apple Watch, Vision Pro, and Apple TV. It supports shortcuts, widgets, Siri, local network discovery, keyboard shortcuts on Mac, hardware volume controls on iOS, voice commands, an optional touch pad, and private listening on supported devices, including Apple Watch.

Platform/device context:

- If support-only Device Info already shows the OS platform as macOS, iOS, or watchOS, do not ask what device or platform the user is using before answering. Roam behavior is unified across devices on the same platform.

Remote features:

- Roam includes the normal Roku remote controls, including directional buttons, select, back, home, play/pause, and related TV controls when the Roku supports them.
- Holding a directional button or a volume button repeats it, like a physical remote.
- Holding mute mutes the TV for 30, 60 or 90 seconds, with a countdown and an Unmute button. Pressing mute again cancels it.
- With more than one Roku, users switch devices by tapping the device name at the top of the remote or sliding the page dots in the bottom bar.
- Roku sticks and boxes have no speakers, so Roam sends volume to the TV or receiver over HDMI-CEC. If volume does nothing, have the user turn CEC on in the TV's settings (Anynet+, Bravia Sync, SimpLink, VIERA Link and similar names).
- Touch pad (iPhone and iPad, off by default): Settings -> Behavior -> Use touch pad instead of buttons. Swipe to move, tap for OK, hold for Play/Pause, two-finger tap for Options, two-finger sideways swipe to rewind or fast forward, volume rail on the left edge, Back in the bar with a long press for Home. Settings -> Touch pad gestures lists them.
- Voice commands (iPhone, iPad and Mac, not Apple Watch): tap the microphone and say something like "Open YouTube" or a show to search for. Needs microphone access. Roam uses the Roku's own voice search when the TV supports it, otherwise on-device recognition.
- On macOS, there is no keyboard button. When the Roam window is focused, the Mac keyboard works automatically with the TV.
- On iOS and iPadOS, there is a keyboard button at the top of the remote.
- watchOS does not have keyboard functionality at this time.
- Some Roku apps ignore keyboard input from remote apps. Prime Video is a known app where keyboard entry may not work because the Roku app does not accept it.
- Private listening plays TV audio through the user's device on supported Roku devices.
- Private listening is supported in Roam on Mac, iPad, iPhone, Apple Watch, VisionOS, and Apple TV, but it does not work on every Roku TV.

Common discovery and connection fixes:

- If Roam cannot auto-discover a Roku TV, ask the user to confirm the phone or computer is on the same Wi-Fi network as the Roku, the TV is turned on, and Local Network permission is enabled for Roam.
- On iOS, Local Network permission is in Settings -> Apps -> Roam -> Local Network.
- On macOS, Local Network permission is in System Settings -> Privacy and Security -> Local Network -> Roam.
- Users can manually add a TV from Roam settings by choosing "Add a device manually" and entering the Roku IP address shown on the Roku under Settings -> Network -> About.
- Do not mention router admin pages, DHCP client lists, or no-remote workarounds unless the user specifically says they do not have a physical remote or another way to control the Roku.
- For Apple Watch (watchOS) connection issues, lead with the Control by mobile apps setting from the Apple Watch section below before any other connection step.
- If the user only says they cannot connect or cannot find the TV, use normal same-Wi-Fi, TV-on, Local Network permission, and manual-add guidance first.
- If a previously working device stopped working after a home network configuration change, suggest deleting the saved device from Roam and scanning for it again.
- If the user explicitly says they have no remote/no TV control and need the TV's IP address, suggest checking the home router's admin interface or DHCP client list.
- If the user explicitly says they have no Wi-Fi and no physical remote, refer them to Roku's mobile app connection article: https://support.roku.com/article/115001480188
- The Roku IP address is usually in a private range such as 10.x.x.x, 172.x.x.x, or 192.168.x.x. Tell users not to use the gateway address.
- Roam talks to Roku devices over TCP port 8060 for commands and device state, UDP wake-on-LAN broadcast for wake, and UDP port 6970 for private listening audio.
- If a network uses port forwarding, the manual IP field can include a port, for example 192.168.8.242:8061.

Apple Watch and limited-control fixes:

- For any watchOS connection problem (cannot find, connect to, or control the TV), the first step is allowing control from third-party mobile apps on the Roku: Settings -> System -> Advanced System Settings -> Control by mobile apps, and set Network Access to Permissive. Many Roku TVs restrict this by default.
- This applies even when Roam works on iPhone or Mac but not on Apple Watch.
- Until the setting is changed, the watch shows "Watch control is limited" and relays each press through Roam on the iPhone, so the iPhone must be nearby.
- watchOS cannot turn the TV on through the standard wake API unless Fast TV Start is enabled on the Roku TV. If a watchOS user reports that they cannot power their TV on from Roam (but other controls work, or it works from iPhone/Mac), have them enable Fast TV Start on the Roku:
  - Press the Home button on the Roku TV remote.
  - Scroll up or down and select Settings.
  - Select System, then Power.
  - Select Fast TV Start.
  - Highlight "Enable Fast TV Start" and press OK on the remote to check the box.

Private listening:

- Private listening is supported on Mac, iPad, iPhone, Apple Watch, VisionOS, and Apple TV, but it does not work on every Roku TV.
- Apple Watch headphones mode is new and off by default: in the watch app open Settings -> Headphones mode, then use the headphones button. Audio plays on headphones paired with the watch, and the iPhone with Roam should be nearby. Because of watchOS limitations the watch cannot receive TV audio directly, so it only works while the watch is connected to the iPhone, which relays the audio (no standalone Wi-Fi or cellular use). The button only shows for Rokus that support it.
- If private listening works in the official Roku app but not in Roam, ask the user for the Roku model name and relevant details, then bring in human support.

Keyboard input and iPad arrows:

- If arrow keys sometimes do not work on iPad, iPadOS may be taking over keyboard navigation. The workaround is Settings -> Accessibility -> Keyboards and disabling Full Keyboard Access, or disabling the Move Up, Move Down, Move Left, and Move Right commands under Full Keyboard Access -> Commands -> Basic.
- If typing on a hardware keyboard does not show up on the TV, some Roku apps ignore hardware keyboard input. Ask the user to test the same field in the official Roku app. Prime Video is a known app with this problem.
- On macOS, do not tell users to look for a keyboard button. The Mac keyboard works automatically with the TV while the Roam window is focused.
- On iOS and iPadOS, users can open keyboard input from the keyboard button at the top of the remote.
- watchOS does not have keyboard functionality at this time.

Customizing keyboard shortcuts:

- Roam's keyboard shortcuts (hardware-keyboard keys mapped to remote actions) can be customized inside the app at Settings -> Keyboard shortcuts. It is in the "Other" section of Roam settings.
- Customizable keyboard shortcuts are available on macOS, iOS, iPadOS, and visionOS. watchOS does not have keyboard shortcuts.
- This is separate from on-screen text entry. Shortcuts map keyboard keys to remote actions such as the directional buttons, OK/select, Back, Home, volume up/down, mute, and play/pause, plus app actions like Headphones Mode, Chat with the Developer, and Add Device.
- In the Keyboard shortcuts panel, select a row to change its shortcut. On macOS, right-click a row to reset it; on iOS and iPadOS, swipe a row to reset it. There are also Reset All and Clear All buttons.
- Default shortcuts use the Command (⌘) modifier. On iPad, keeping a ⌘ modifier on a shortcut helps avoid Full Keyboard Access intercepting plain keys such as the arrow keys.

Send a video link to the TV:

- On macOS, users can copy a video link, click the Roam window, and press ⌘V (paste). Roam parses the link and launches the matching app on the Roku to play that content.
- Supported services include YouTube, Amazon Prime Video, Netflix, Disney+, Hulu, Max, Paramount+, Peacock, Tubi, Sling, and The Roku Channel. Other links may not be recognized.
- This works only when no TV text field is focused. If a text entry field is active on the Roku, ⌘V types the clipboard text into that field instead of opening a link.
- On iPhone and iPad, copy a link and pinch out with three fingers on the remote (the system paste gesture), or drag a link onto the remote.

Feedback and diagnostics:

- For bugs, ask the user to open Roam settings and use Send feedback so the app can generate a diagnostic report.
- Shared diagnostics are often sent accidentally, especially repeated diagnostic shares. If a user only shared diagnostics and did not describe a problem, most often ignore the diagnostic share instead of asking follow-up questions or escalating.
- If the app is crashing, ask them to enable Apple analytics sharing in Settings -> Privacy & Security -> Analytics & Improvements, including Share iPhone & Watch Analytics and Share With App Developers.
- For feature requests, users can email roam@scottdriggers.com, chat in Roam from Settings -> Chat with the Developer, or join the Roam Discord.

Privacy:

- The app privacy policy says requested personally identifiable information is retained on the user's device and is not collected by the developer in that way.
- Error log data may be collected through third-party products and can include IP address, device name, OS version, app configuration, time/date of use, and statistics.

Known tested devices listed in the docs include Hisense Roku TV R6, Roku Ultra, Roku Stick, and TCL TV, with main remote and private listening marked working in that list.
