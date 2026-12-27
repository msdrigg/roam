---
hide_table_of_contents: true
---

import GuideStep from "@site/src/components/GuideStep"

# Manu-manong Pagdaragdag ng TV

<GuideStep screen="network" example="About · Halimbawa" ip="IP Address" gateway="Gateway">

## 1. Hanapin ang IP Address ng iyong TV

Buksan ang iyong TV at pumunta sa **Settings** > **Network** > **About**. Gamitin ang **IP address** ng Roku. Ang gateway ay para sa router.

Kung wala kang pisikal na remote o ibang paraan para makontrol ang TV, tingnan ang admin interface ng iyong home router o ang DHCP client list para makita ang IP address ng Roku.

</GuideStep>

<GuideStep screen="settings" alt="Button na plus sa mga setting ng Roam">

## 2. Buksan ang mga setting ng Roam

Sa iPhone o iPad, i-tap ang **+** sa mga setting ng Roam. Sa Mac, i-click ang **Manu-manong magdagdag ng aparato** sa **Mga Device**.

</GuideStep>

<GuideStep screen="add" alt="Field ng IP address sa pagdagdag ng device">

## 3. Ilagay ang address

Sa **IP Address**, ilagay ang apat na numero sa Roku kasama ang mga tuldok. Awtomatikong kokonekta ang Roam at idaragdag ang device.

</GuideStep>

## Paano kung manu-manong mo nang naidagdag ang TV pero hindi pa rin makakonekta ang Roam o hindi gumagana nang tama ang koneksyon?

Kung hindi pa rin makontrol ng Roam ang iyong Roku, subukan ang sumusunod na mga hakbang

-   [WatchOS LAMANG]: Pumunta sa **Settings -> System -> Advanced System Settings -> Control by mobile apps** at tiyaking naka-set ito sa **Permissive**
-   Siguraduhin na ang iyong iOS device ay nakakonekta sa parehong WiFi network ng iyong Roku TV
-   Siguraduhing naka-on ang iyong TV
-   Siguraduhing naka-enable ang Local Network Permissions para sa Roam (o i-disable at i-enable ulit kung naka-enable na)
    -   Sa macOS: Pumunta sa System Settings -> Privacy and Security -> Local Network -> Roam
    -   Sa iOS: Pumunta sa Settings -> Apps -> Roam -> Local Network
-   Kung nagbago ang configuration ng iyong home network at biglang hindi na gumagana ang dating gumaganang device, tanggalin muna ito mula sa Roam at i-scan muli
-   Kung hindi nakakonekta sa WiFi ang Roku at wala kang pisikal na remote, sundan ang step sa mobile app ng Roku dito: [https://support.roku.com/article/115001480188](https://support.roku.com/article/115001480188)
-   Tingnan pa ang iba pang posibleng solusyon dito [https://support.roku.com/article/115001480188](https://support.roku.com/article/115001480188)

## Paano kung komplikado ang setup ng network/VPN ko? Anong mga protocol ang ginagamit ng app na ito?

-   Gumagamit ang Roam ng iba’t ibang protocol para makipag-ugnayan sa TV
    -   TCP (HTTP/Websockets) sa port 8060 para magpadala ng commands sa TV at i-query ang device state
    -   WOL magic packet (UDP multicast sa address 255.255.255.255) para gisingin ang TV mula sa deep sleep
    -   RDP (UDP) sa port 6970 para sa headphones mode audio stream
-   Lahat ng Roku TV ay gumagamit ng port 8060 at walang paraan para palitan ito sa TV side. Ngunit kung may port forwarding setup ka at gustong gumamit ng ibang outgoing port mula sa Roam, posible ito. Kailangan lang ilagay ang `[IP]:[Port]` sa "Ip Address" field imbes na purong `[IP]` lang. Halimbawa, ilagay ang `192.168.8.242:8061` at ang port na `8061` ang gagamitin.