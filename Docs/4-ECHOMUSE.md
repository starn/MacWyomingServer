# EchoMuse Controller setup

The controller lets Home Assistant discover each Echo Dot as an ESPHome voice
satellite. The Dot detects its wake word locally. Home Assistant runs its Assist
pipeline and streams the reply over the same ESPHome connection. WyomingServer
plays that reply on the Dot that started the turn.

Select the Wyoming speech-to-text or text-to-speech provider in the Assist
pipeline if you want Home Assistant to use this app for that processing.

## Configure the connection

1. Open **Wyoming Server → Settings → EchoMuse Controller**. Choose **TLS** for
   Dots already paired with your original EchoMuse controller. Import its
   `server.pem` and `server.key` from `data/tls`. A previously imported PKCS#12
   identity also works. Leave the TLS port at `8770`.
2. For Dots configured for plain WebSocket, choose **Unencrypted LAN** and use
   port `8767`. The controller associates each Dot with its IPv4 address, so a
   DHCP reservation helps keep the address stable. Audio is unencrypted on this
   connection.
3. Apply the settings, enable the EchoMuse controller, and start WyomingServer.
   It advertises via Bonjour. Stop the old controller when switching the Dots
   over. Dots with a static server list try that list before Bonjour.

A Dot that still has a paired CA requires TLS. To make an existing Dot use plain
WebSocket, back up `/data/local/etc/echomuse/ca.pem` and
`/data/local/etc/echomuse/token` outside their active paths before reconnecting
it. For a static plain connection, use the Mac's LAN address, port `8767`, and
TLS port `0`.

## Add each Echo Dot to Home Assistant

1. When a Dot connects, WyomingServer registers it and creates a distinct
   ESPHome satellite. A TLS Dot must already be paired and present its stored
   token. A Dot using plain WebSocket is associated with its LAN IPv4 address.
2. The **Home Assistant Setup** window shows this Mac's LAN address and the
   ESPHome port WyomingServer assigned to the Dot. Open **Home Assistant →
   Settings → Devices & services → ESPHome → Add device**. Enter the Mac's IP in
   **Host** and the assigned ESPHome port in **Port**.
3. WyomingServer also advertises each satellite through Bonjour. If Home
   Assistant lists the satellite under **Discovered**, click **Add** there to
   use the advertised host and port.
4. New ESPHome associations use the unencrypted native API on the local network
   and require no key. Home Assistant entries that already use an ESPHome key
   can continue using their encrypted connection.

In **Wyoming Server → Settings → EchoMuse Controller → Echo Dots**, reopen the
setup window or remove a Dot. A removed Dot can register again automatically
when it reconnects and will reuse its ESPHome port.

The Bluetooth proxy, timers, media player, and firmware provisioning features
of upstream EchoMuse are outside this voice bridge. Home Assistant initiates the
ESPHome connections, so WyomingServer needs no Home Assistant host, access
token, or pipeline setting. The voice bridge starts one turn at a time and
accepts the first ready Dot to report a wake.

## Verify

In **Logs**, look for **Echo Dot registered**, **wake word ready on the Echo
Dot**, and **Home Assistant subscribed to voice**. Say the wake word and a
command. The logs show microphone audio received and reply delivery without
recording conversations or credentials.

If the Dot does not register, check its controller address and the settings
for the transport you selected. If Home Assistant does not discover a satellite, add it by host and
ESPHome port. Leave the EchoMuse TLS port for the Echo Dots.

## Wake word models and LED colors

In **EchoMuse Controller → Echo Dots**, use **Import Wake Word Model…** on
the Dot you want to change. Select an OpenWakeWord ONNX classifier up to
20 MB. The Dot must be connected, listening locally, and running firmware
that reports its wake word configuration. The import uses the ONNX Runtime
and shared feature models already on the Dot. WyomingServer verifies the
transfer before selecting the model and reapplies the selection after a
reconnect. If the Dot reports that local detection failed, WyomingServer
reapplies the previous model.

Open **All Echo Dots Parameters…** above the device list to set the listening,
processing, and reply colors, wake detection, sensitivity, confirmation beep,
speaker volume, microphone gain, and echo cancellation. **Apply to All Dots**
saves the settings and sends them to the connected Dots. Saved settings are
reapplied when a Dot reconnects.

**Install Wake Word Model on All Dots…** sends one classifier to each Dot
that is ready. The window lists any Dot that could not install it so you can
retry when it is connected.

[EchoMuse quickstart](https://github.com/wilbowes/EchoMuse/blob/main/docs/quickstart.md) ·
[Home Assistant ESPHome integration](https://www.home-assistant.io/integrations/esphome/)
