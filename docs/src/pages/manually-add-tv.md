---
hide_table_of_contents: true
---

import GuideStep from "@site/src/components/GuideStep"

# Manually add a TV

<GuideStep screen="network" example="About · Example" ip="IP Address" gateway="Gateway">

## 1. Find your Roku’s IP address

On your Roku, go to **Settings** > **Network** > **About**. Use the number next to **IP address**. The gateway belongs to your router.

No remote? Check the list of connected devices in your router’s app or admin page.

</GuideStep>

<GuideStep screen="settings" alt="The plus button beside the devices in Roam settings">

## 2. Open Roam settings

On iPhone or iPad, tap **+** in Roam’s **Settings**. On Mac, click **Add a device manually** under **Devices**.

</GuideStep>

<GuideStep screen="add" alt="The IP Address field on the Add Device screen">

## 3. Enter the address

Type all four numbers, including the dots, in **IP Address**. Use the address on your own Roku. Roam connects and adds it automatically.

</GuideStep>

## If Roam still can’t connect

-   [WatchOS ONLY]: Please go to **Settings -> System -> Advanced System Settings -> Control by mobile apps** and make sure it is set to **Permissive**
-   Make sure your iOS device is connected to the same WiFi network as your Roku TV
-   Make sure your TV is turned on
-   Make sure Local Network Permissions is enabled for Roam (or disable and re-enable it if it is already enabled)
    -   On macOS: Go to System Settings -> Privacy and Security -> Local Network -> Roam
    -   On iOS: Go to Settings -> Apps -> Roam -> Local Network
-   If your home network configuration changed and a previously working device stopped working, delete the saved device from Roam and scan for it again
-   If the Roku is not connected to WiFi and you do not have a physical remote, follow Roku's mobile app connection steps here: [https://support.roku.com/article/115001480188](https://support.roku.com/article/115001480188)
-   See additional possibilities here [https://support.roku.com/article/115001480188](https://support.roku.com/article/115001480188)

## What if I have a complicated network/VPN setup? What protocols does this app use?

-   Roam uses several different protocols to communicate with the TV
    -   TCP (HTTP/Websockets) on port 8060 for sending commands to the TV and querying device state
    -   WOL magic packet (UDP multicast to address 255.255.255.255) to wake up the TV from deep sleep
    -   RDP (UDP) on port 6970 for the headphones mode audio stream
-   All Roku TV's use port 8060 and there is no way to change this on the TV side. But if you have some kind of port forwarding setup and want to use a different outgoing port from Roam, it is possible. You just need to enter `[IP]:[Port]` into the "Ip Address" field instead of just `[IP]`. For example, enter `192.168.8.242:8061` and the port `8061` will be used.
