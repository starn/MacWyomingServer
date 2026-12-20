# Home Assistant + EchoMuse : ajout, sélection et test

EchoMuse fait apparaître l'Echo Dot dans Home Assistant comme un satellite vocal **ESPHome** ordinaire. Assist transcrit les demandes domotiques et synthétise ses réponses avec les fournisseurs configurés dans son pipeline. Avec le modèle Apple français ou anglais installé, WyomingServer transcrit d'abord la commande pour gérer localement les [minuteurs et alarmes](4-ECHOMUSE.md#local-timers-and-alarms). Les autres demandes continuent vers Assist.

```
Echo Dot (EchoMuse) ──audio──▶ Home Assistant (Assist) ──Wyoming TCP──▶ Wyoming Server (Mac)
        ▲                          │  STT : transcribe/audio-* → transcript
        └──── réponse audio ◀──────┘  TTS : synthesize → audio-start/chunk/stop
```

## 1. Préparer le Mac

1. Dans l'app, ouvrez **Settings…**, choisissez la langue de reconnaissance, cliquez sur **Install Model** et choisissez la voix des réponses.
2. Cliquez sur **Start** et notez l'**hôte** et le **port** affichés (par exemple `192.168.1.20`, port `10310`).
3. Pour une adresse stable, ajoutez un **bail DHCP statique** pour le Mac dans votre box ou routeur.
4. Empêchez la veille si le Mac sert en permanence : *Réglages Système > Batterie / Économiseur d'énergie*, option qui empêche la suspension automatique.

## 2. Ajouter le serveur Wyoming

1. Ouvrez **Paramètres > Appareils et services > + Ajouter une intégration**.
2. Choisissez **Wyoming Protocol**.
3. **Hôte** : l'adresse IP du Mac. **Port** : celui affiché par l'app. Validez.
4. Home Assistant envoie `describe` et reçoit `info`. L'intégration crée deux entités :
   - `stt.wyoming_server_stt` (« Wyoming Server STT »)
   - `tts.wyoming_server_tts` (« Wyoming Server TTS »)

   Le nom exact peut varier selon votre version de Home Assistant.

Si seule l'entité TTS apparaît, le modèle de transcription n'était pas installé au moment de l'ajout : l'app annonce honnêtement `installed: false`. Installez le modèle, puis faites **⋮ > Recharger** sur l'intégration Wyoming. Faites aussi un rechargement après un changement de langue.

## 3. Sélectionner les deux services dans Assist

1. Ouvrez **Paramètres > Assistants vocaux**, puis ouvrez l'assistant utilisé par le Dot, ou créez-en un.
2. **Langue** : la même que dans l'app (*Français*).
3. **Speech-to-text** : **Wyoming Server STT**. Choisissez une langue correspondant à la langue de reconnaissance de l'app. Par exemple, Home Assistant peut demander *fr-FR* avec le modèle *fr-CA* installé sur le Mac.
4. **Text-to-speech** : **Wyoming Server TTS**, puis **Server default (set in the Wyoming Server app)**. Choisissez la voix macOS, par exemple **Amélie**, dans Wyoming Server. La voix règle l'accent et la prononciation de la réponse.
5. **Agent de conversation** : *Home Assistant*, ou celui que vous utilisez. Enregistrez.
6. Ouvrez **Paramètres > Appareils et services > ESPHome**, puis l'appareil EchoMuse. Dans l'entité de sélection **Assistant**, choisissez cet assistant (ou laissez « préféré » s'il est l'assistant préféré).

## 4. Test complet depuis l'Echo Dot

1. Dites le mot d'activation configuré dans EchoMuse, puis par exemple : « Allume la lumière du salon ».
2. Vous devez obtenir l'action, puis la réponse vocale de la voix macOS sur le Dot.
3. Pour diagnostiquer : **Paramètres > Assistants vocaux > ⋮ de l'assistant > Débogage**. Chaque exécution montre :
   - **Speech-to-text** : le texte reconnu, par exemple « allume la lumière du salon » ;
   - **Natural language** : l'intention ;
   - **Text-to-speech** : l'URL du média généré. Cliquez dessus pour l'écouter dans le navigateur.
4. Côté Mac, le menu **Logs** affiche chaque étape (« Audio received: 3.0 s », « Text sent: … »). En verbosité *Verbose*, il montre aussi le texte dit et la réponse. La fenêtre du menu indique le nombre de sessions ouvertes pendant chaque requête.

Pour tester sans parler : dans **Assist** (icône de conversation), tapez une phrase pour vérifier le TTS. Ou ouvrez **Outils de développement > Actions**, `tts.speak` avec `entity_id: tts.wyoming_server_tts` et un `media_player` de votre choix.

### Mettre un lecteur en sourdine dès le mot d’activation

Le satellite Assist passe à `listening` dès que Home Assistant démarre
la reconnaissance à la suite du mot d’activation ou du bouton d’action.
WyomingServer garde l’audio sur le Mac pendant le routage local. Pour un
minuteur ou une alarme traités sur le Mac, la session Assist est annulée
avant l’envoi de l’audio. Une automatisation existante déclenchée par
`assist_satellite.*` à l’état `listening` peut ainsi continuer à couper le son
pendant la prise de parole.

Le capteur binaire **Wyoming voice interaction** reste disponible pour les
automatisations qui suivent tout l’échange, y compris les questions de
clarification. Il passe à `on` à l’activation et à `off` à la fin de l’échange.
Il appartient au même appareil que le satellite Assist et hérite de sa pièce,
sauf si une pièce a été attribuée spécifiquement au capteur.

## 5. Réseau local sans exposition Internet

Wyoming en TCP brut n'est **ni chiffré ni authentifié**. Il est prévu pour un réseau de confiance.

- **Aucune redirection de port** vers le Mac sur la box. Vérifiez qu'UPnP n'a pas ouvert le port.
- Par défaut, l'app **refuse toute adresse hors réseau local**. Elle n'accepte que la boucle locale, 10/8, 172.16/12, 192.168/16, le lien local, 100.64/10 (VPN maison de type Tailscale), et fc00::/7 et fe80::/10 en IPv6.
- Pour aller plus loin, cochez **« Only accept Home Assistant's IP address »** et saisissez l'IP de Home Assistant. Toute autre machine du LAN est alors refusée.
- Pour un accès distant, passez par un VPN (WireGuard, Tailscale), jamais par une ouverture de port.
- Le pare-feu macOS (*Réglages Système > Réseau > Pare-feu*) peut rester actif : autorisez seulement Wyoming Server.
- Si Home Assistant tourne dans une VM sur le même Mac, utilisez l'IP LAN du Mac et non `localhost`.

## 6. Procédure reproductible de vérification

| # | Action | Résultat attendu |
|---|---|---|
| 1 | Sur une machine du LAN : `pip install wyoming` puis `python3 Tools/interop_test.py <IP_MAC> <PORT> --wav reponse.wav` | `✔ info`, `✔ describe fragmenté`, `✔ longueur invalide`, `✔ STT`, `✔ TTS`, `✔ 6 requêtes simultanées`, `OK` |
| 2 | Le même test avec `--stt-wav phrase.wav` (WAV 16 bits enregistré en français) | `✔ STT : 'allume la lumière du salon'`, ou votre phrase |
| 3 | Ajouter l'intégration Wyoming (section 2) | Entités STT **et** TTS créées |
| 4 | **Paramètres > Assistants vocaux** : les listes déroulantes STT/TTS | « Wyoming Server STT » / « Wyoming Server TTS » proposées |
| 5 | Débogage de l'assistant après une commande au Dot | Étapes STT, intention et TTS en vert |
| 6 | Écouter le Dot | La réponse est jouée par le Dot avec la voix choisie |
| 7 | Arrêter le serveur dans l'app pendant une commande | Home Assistant signale une erreur STT ; la fenêtre du menu indique 0 session |

Le script reproduit exactement les appels de l'intégration Home Assistant : `Describe → Info.from_event`, `Transcribe(language) + AudioStart(16000, 2, 1) + AudioChunk… + AudioStop → Transcript`, puis `Synthesize → AudioChunk… → AudioStop`, assemblé en WAV comme le fait `tts.py`.

## Lecteur multimédia Echo Dot

Chaque satellite EchoMuse annonce aussi un lecteur ESPHome **Speaker**, avec un
identifiant stable. Après avoir compilé et relancé cette version de Wyoming Server,
rechargez l'entrée ESPHome de l'Echo dans Home Assistant pour découvrir l'entité.
Affectez ce lecteur à la pièce de l'Echo (par exemple **Grenier**) et exposez-le à
Assist dans **Paramètres → Assistants vocaux → Exposer**.

Le lecteur prend en charge `media_player.play_media` avec une URL HTTP(S),
l'arrêt, le volume et la sourdine. L'audio est lu **progressivement**, sans attendre
la fin du fichier ni écrire de fichier temporaire. Les flux continus et les réponses
HTTP chunked sont pris en charge ; l'ancienne limite de 64 Mio/120 secondes disparaît.
La connexion expire après 30 secondes sans données réseau (hors tampon déjà reçu),
avec une limite de session de sept jours.

Le lecteur annonce **WAV PCM, 48 kHz, mono, 16 bits** dans ses capacités ESPHome.
Home Assistant utilise son proxy ffmpeg pour transcoder progressivement les sources
MP3, AAC, FLAC et les radios/HLS vers ce format. Les décodeurs de ces sources sont
ainsi nécessaires sur Home Assistant, pas sur le Mac. Une URL passée avec
`extra: {bypass_proxy: true}` doit déjà fournir un flux PCM WAV.
Les playlists M3U/PLS/HLS ne sont pas interprétées directement par le Mac.

Dans Music Assistant, utilisez le fournisseur **Home Assistant Media Players** et
sélectionnez l'entité **Speaker** de l'Echo. Rechargez d'abord l'entrée ESPHome dans
Home Assistant pour actualiser les formats annoncés, puis actualisez le lecteur
côté Music Assistant. Les versions récentes de Music Assistant utilisent ces
capacités et envoient directement le WAV adapté, sans double transcodage par HA.
Si une ancienne version envoie encore du MP3/FLAC, choisissez **WAV / 48 kHz / 16 bits**
dans les réglages audio du lecteur Music Assistant.

Les octets HTTP sont mis en tampon avec une suspension/reprise du téléchargement
selon la consommation du haut-parleur. Le tampon applicatif HTTP est plafonné à
1 Mio, celui des paquets audio à 512 Kio ; aucun tampon ne croît avec la durée
de la radio. L'arrêt annule aussi une lecture réseau en attente.
Pause/reprise et les files d'attente internes au lecteur restent non implémentées ;
Music Assistant peut gérer sa propre file via un flux continu.

Pour le premier essai, placez un petit fichier WAV dans `/config/www/test.wav` sur
Home Assistant et utilisez **Outils de développement → Actions** :

```yaml
action: media_player.play_media
target:
  entity_id: media_player.remplacer_par_le_lecteur_echo
data:
  media_content_id: "http://ADRESSE_HOME_ASSISTANT:8123/local/test.wav"
  media_content_type: music
```

Remplacez l'identifiant par celui créé par Home Assistant. Le Mac doit pouvoir
accéder à l'URL. Une nouvelle lecture remplace la précédente. L'arrêt attend la
vidange du petit tampon déjà envoyé au Dot. Une activation vocale reçue ou une
alarme interrompt la musique ; elle ne reprend pas automatiquement après la réponse.
Une demande de lecture reçue pendant une interaction vocale attend la fin de la
réponse (cela permet notamment « joue de la musique »). Elle attend aussi la fin
d'une alarme ; une commande d'arrêt annule cette demande en attente.
La capacité du firmware à détecter le mot d'activation pendant la lecture reste à
vérifier sur le Dot ; le bouton d'action peut aussi interrompre la musique.
La sourdine du lecteur concerne le haut-parleur, pas le microphone.
