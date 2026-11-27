# Confidentialité, App Review et App Store Connect

## Conformité vérifiée dans le code

| Exigence | Situation dans l'app |
|---|---|
| App Sandbox (obligatoire Mac App Store) | Activée. Droits : `network.server`, `network.client` (test sur 127.0.0.1), et `device.audio-input` (test micro) (voir `1-GUIDE-XCODE.md` §4). |
| Pas de démon, de helper ni d'installateur | Le serveur `NWListener` tourne dans le processus de l'app et s'arrête avec elle. `SMAppService.mainApp` inscrit l'app elle-même, aucun agent. |
| Pas de privilège administrateur | Port ≥ 1024 imposé ; aucune élévation. |
| API publiques uniquement | Speech (`SpeechAnalyzer`, `SpeechTranscriber`, `AssetInventory`), AVFAudio (`AVSpeechSynthesizer`, `AVAudioConverter`), Network, ServiceManagement, SwiftUI. |
| Aucune dépendance tierce | Package local `WyomingKit` en Swift natif. Aucun modèle ni binaire redistribué : les voix et les modèles sont gérés par macOS. |
| Microphone | Utilisé seulement dans la fenêtre **Test**, après un clic sur le bouton d'enregistrement. L'enregistrement reste en mémoire le temps du test et ne quitte pas le Mac. |
| Données | Audio et texte traités en mémoire puis libérés. Rien n'est écrit sur disque, sauf les réglages (UserDefaults). Pas de journalisation de contenu, pas de télémétrie, pas d'analytics. |
| Logs | Journal d'activité en mémoire seulement (1 000 entrées max., effacé à la fermeture). Par défaut, le contenu dit est masqué. |

## Manifeste de confidentialité (`PrivacyInfo.xcprivacy`)

- `NSPrivacyTracking` : `false`. `NSPrivacyTrackingDomains` : vide.
- `NSPrivacyCollectedDataTypes` : vide. Aucune donnée ne quitte le Mac vers le développeur ou un tiers ; l'audio va du réseau local au Mac, et la réponse revient au même client.
- API à raison obligatoire, inventaire selon le code :

| Catégorie | Utilisée ? | Raison déclarée |
|---|---|---|
| `NSPrivacyAccessedAPICategoryUserDefaults` | Oui (`AppSettings`) | `CA92.1` : lecture/écriture de données propres à l'app |
| File timestamp | Non (`AVAudioFile` lit le contenu, aucun attribut de date) | — |
| System boot time | Non (`Date()` uniquement, pas de `systemUptime` ni `mach_absolute_time`) | — |
| Disk space | Non | — |
| Active keyboards | Non | — |

À refaire à chaque évolution : si vous ajoutez du code qui lit des dates de fichiers ou l'uptime, complétez le manifeste.

## Notes pour App Review (à coller dans App Store Connect)

Les notes sont en anglais, comme l'interface :

> **Wyoming Server** provides two local voice services to Home Assistant (open-source home automation) over the open *Wyoming* network protocol: speech-to-text (SpeechAnalyzer) and text-to-speech (AVSpeechSynthesizer). The app lives in the menu bar (LSUIElement): look for the waveform icon at the top right of the screen.
>
> **Testing without Home Assistant (2 minutes):**
> 1. Click the waveform icon, then **Settings…**
> 2. *Language and Voice*: choose "English (United States)". If "Install Model" appears, click it: macOS downloads the speech model.
> 3. In *Settings > Language*, click **Play Sample** to hear the selected voice through the same path as replies sent to Home Assistant.
> 4. A sample is not needed: the Test window records from the microphone (see step 6).
> 5. Click the waveform icon, then **Start**: the status changes to "Wyoming server running" with the address and port. **Stop** closes the listener and all sessions.
> 6. **End-to-end test:** in the **Test** window, click the red record button (the first click asks for microphone access), say a short sentence, then click the square stop button. The recording is sent to the app's own Wyoming server on 127.0.0.1, exactly like a request from Home Assistant. The transcript appears in the text area and is spoken back through Wyoming.
> 7. **Logs** shows the activity, in memory only. By default, spoken content is hidden; *Settings > Logging* controls this.
>
> **Network:** the app accepts incoming TCP connections (`com.apple.security.network.server`) from the local network only, to answer Home Assistant. The only outgoing connection is the Test window's connection to the app's own server on 127.0.0.1 (`com.apple.security.network.client`). The microphone (`com.apple.security.device.audio-input`) is used only when the user clicks the record button in the Test window; recordings stay in memory and are discarded after the test. All processing is local; nothing is stored or sent to the developer.
>
> **Optional network test:** on the same Mac, in Terminal, run `pip3 install wyoming` then `python3 interop_test.py 127.0.0.1 10310` (script attached). It queries the server like Home Assistant does and prints "OK".
>
> **Open at login:** off by default. It uses `SMAppService.mainApp` and shows the real system state.

## Éléments à fournir dans App Store Connect

**Fiche de l'app**
- Nom (30 caractères maximum) : *Wyoming Server – Local Voice*. Évitez « Home Assistant » ou « Alexa » en tête du nom : ce sont des marques.
- Sous-titre, description, mots-clés, **URL d'assistance** (obligatoire), URL marketing (facultative).
- Catégorie principale : Utilitaires. Secondaire : Productivité.
- **Captures d'écran Mac** au format 16:10 (par exemple 1280×800, 1440×900, 2560×1600 ou 2880×1800) : fenêtre du menu, Réglages, test de transcription.
- Icône 1024 px : incluse dans `AppIcon` (512@2x).
- Copyright.

**Confidentialité**
- **URL de politique de confidentialité** (obligatoire) : expliquer le traitement local, l'absence de collecte et le flux réseau LAN.
- **Étiquette de confidentialité de l'app** : « Données non collectées ».
- Questionnaire de **classification par âge** : aucun contenu sensible, puis choisir la tranche proposée.
- **Conformité export** : couverte par `ITSAppUsesNonExemptEncryption = NO`.

**Tarifs et disponibilité** : prix, pays, distribution Mac uniquement.

**Informations de revue**
- Coordonnées, notes ci-dessus, pièces jointes (fichier audio d'exemple, `interop_test.py`).
- Pas de compte de démonstration nécessaire.

**Build** : archive produite avec Xcode 26 / SDK macOS 26, téléversée via l'Organizer ; version et build incrémentés à chaque envoi.

## Points de vigilance App Review

- **Directive 2.4.5 (Mac)** : l'app est sandboxée, ne télécharge pas de code, ne s'installe pas ailleurs et ne lance pas de processus permanent. L'ouverture à l'ouverture de session reste un choix explicite de l'utilisateur, désactivé par défaut.
- **Directive 4.2 (fonctionnalité minimale)** : les Réglages offrent des tests utiles même sans Home Assistant (aperçu TTS, transcription d'un fichier).
- **Directive 5.1 (confidentialité)** : aucune donnée collectée ; les textes d'usage et le manifeste sont cohérents.
- **Marques** : décrivez la compatibilité (« compatible Home Assistant ») sans laisser entendre un partenariat. Ne citez Amazon Echo que comme exemple d'appareil, sans le mettre dans le nom.
