---
hide_table_of_contents: true
---

import GuideStep from "@site/src/components/GuideStep"

# Adicionar uma TV Manualmente

<GuideStep screen="network" example="Sobre · Exemplo" ip="Endereço IP" gateway="Gateway">

## 1. Encontre o Endereço IP da sua TV

Ligue a sua TV e navegue até **Definições** > **Rede** > **Sobre**. Use o **endereço IP** do Roku. O gateway é o seu router.

Se não tiver um comando físico ou outra forma de controlar a TV, verifique a interface de administração do seu router doméstico ou a lista de clientes DHCP para encontrar o endereço IP da Roku.

</GuideStep>

<GuideStep screen="settings" alt="Botão de mais nas definições do Roam">

## 2. Abra as definições do Roam

No iPhone ou iPad, toque em **+** nas definições do Roam. No Mac, clique em **Adicionar um dispositivo manualmente** em **Dispositivos**.

</GuideStep>

<GuideStep screen="add" alt="Campo do endereço IP ao adicionar um dispositivo">

## 3. Introduza o endereço

Em **Endereço IP**, escreva os quatro números apresentados no Roku, separados por pontos. O Roam liga-se e adiciona o dispositivo automaticamente.

</GuideStep>

## E se adicionar a TV manualmente, mas o Roam continuar sem conseguir conectar ou a ligação não funcionar corretamente?

Se o Roam continuar sem conseguir controlar a sua Roku, por favor tente os seguintes passos

-   [WatchOS APENAS]: Vá a **Definições -> Sistema -> Definições Avançadas do Sistema -> Controlo por apps móveis** e certifique-se de que está definido como **Permissivo**
-   Certifique-se de que o seu dispositivo iOS está ligado à mesma rede Wi-Fi que a sua Roku TV
-   Certifique-se de que a sua TV está ligada
-   Certifique-se de que a Permissão de Rede Local está ativada para o Roam (ou desative e volte a ativar, caso já esteja ativa)
    -   No macOS: Vá a Definições do Sistema -> Privacidade e Segurança -> Rede Local -> Roam
    -   No iOS: Vá a Definições -> Apps -> Roam -> Rede Local
-   Se a configuração da sua rede doméstica mudou e um dispositivo que antes funcionava deixou de funcionar, elimine o dispositivo guardado do Roam e procure-o novamente
-   Se a Roku não estiver ligada ao Wi-Fi e não tiver um comando físico, siga os passos de ligação para a app móvel da Roku aqui: [https://support.roku.com/article/115001480188](https://support.roku.com/article/115001480188)
-   Veja mais possibilidades aqui [https://support.roku.com/article/115001480188](https://support.roku.com/article/115001480188)

## E se eu tiver uma configuração de rede/VPN complicada? Que protocolos utiliza esta app?

-   O Roam utiliza vários protocolos para comunicar com a TV
    -   TCP (HTTP/Websockets) na porta 8060 para enviar comandos para a TV e consultar o estado do dispositivo
    -   Pacote mágico WOL (UDP multicast para o endereço 255.255.255.255) para acordar a TV do modo de suspensão profunda
    -   RDP (UDP) na porta 6970 para o stream de áudio no modo auscultadores
-   Todas as Roku TVs usam a porta 8060 e não existe forma de alterar isso no lado da TV. Mas se tiver algum tipo de encaminhamento de portas configurado e quiser usar uma porta de saída diferente a partir do Roam, é possível. Só precisa de inserir `[IP]:[Porta]` no campo "Endereço IP" em vez de apenas `[IP]`. Por exemplo, insira `192.168.8.242:8061` e será usada a porta `8061`.