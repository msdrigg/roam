# Roam Support Notes

These notes are written for support. Where they disagree with a website page, follow the notes.

## What Roam is

- Roam is a free remote app for Roku devices, with no ads or subscriptions. The iPhone, iPad and Mac apps can also control an Apple TV.
- It runs on iPhone, iPad, Mac, Apple Watch and Vision Pro. There is no Roam app to install on the Apple TV itself yet. The Apple TV is something Roam controls from another device.
- It controls Roku TVs, Roku sticks and boxes, and Apple TVs. It does not control Fire TV, Google TV, Samsung, LG, Vizio or other TVs unless a Roku or Apple TV is plugged into them. In that case it controls the Roku or Apple TV, not the TV itself.
- Roam is made by one independent developer, Scott, and is not affiliated with Roku. It cannot help with Roku accounts, subscriptions, payments, channel installs, region limits or streaming services.
- The app is open source: https://github.com/msdrigg/roam. Scott makes no other public apps.
- Tips are optional. The website tip page unlocks nothing. The tip inside the app unlocks accent colors and alternate app icons.

## Versions

- 1.71 has been the App Store version since 16 December 2026.
- Support context gives the user's installed version. If it is older than the version a feature needs, say so and ask them to update in the App Store first.
- Needs 1.67 or later: the touch pad, headphones mode on Apple Watch, and relaying watch button presses through the iPhone.
- Needs 1.71 or later: controlling an Apple TV, and Audio Sync for headphones mode.
- Opening video links on an Apple TV in the matching app is newer than 1.71 and may not work in 1.71. Video links on a Roku work in 1.71.

## Connection problems

- If Roam cannot find a TV, check that the phone or computer is on the same Wi-Fi network as the TV, the TV is on, and Local Network permission is on for Roam. Then suggest adding the TV by IP address.
- Local Network permission on iPhone and iPad: Settings -> Apps -> Roam -> Local Network. On Mac: System Settings -> Privacy and Security -> Local Network -> Roam.
- Add by address: Roam settings -> Add a device manually, with the IP address from the Roku's Settings -> Network -> About. It must not be the gateway address.
- If a TV that used to work stopped working after a network change, or its address keeps changing, delete it from Roam and scan or add it again. Reserving an address for the TV in the router stops it changing.
- Only mention router admin pages or client lists when the user says they have no physical remote and no other way to control the Roku.
- With no Wi-Fi and no physical remote, point to https://support.roku.com/article/115001480188.
- Roam works over Wi-Fi only. Roku remotes use infrared or Roku's own wireless link, which phones and watches cannot send, and Roam cannot control a Roku over Bluetooth.

## Buttons do nothing, or only some of them work

- If Roam finds the TV but presses do nothing, only volume works, or it shows a network or limited-control message, the usual cause is the Roku's setting Settings -> System -> Advanced System Settings -> Control by mobile apps -> Network Access. Set it to Permissive. This affects the watch most, and also widgets and the phone app.
- If volume or mute does nothing on a Roku stick or box, turn on HDMI-CEC in the TV's own settings (Anynet+, Bravia Sync, SimpLink, VIERA Link and similar names). The stick has no speakers.
- If the TV will not turn on, enable Fast TV Start on the Roku: Settings -> System -> Power -> Fast TV Start. The watch always needs this.
- Holding an arrow or a volume button repeats it. This does not work on Apple Watch.

## Apple Watch

- For any watch problem finding, connecting to or controlling the TV, start with Control by mobile apps set to Permissive, as above, even when Roam works on the iPhone.
- watchOS does not let apps search the network for TVs. Use Search with iPhone in the watch app, or add the TV by IP address. The watch must be on the same Wi-Fi as the TV when adding by address.
- Until the Roku setting is changed, the watch shows "Watch control is limited" and sends each press through Roam on the iPhone, so the iPhone must be nearby.
- The watch app has no keyboard, no voice commands and no touch pad, and cannot control an Apple TV. Voice commands are not possible there because the speech recognition Roam needs is not available on watchOS.
- The watch has its own support chat. Messages sent from the watch do not show in the iPhone chat.

### Headphones mode on the watch

- It is supported, from 1.67. Never say the watch does not support it.
- It is off by default. Turn it on in the watch app under Settings -> Headphones mode. A headphones button then appears in the top right corner of the watch remote, for Rokus that support it.
- It needs the paired iPhone. watchOS does not let the watch receive TV audio directly, so the iPhone relays it and must stay connected to the watch the whole time. It does not work on a watch with no iPhone, on a Family Setup watch, or on the watch's own Wi-Fi or cellular connection.
- Audio plays on headphones paired with the watch.

## Headphones mode (private listening)

- It plays the TV's audio through the device running Roam, with or without headphones attached. Users who say the TV went silent and sound comes from their phone have turned it on by accident. Tap the headphones button again to turn it off.
- It works on iPhone, iPad, Mac, Apple Watch and Vision Pro, but not with every Roku, and only for audio from a Roku. Roam cannot play an Apple TV's audio.
- If the button is missing or unavailable, that Roku does not report support for it. A TV's page in Roam settings shows this under Capabilities.
- Audio out of step with the picture: open Audio Sync by touching and holding (right-clicking on Mac) the headphones button, or from the TV's page in Roam settings under Headphones Audio Sync. In 1.71 and earlier, iPhone also shows an Audio Sync button near the bottom of the remote while headphones mode is on. Later versions show a tip once instead. Slide towards Audio earlier if speech comes after the lips move, or use Auto Capture to measure it with the camera. The offset is saved for each TV.
- If the TV says private listening is in use, or there is no sound, close the official Roku app's private listening, turn headphones mode off and on, and set Control by mobile apps to Permissive.
- Known problem in 1.71 and earlier, fixed in 1.72: headphones connected while the iPhone screen is locked can stay silent. Turning headphones mode off and on brings the sound back.
- Known problem in 1.71: sound can stutter while the iPhone screen is locked. Keeping the screen on avoids it. A fix is being worked on. If a user reports it, say this and hand over to human support.
- If it works in the official Roku app but not in Roam, ask for the Roku model, then hand over to human support.

## Voice commands

- iPhone, iPad and Mac only. Tap or hold the microphone button and say something like "Open YouTube" or the name of a show. It needs microphone permission.
- If there is no microphone button, turn on Enable voice search in Roam settings.
- With an Apple TV, the voice goes to Siri on the TV.

## Touch pad

- iPhone and iPad only, off by default: Settings -> Behavior -> Use touch pad instead of buttons. To get the normal buttons back, turn it off there.
- Mute: tap with two fingers, or tap the left edge and then the mute symbol in the middle of the volume rail.
- Options (the star button): touch and hold with one finger. Play or pause: hold with two fingers. Home: hold the Back button in the bottom corner.

## Devices

- Users can already change the order of their devices. Use the sort button (two arrows) in the device list, or drag a device to a new place. This is not a missing feature.
- To switch TVs, tap the device name at the top of the remote or slide the page dots at the bottom. On the watch, use the device picker.

## Widgets

- To choose which TV a widget controls, touch and hold the widget, tap Edit Widget, turn on Manually select which device to remote control, and pick the TV under Device.
- If a widget is stuck or shows no options, remove it, open Roam once, and add it again.
- Widgets and Control Center controls work with Roku devices only.

## Keyboard

- On Mac there is no keyboard button. Click the Roam window and type.
- On iPhone and iPad, use the keyboard button on the remote. Open the text field on the TV first.
- Some Roku apps, such as Prime Video, ignore typing from any remote app. Trying the same field in the official Roku app shows whether it is the TV app.
- If arrow keys do not work on iPad, turn off Full Keyboard Access in Settings -> Accessibility -> Keyboards, or change the shortcuts in Roam.
- Hardware keyboard shortcuts can be changed in Settings -> Keyboard shortcuts on Mac, iPhone, iPad and Vision Pro.

## Things Roam cannot do

- Queue videos or autoplay the next one. A Roku does not tell remotes when a video ends and cannot be given a queue.
- Mirror the phone's screen or photos to the TV.
- Change picture settings directly. A dark or black screen with working sound is a TV problem, not a remote problem.

## Diagnostics and feedback

- To send diagnostics: Roam settings -> Chat with the Developer -> the plus button next to the message box -> Attach Diagnostics. It is best done right after the problem happens.
- There is no Send feedback button in current versions, even though a website page mentions one. Do not send users to look for it.
- Diagnostics are often shared by accident. If a user only shared diagnostics and described no problem, no reply is needed.
- If the app crashes, also ask them to turn on Share iPhone & Watch Analytics and Share With App Developers in the iPhone's Settings -> Privacy & Security -> Analytics & Improvements.
- Users already in this chat are talking to support. Do not send them elsewhere to request a feature. Pass it on to human support.
- Email: roam@scottdriggers.com.

## Privacy

- Error logs can include IP address, device name, OS version, app settings, time of use and statistics. See the privacy policy for details.
