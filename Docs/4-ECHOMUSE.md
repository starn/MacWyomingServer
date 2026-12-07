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

The Bluetooth proxy, media player, and firmware provisioning features
of upstream EchoMuse are outside this voice bridge. Home Assistant initiates the
ESPHome connections, so WyomingServer needs no Home Assistant host, access
token, or pipeline setting. The voice bridge starts one turn at a time and
accepts the first ready Dot to report a wake.

## Verify

In **Logs**, look for **Echo Dot registered**, **wake word ready on the Echo
Dot**, and **Home Assistant subscribed to voice**. Say the wake word and a
command. The logs show microphone audio received and reply delivery without
recording conversations or credentials.

At association, **Logs** shows the firmware version and capabilities
reported by each Dot, the settings WyomingServer sends, and its own silence
threshold. `dot_setting` means WyomingServer sent no override for that field.
The Dot's reported listening state and any button events it sends appear as
separate lines. The settings sent are not a readback of the Dot's full configuration.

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

Under **End of Speech → Silence threshold**, WyomingServer controls which
microphone frames count as silence during voice commands. The default is
approximately −44 dBFS. Raise the threshold toward 0 to let more background
noise count as silence. Lower it if quiet speech gets cut off. **Apply to All
Dots** saves the threshold on the Mac and uses it from the next command.
**Reset Silence Threshold** restores the default when you apply the change.
**Audio → Noise suppression** adds adaptive filtering of steady background
noise on the Mac before transcription and its silence detector. It is off by
default and does not change the Dot's wake-word detector. Under **End of
Speech**, **Maximum speech duration** limits a wake command to 5–25 seconds
from opening the microphone (25 seconds by default). Button turns and
clarifications can end sooner under their existing 15-second cap.
**Maximum silence after speech** controls how long WyomingServer waits
after a wake-word command. It defaults to 1.2 seconds and can be set from
0.4 to 2.5 seconds. Use a longer interval if natural pauses cut off commands.

**Install Wake Word Model on All Dots…** sends one classifier to each Dot
that is ready. The window lists any Dot that could not install it so you can
retry when it is connected.

[EchoMuse quickstart](https://github.com/wilbowes/EchoMuse/blob/main/docs/quickstart.md) ·
[Home Assistant ESPHome integration](https://www.home-assistant.io/integrations/esphome/)

## Local timers and alarms

Open **Timers & Alarms…** from the macOS menu bar. Choose a Dot and add a timer
(up to 30 days), a one-time alarm, or a weekly alarm. Names are optional. The
window shows countdowns, upcoming dates, and active rings. The row actions can
cancel timers, delete schedules, and enable or disable alarms. An active ring
can be stopped or snoozed for five minutes. A connected Dot can still be busy
with a conversation or a firmware model transfer.

For voice control, select French or English and install the matching Apple
speech model in **Settings**. Say the Dot's wake word before the command. If the
Dot asks a question, wait for the listening ring and answer directly, for
example “demain à 7 heures.” You can also give the days and time in separate
answers. After “réveille-moi,” say “lundi, mardi et jeudi,” then give the time
when asked. A list of distinct weekdays sets a weekly recurrence. A single
weekday, such as “vendredi,” sets a one-time alarm for the next matching day
and time. Say “chaque vendredi” for a weekly alarm. The Dot opens a short,
speech-gated capture after playing each question. If that window closes, say
the wake word and your answer while the clarification is still pending.
Local commands operate on the Dot that received them. The all-alarms
command lists stored alarms by Dot, including offline Dots. Deleting all alarms includes disabled alarms and
clears any outstanding snoozes for those alarms. Timers are unaffected.
When more than one timer matches, choose a listed number or a unique name
within 35 seconds. If nothing is ringing, a standalone “stop” can go to Assist.

| Français | English |
| --- | --- |
| Mets un minuteur de cinq minutes. | Set a timer for five minutes. |
| Mets un minuteur de 30 secondes. | Set a timer for 30 seconds. |
| Mets un minuteur d’une heure et demie. | Set a timer for one hour and thirty minutes. |
| Mets une alarme demain à 7 heures. | Set an alarm for tomorrow at 7 am. |
| Mets un réveil demain à 7 heures. Réveille-moi demain à 7 heures. | Set an alarm for tomorrow at 7 am. |
| Mets une alarme tous les lundis et mercredis à 7 heures. | Set an alarm every Monday and Wednesday at 7 am. |
| Liste mes alarmes. | List my alarms. |
| Liste toutes mes alarmes. | List all my alarms. |
| Combien de temps reste-t-il au minuteur ? | How much time is left on the timer? |
| Annule le minuteur. | Cancel the timer. |
| Supprime toutes mes alarmes. | Delete all my alarms. |
| Arrête. | Stop. |
| Reporte de dix minutes. | Snooze for ten minutes. |

Use **aujourd’hui** or **demain**, or give an explicit date in the form
`YYYY-MM-DD`. Say AM or PM with a 12-hour English time. To name a schedule, add
`nommé Thé` or `named Tea` to the creation command. The UI can enter any
future date and time directly.

### Voice routing

With a supported and installed model, WyomingServer starts on-device
transcription at wake, even when Home Assistant is disconnected. It keeps
the original 16 kHz microphone stream in memory until the command is
classified. At activation the controller opens the ESPHome Assist session
when available so Home Assistant can report the satellite as listening.
Recognized local commands and clarification requests use the local engine
and the Dot's speaker. The controller cancels the Assist session for a local
command before sending any microphone audio. For other commands it replays
the buffered audio into the Assist session at up to four times real time and
uses the usual Assist reply. For commands ended by the Mac's silence
detector, the replay retains at least 320 ms of the detected silence at the
end where available. It keeps the original sample rate and the pauses inside
the command. This requires no Home Assistant changes.
Assist may transcribe the audio a second time. With other languages or no
installed model, the controller uses direct Assist streaming. A transcription
failure or timeout also falls back to Assist when it is available.

The Dot can end capture itself. Otherwise the Mac closes its microphone gate
after the configured pause following speech, after five seconds of quiet
without speech, or at the configured capture limit. Local routing
adds an eight-second timeout for final transcription after capture. Automatic
clarification answers stay on the Mac. The Dot ends this capture when speech
ends or after about five seconds without speech, and the Mac enforces a
15-second capture limit. Buffered microphone audio and recognized text are
transient.

### Delivery and recovery

WyomingServer saves schedules, their stable Dot IDs, deadlines, and
occurrences in a versioned JSON file in its Application Support directory.
Updates are atomic. Timers keep their original absolute deadline after a
restart. Weekly alarms retain their original time zone and civil time.
During a spring-forward gap the occurrence shifts forward by the gap
(for example, 02:30 becomes 03:30). During a fall-back overlap it uses the
first occurrence of that civil time. A snooze moves only the current
occurrence.

The Mac must be running WyomingServer, awake, and able to reach the Dot for
an on-time ring. After sleep, restart, or reconnection, a pending occurrence
can ring up to ten minutes late. Older occurrences expire. Following long
downtime, a weekly alarm can recover an occurrence in that ten-minute
window and advances to its next regular date. A ring is recorded as started
before audio is sent. Restarting during a ring clears that ring to prevent
replay. A disconnect during a ring can resume it on reconnection while its
two-minute ring period remains. Moving the system clock backward past a
ring’s start ends that ring. When a timer or one-time alarm is stopped,
times out, or expires undelivered, WyomingServer removes it from the list
and saved data. Snoozing keeps it until the rescheduled ring ends. Weekly
alarms keep their next occurrence.

Each Dot plays one stream at a time. A conversation or model transfer
already in progress takes priority, and simultaneous occurrences for one
Dot queue by due date. Other Dots can ring independently. WyomingServer
plays bursts of twelve closely spaced beeps for up to two minutes and
requests full white on the Dot's ring. Conversation indicators take
priority while the Dot is answering. The alarm uses the Dot's current speaker
volume. WyomingServer attempts a spoken announcement after the first burst if
a matching voice is available. It uses the schedule's saved language or the
current language when none was saved. After the Dot finishes playing, you
have four seconds to wake it and say “stop” or “snooze.”
Tap the ringing Dot's action button briefly to stop it without the wake word.
On an idle Dot, the same tap opens a short listening window. Wait for the
listening ring and speak your command directly. This also lets you test
the microphone independently of local wake-word detection.
The macOS window can stop or snooze at any time. A short amount of audio
already queued on the Dot may still play.
