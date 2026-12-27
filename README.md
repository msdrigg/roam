# Roam

Roam is a hybrid remote for Roku and Apple TV, with more to come. It’s free and has no ads.

<img src="./docs/static/img/roam-icon.png" alt="Roam app icon" width="240">

## Features

*   Runs on Mac, iPhone, iPad, Apple Watch and Vision Pro
*   Keyboard shortcuts on Mac, plus keyboard and volume button control on iPhone and iPad
*   Control your TV with Shortcuts, widgets or Siri without opening the app
*   Private listening on Mac, iPhone, iPad, Apple Watch and Vision Pro (play the audio from your TV through your headphones)
*   Voice search: say what you want to watch, or a command like "open Netflix" or "volume up"
*   A `roam` command line tool on Mac, for scripts and automation
*   Finds Roku devices on your local network as soon as you open the app
*   Built with Apple's native SwiftUI design system
*   Small download (8 MB on iPhone, 6 MB on Mac) and opens instantly

![Roam on iPhone and Mac](./docs/static/img/screenshots.png)

## Voice Search

Tap the microphone and say what you want. Roam handles voice in one of two ways:

*   **The TV's own voice search.** If your network routes the Roku's Wi-Fi Direct
    address (`172.29.243.225`) to the TV, Roam acts as a Wi-Fi voice remote. It
    holds Search and streams the microphone to the TV, and the TV recognises the
    command and carries it out, just as it would for a Roku voice remote. The TV's
    settings page in Roam explains how to set up the route. On a Mac it gives you a
    command you can copy; for every device on your network, add a static route on
    your router instead.
*   **On-device recognition.** Without that route, Roam transcribes speech on your
    device with Apple's `SpeechAnalyzer`. Nothing leaves the device, and there is no
    speech permission prompt. The language model downloads once. Roam then
    understands remote keys ("home", "go back", "mute", "volume up", "turn off the
    TV"), playback ("pause", "resume", "rewind", "fast forward") and opening apps
    ("open Netflix", which tolerates near misses like "Netflicks"). Anything else
    becomes a Roku search for what you said.

Roam probes for the TV route at the start of each command, and falls back to
on-device recognition if the TV doesn't answer.

## Private Listening

Headphones mode plays the TV's audio on your device, and the TV mutes its own
speakers while it runs. When the TV supports it, Roam uses Roku's low-latency
"mobile SAS" stream, the same one the official Roku app uses. That stream
recovers lost packets with forward error correction and keeps the audio in sync
with the picture. Otherwise Roam falls back to the RTP audio stream. On Apple Watch the
audio is relayed through your iPhone.

The mobile SAS receiver is its own Swift package,
[swift-roku-sas](https://github.com/msdrigg/swift-roku-sas) (GPLv3), if you want to
use it in your own app.

## Command Line (Mac)

Roam.app includes a `roam` command for controlling a Roku from Terminal, shell
scripts or other tools. To install it:

```sh
sudo ln -sf /Applications/Roam.app/Contents/MacOS/Roam /usr/local/bin/roam
```

It uses the devices you saved in Roam and defaults to the one selected in the
app. Choose another with `-d <name|id|ip>` or `$ROAM_DEVICE`.

```sh
roam scan                          # find devices on the network and save them
roam home                          # press a key (`roam keys` lists them)
roam press down:3 select           # several keys, with repeats
roam launch YouTube --wait         # launch a channel by name or id
roam search "lofi beats"           # open Roku search with a query
roam type "hello" --enter          # type into the open text field
roam open https://youtu.be/...     # open a streaming link in its channel
roam volume set 15                 # step to a volume and check it (Roku TVs)
roam power on; roam input hdmi2
roam status                        # power, app, player, volume and text field at once
roam watch --until power-mode-changed   # print TV events until the TV turns on or off
roam headphones                    # private listening through the Mac until Ctrl-C
roam headphones --out wav > tv.wav # record the TV's audio
roam ecp query-tv-active-channel   # send any ECP request
```

*   **Batches** run several commands over one connection:
    `roam batch "home; wait 2s; launch YouTube --wait"`, or a script on stdin with
    `roam batch < script.txt`. A failure stops the batch unless you pass `-k`.
*   **`--json`** prints one JSON object per command (`{"command","ok","result"|"error"}`),
    so other programs can parse the output.
*   **Exit status** is 0 for success, 1 if a command failed, 2 for a usage error
    and 3 if the device can't be found or reached.
*   Roam is sandboxed, so the CLI can't open files by path. Use shell redirection
    instead, as in the batch and `headphones --out` examples above.

Run `roam help` for the full reference.

## How to Use

*   Open `Roam.xcodeproj` in Xcode 26 or later
*   Run on iOS, iPadOS, macOS, watchOS or visionOS

**_OR_**

*   Download it on the App Store [here](https://apps.apple.com/us/app/roam/6469834197)

## Read More

*   Blog post announcing Roam [here](https://scottdriggers.com/blog/roam-roku-remote)
*   Blog post on how I built Roam [here](https://scottdriggers.com/blog/how-i-built-roam/)
*   Blog post about the in app developer chat [here](https://scottdriggers.com/blog/discord-based-in-app-messaging)

## License

&copy; 2023 to 2026 Scott Driggers. All rights reserved.

Roam used to be open source under MIT or Apache 2.0. I changed that after
someone copied the entire app, put a $3 a week subscription in front of it,
and published it without even changing my support email. I spent a while
answering support emails from their paying customers until I got the other
developer to take it down.

Roam is now **source available**, not open source. It is licensed under the
[PolyForm Noncommercial License 1.0.0](https://polyformproject.org/licenses/noncommercial/1.0.0)
([`LICENSE.txt`](LICENSE.txt)):

*   **Free for any noncommercial purpose.** You may use, modify, distribute, and
    build on Roam for noncommercial use (personal projects, research, education,
    and noncommercial organizations), as long as you keep the `Required Notice:`
    copyright line and a copy of the license with any copies you share.
*   **Commercial use requires a separate license.** The PolyForm Noncommercial
    license does not grant any commercial use. Publishing an app based on Roam,
    redistributing it commercially, or any for profit use requires a separate
    commercial license (which may carry a fee or royalty). To get one, contact
    **scott@msd3.io**.
*   **The protocol code is free to use, even commercially.** If you want to use
    any of Roam's protocol code (the code that talks to Roku devices), email
    **roam@scottdriggers.com** and I will give you written permission to use it for free,
    including in commercial projects.

Third party components bundled with Roam remain under their own licenses. The
"Roam" name, logo, and icon are trademarks of Scott Driggers and are not
licensed for reuse.

The SPDX license identifier for this project is `PolyForm-Noncommercial-1.0.0`.
