---
hide_table_of_contents: true
---

import GuideStep from "@site/src/components/GuideStep"

# Aggiunta manuale di una TV

<GuideStep screen="network" example="Informazioni · Esempio" ip="Indirizzo IP" gateway="Gateway">

## 1. Trova l'indirizzo IP della tua TV

Accendi la TV e vai su **Impostazioni** > **Rete** > **Informazioni**. Usa l’**indirizzo IP** del Roku. Il gateway è il router.

Se non hai un telecomando fisico o un altro modo per controllare la TV, controlla invece l'interfaccia di amministrazione del tuo router di casa o l'elenco dei client DHCP per trovare l'indirizzo IP della Roku.

</GuideStep>

<GuideStep screen="settings" alt="Pulsante più nelle impostazioni di Roam">

## 2. Apri le impostazioni di Roam

Su iPhone o iPad, tocca **+** nelle impostazioni di Roam. Sul Mac, fai clic su **Aggiungi un dispositivo manualmente** in **Dispositivi**.

</GuideStep>

<GuideStep screen="add" alt="Campo per l’indirizzo IP nella schermata di aggiunta del dispositivo">

## 3. Inserisci l’indirizzo

In **Indirizzo IP**, digita i quattro numeri visualizzati sul Roku, separati dai punti. Roam si connette e aggiunge automaticamente il dispositivo.

</GuideStep>

## Cosa succede se aggiungi manualmente la TV ma Roam non riesce comunque a connettersi o la connessione non funziona correttamente?

Se Roam non riesce ancora a controllare la tua Roku, prova questi passaggi

-   [Solo WatchOS]: Vai su **Impostazioni -> Sistema -> Impostazioni avanzate di sistema -> Controllo tramite app mobili** e assicurati che sia impostato su **Permissivo**
-   Assicurati che il tuo dispositivo iOS sia connesso alla stessa rete WiFi della tua Roku TV
-   Assicurati che la TV sia accesa
-   Assicurati che i permessi per la rete locale siano abilitati per Roam (oppure disabilita e riabilita se già abilitato)
    -   Su macOS: Vai su Impostazioni di Sistema -> Privacy e Sicurezza -> Rete Locale -> Roam
    -   Su iOS: Vai su Impostazioni -> App -> Roam -> Rete Locale
-   Se la configurazione della rete domestica è cambiata e un dispositivo che funzionava non funziona più, elimina il dispositivo salvato da Roam e cercalo di nuovo
-   Se la Roku non è connessa al WiFi e non hai un telecomando fisico, segui i passaggi per la connessione tramite app mobile Roku qui: [https://support.roku.com/article/115001480188](https://support.roku.com/article/115001480188)
-   Consulta altre possibili soluzioni qui [https://support.roku.com/article/115001480188](https://support.roku.com/article/115001480188)

## E se ho una configurazione di rete/VPN complessa? Quali protocolli utilizza questa app?

-   Roam utilizza diversi protocolli per comunicare con la TV
    -   TCP (HTTP/Websocket) sulla porta 8060 per inviare comandi alla TV e verificare lo stato del dispositivo
    -   Pacchetto magico WOL (UDP multicast all’indirizzo 255.255.255.255) per riattivare la TV dalla modalità deep sleep
    -   RDP (UDP) sulla porta 6970 per lo streaming audio della modalità cuffie
-   Tutte le Roku TV usano la porta 8060 e non è possibile modificarla lato TV. Ma se hai una configurazione di port forwarding e vuoi usare una porta diversa in uscita da Roam, è possibile. È sufficiente inserire `[IP]:[Port]` nel campo "Indirizzo IP" invece di solo `[IP]`. Ad esempio, inserisci `192.168.8.242:8061` e verrà utilizzata la porta `8061`.