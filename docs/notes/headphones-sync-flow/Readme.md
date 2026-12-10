# Headphones mode sync flow

A guided calibration flow for headphones mode latency, so audio on the phone
lines up with the picture on the TV.

-   The phone plays a short audio cue (click or beep) and flashes its screen
    at the same moment, repeated a few times
-   The user adjusts an offset until the sound in their headphones lines up
    with what they see, then saves it per device
-   Possible extension: use the camera pointed at the TV to measure the offset
    automatically (a user requested camera-based syncing)
-   Related: the headphones mode sync regression and the nextPacket timing
    notes in `../next-packet-timing`
