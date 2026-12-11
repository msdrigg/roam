# More TV platforms

Candidates for a third platform after Roku and Apple TV. Each would be another
`DeviceKind` case, another `DeviceRemote` case, and a package shaped like
`RoamAppleTV`.

## Feature comparison

What each vendor's own phone app can do, not what an open protocol exposes. A
feature that exists there still needs its traffic captured before Roam can use
it, since none of these are documented.

|                      | Text input | App list/launch                     | Voice                               | Private listening                               | Power on     |
| -------------------- | ---------- | ----------------------------------- | ----------------------------------- | ----------------------------------------------- | ------------ |
| **Roku** (today)     | ✅         | ✅                                  | ✅                                  | ✅                                              | ✅           |
| **Apple TV** (today) | ✅         | ✅                                  | ✅ Siri                             | ❌ (headphones pair directly)                   | ✅           |
| **Google TV**        | ✅         | ⚠️ launch by ID, no installed list | ✅ Assistant, unconfirmed           | ❌ (headphones pair directly)                   | ✅           |
| **Samsung**          | ✅         | ✅                                  | ✅ Bixby, some models               | ⚠️ existed, removed from many models after 2023 | Wake-on-LAN  |
| **LG webOS**         | ✅         | ✅                                  | ⚠️ in ThinQ, needed a Magic Remote | ⚠️ ThinQ "Share", models unclear                | Wake-on-LAN  |
| **Fire TV**          | ✅         | ✅                                  | ✅ Alexa, unconfirmed               | ❌ (headphones pair directly)                   | partial      |
| **Vizio**            | ?          | ✅                                  | ✅ push-to-talk                     | ❌                                              | ✅           |

"Unconfirmed" is from memory, not a source. "?" is unknown. Voice works on every
row regardless, through `LocalVoiceCommandBackend` (recognise on the phone, then
send keys, text or app launches). The column above is about streaming the mic to
the TV's own assistant, as Roam does for Roku and Siri.

## Suggested order

1. Google TV
2. LG webOS
3. Samsung
4. Fire TV
5. Vizio

Google TV covers the most hardware (Chromecast with Google TV, Google TV
Streamer, Nvidia Shield, and Sony, TCL, Hisense and Philips TVs). LG and Samsung
together cover most remaining smart TVs.

## Protocols

### Google TV / Android TV (Android TV Remote v2)

-   mDNS `_androidtvremote2._tcp`.
-   Pairing on port 6467: TLS with a self-signed client certificate, and the TV
    shows a 6 character hex code. Control on port 6466, length-prefixed protobuf.
-   Keys, IME text, app links, volume and power state. Newer versions of the
    proto carry voice messages.
-   No installed-app query. Ways around it:
    -   Learn apps as they are used: IME messages carry the foreground app's
        package name.
    -   Ship a list of common packages, launch with
        `market://launch?id=<package>`, and fetch icons from a Play Store lookup
        the way `AppleTVAppIcons` does by bundle ID. A missing app just fails to
        launch.
    -   ADB `pm list packages` is accurate but needs developer mode.
-   Reference: `androidtvremote2` (Python, used by Home Assistant).

### Samsung Tizen (2016 and later)

-   WebSocket `wss://<ip>:8002/api/v2/channels/samsung.remote.control`, token
    granted after a prompt on the TV.
-   `KEY_*` codes, installed apps (`ed.installedApp.get`) and launch, base64
    `SendInputString` for text, device info over REST on port 8001.
-   Reference: `samsungtvws`.
-   "Play TV sound on Phone" in SmartThings is the only Roku-style private
    listening found outside Roku. Check whether current firmware still has it
    before capturing it.

### LG webOS (SSAP)

-   SSDP `urn:lge-com:service:webos-second-screen:1`, WebSocket on port 3000
    (3001 wss on newer firmware), client key granted after a prompt on the TV.
-   App list and launch, foreground app, volume, inputs, IME `insertText`,
    toasts. A separate pointer input socket takes buttons and relative mouse
    moves, which suits the touchpad.
-   Reference: `aiowebostv`, `lgtv2`.

### Fire TV

-   mDNS `_amzn-wplay._tcp`, HTTPS on port 8080, PIN shown on the TV
    (`/v1/FireTV/pin/display`, `/v1/FireTV/pin/verify`). Navigation, media,
    text and app launch endpoints.
-   Reverse-engineered, with a static API key header. Vega OS (non-Android)
    devices may not speak it.

### Vizio SmartCast

-   HTTPS REST on port 7345 (9000 on old firmware), PIN pairing.
-   Keys, inputs, volume. App launch needs Vizio's app config catalog.
-   Reference: `pyvizio`.

### Later

-   Hisense VIDAA: MQTT over TLS on port 36669 with a client certificate taken
    from Hisense's app.
-   Sony Bravia REST/IRCC: mostly covered by Google TV, adds input switching.
-   AV receivers and soundbars (Denon/Marantz HEOS, Sonos, Yamaha MusicCast) as
    volume targets beside a TV.
-   Matter Casting: KeypadInput, ContentLauncher, ApplicationLauncher and
    MediaPlayback clusters over IP, BLE only for commissioning. Fire TV supports
    it. `connectedhomeip` has a Darwin `tv-casting-app`. Few TVs today.

## BLE

-   Emulating a Bluetooth remote is out: CoreBluetooth on iOS and macOS will not
    publish the HID service (0x1812), and Google's ATV Voice profile sits on HID.
-   Apple TV's Continuity advertisements are not readable by third-party apps.

## Watch and widgets

Samsung and LG are plain WebSockets, so `URLSessionWebSocketTask` should work on
watchOS. Google TV needs raw TLS with a client certificate over `NWConnection`,
which watchOS restricts. Compare with how the Apple TV path handles the watch
before picking the first platform.
