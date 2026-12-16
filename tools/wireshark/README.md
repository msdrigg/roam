# Wireshark dissectors for Roku protocols

Lua dissectors for the Roku protocols Roam talks to, or has reverse
engineered. Written against Wireshark 4.6 (Lua 5.4).

| File | Protocol | Filter | Transport |
|---|---|---|---|
| `roku_ecp2.lua` | ECP-2 `ecp-session` WebSocket | `rokuecp2` | TCP 8060, WebSocket subprotocol `ecp-2` |
| `roku_sas.lua` | Mobile SAS private listening (SimpleAudioV2) | `rokusas` | UDP, phone's ephemeral port |
| `roku_wifi_remote.lua` | Wi-Fi remote link (keys, mic audio) | `rokuwr` | UDP 7700 |

The protocol write-ups they follow are in the private
`msdrigg/reverse-engineering` repo, under `roku/`:
`notes/ecp-session-protocol.md`, `notes/wifi-remote-udp-7700.md`,
`notes/udp7700-native-audit.md` and
`analysis/2026-12-01-mobile-sas-voice-watch/{session,data}/SPEC.md`.

## Install

Symlink into the personal Lua plugin folder (`tshark -G folders` shows it).
From this folder:

```sh
mkdir -p ~/.local/lib/wireshark/plugins
ln -sf "$PWD"/roku_*.lua ~/.local/lib/wireshark/plugins/
```

Or load them for one run:

```sh
tshark -X lua_script:roku_ecp2.lua -X lua_script:roku_sas.lua \
       -X lua_script:roku_wifi_remote.lua -r capture.pcap
```

They work independently, but load `roku_ecp2.lua` and `roku_sas.lua`
together: ECP's `set-audio-output` tells the SAS dissector which endpoint
is the phone.

## What each one does

### `roku_ecp2.lua`

- Registers TCP 8060 as HTTP so the WebSocket upgrade is followed, then claims
  WebSocket messages for subprotocol `ecp-2` (with port 8060 as a fallback).
- Shows request, response and notify messages with names, ids and status.
  `param-*` values appear as `rokuecp2.param.name` / `.value`.
- Pairs each request with its response by `request-id` per TCP stream, and
  shows the response time.
- Decodes base64 `content-data` into a separate tab and passes it to the
  XML or JSON dissector.
- Decodes the JSON carried inside string parameters (`param-events`,
  `param-intent`, `param-client-info`) into its own tab. For
  `send-voice-events`, the Info column lists the event names and intents
  (for example `device_implemented(core.launch)`).
- Authentication: links `authenticate` to the challenge notify and labels
  the method (`client-id` or `jwt`). A JWT response is unmasked into the
  token plus its header and claims. Unmasking needs the device serial. Set
  it under Preferences > Protocols > ROKUECP2, or let the dissector learn it
  from `<serial-number>` in a device-info response. The official app queries
  device-info after authenticating, so use two passes (`tshark -2`; the GUI
  re-dissects on click).
- `ecs-microphone-event`: shows the decoded PCM length and duration.
- `set-audio-output`: `mobile-sas` passes the phone's IP and port to
  `roku_sas.lua`. `datagram` maps UDP 6970 to RTP and the payload type
  (97) to Opus.
- Several WebSocket messages in one TCP segment are joined with ` | ` in the
  Info column.

Useful filters: `rokuecp2.request == "key-press"`,
`rokuecp2.status_code >= 400`, `rokuecp2.voice.events contains "core.launch"`,
`rokuecp2.time > 0.2`.

### `roku_sas.lua`

- Data packets (TV to phone): version, network/audio packet numbers, header
  presence bitmap, AudioHeader (48 kHz timestamp, stream id, frame units,
  flags), Opus payload (passed to Wireshark's Opus dissector), SyncHeader
  entries (offset, rate in 0.1 ppm, receiver id; `unsynced` for -2^47),
  DirectFec and GroupFec headers with the list of source packets.
- Status packets (phone to TV): link and audio ack windows with the missing
  packet numbers listed, AudioStatus, AudioTiming (age in ms, triggering
  packet), FecStatus, and FecRetry (NACK) with the requested packets.
  Keepalives are flagged with `rokusas.keepalive`.
- Header ids use the library's numbering (7 per presence byte: 9 =
  GroupFec, 13 = DirectFec, 7 = FecRetry). The data spec's 8k+j numbering
  calls these 10, 14 and 8.
- Detection: endpoints learned from ECP, a port range preference, and a UDP
  heuristic that only claims datagrams parsing exactly to the last byte.
  You can turn the heuristic off in Analyze > Enabled Protocols.

Useful filters: `rokusas.retry.count`, `rokusas.fec.format > 5` (extra FEC
sent after a NACK), `rokusas.sync.unsynced`, `rokusas.keepalive == 1`,
`rokusas.audio_rx.lost > 0`.

Opus extraction to a playable file is not done here. The reverse-engineering
repo's `sas_parse.py --ogg` does it.

### `roku_wifi_remote.lua`

- 18-byte header (length, remote MAC, type, sequence, cipher selector).
  Direction comes from the type: 0x1000 to 0x2fff are device to remote.
- Payloads: version (firmware, serial, chip id, feature bits with voice /
  headphone / swap / hands-free flags, V1 and V2 forms), key (code names,
  repeat flag), battery, signal, stats, awake, time, log lines, keep-awake,
  accelerometer, mic audio (duration, peak), report requests, host MAC,
  mic start/stop, set time, host version.
- Matches acks to the message they acknowledge (by remote IP and sequence).
- Expert info covers the findings in `udp7700-native-audit.md`: header-only
  or short payloads the 9.4 handlers read past, length field larger than
  the datagram, strings not terminated within their field, and cipher
  selectors other than 0 or 1.

Pull microphone audio out of a capture:

```sh
tshark -r cap.pcap -X lua_script:roku_wifi_remote.lua -Y 'rokuwr.type == 0x3001' \
       -T fields -e rokuwr.audio | xxd -r -p > mic.raw
ffmpeg -f s16le -ar 16000 -ac 1 -i mic.raw mic.wav
```

The link runs on the device's Wi-Fi Direct address (`172.29.243.225`).
A Mac reaches it through the host route in the notes, so a capture on that
Mac sees this traffic.

## Testing

Checked with `tshark -2` against the official-app captures kept in the
reverse-engineering repo (not committed here). There were no Lua errors and
no heuristic matches on non-SAS traffic.

- A 2026 capture (app 14.3.0, Roku OS 16.0.4): 4,346 TV and 2,967 phone SAS
  datagrams, the same totals as the session spec. Its JWT authenticate
  unmasks to the claims recorded in the notes.
- A 2024 capture: 7,057 data and 1,447 status datagrams, the same totals as
  the data spec.

No capture of UDP 7700 exists, so `test/make_udp7700_pcap.py` builds one.
It follows the live session sequence from the notes and adds malformed
cases:

```sh
python3 -I test/make_udp7700_pcap.py /tmp/u7700.pcap
tshark -X lua_script:roku_wifi_remote.lua -r /tmp/u7700.pcap
```

## Not covered

- Plain HTTP ECP (`/keypress`, `/query/*`). Wireshark's HTTP and XML
  dissectors handle it once port 8060 is HTTP, which `roku_ecp2.lua` sets.
- SSDP discovery (`roku:ecp`) and Wake-on-LAN. Wireshark handles both.
- Port 8061 (mutual TLS) and the cloud voice service (HTTPS). Both are
  encrypted.
- The Thrift `MicrophoneService` on TCP 14526 (9.4 only, never seen
  listening).
