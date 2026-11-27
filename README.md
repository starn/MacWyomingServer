# Wyoming Server

> **Projet `WyomingServer` (Xcode 27).** Dans ce dépôt, la cible et le dossier des sources s'appellent `WyomingServer/`, le point d'entrée est `WyomingServer/WyomingServerApp.swift`, et le Bundle ID est `fr.starn.WyomingServer`. Les droits sandbox (serveur entrant, connexion sortante vers 127.0.0.1, micro pour la fenêtre Test) sont dans `Config/WyomingServer.entitlements` et dans les réglages de build `ENABLE_*`. L'interface est en anglais et le nom affiché est « Wyoming Server ». Le menu propose **Logs** (journal d'activité en mémoire, verbosité réglable dans *Settings > Logging*) et **Test**. Cette fenêtre propose un test de bout en bout : bouton rouge d'enregistrement du micro, envoi en Wyoming au serveur de l'app sur 127.0.0.1, transcription affichée dans une zone de texte puis relue par synthèse via Wyoming.

App macOS pour la barre des menus, destinée au Mac App Store. Elle fournit à **Home Assistant**, par le protocole **Wyoming**, une **transcription** (SpeechAnalyzer/SpeechTranscriber) et une **synthèse vocale** (AVSpeechSynthesizer), 100 % locales, sur un seul port TCP. Elle fonctionne avec un Echo Dot sous **EchoMuse**, qui est un satellite ESPHome du pipeline Assist.

- Cible : macOS 26.0. Compilation avec Xcode 26 ou ultérieur.
- Aucune dépendance tierce : Swift et API Apple publiques uniquement.

## Documentation

1. [`Docs/1-GUIDE-XCODE.md`](Docs/1-GUIDE-XCODE.md) : création du projet, signature, capacités, Info.plist, rôle des fichiers, premier lancement.
2. [`Docs/2-HOME-ASSISTANT.md`](Docs/2-HOME-ASSISTANT.md) : ajout par IP et port, sélection dans Assist, test depuis l'Echo Dot, sécurité réseau, procédure de vérification.
3. [`Docs/3-APP-REVIEW.md`](Docs/3-APP-REVIEW.md) : confidentialité, manifeste, notes App Review, éléments App Store Connect.

## Démarrage rapide

```bash
open WyomingServer.xcodeproj                    # choisir sa Team, changer le Bundle ID, ⌘R
swift test --package-path Packages/WyomingKit  # ou ⌘U dans Xcode (schéma WyomingServer)
python3 Tools/interop_test.py 127.0.0.1 10310  # après « Start » dans l'app (pip install wyoming)
```

## Protocole implémenté (v1)

| Requête | Réponse |
|---|---|
| `describe` | `info` avec `asr` (1 modèle, 1 langue) et `tts` (voix de cette langue). `supports_transcript_streaming` et `supports_synthesize_streaming` valent `false`. |
| `transcribe` → `audio-start` → `audio-chunk`… → `audio-stop` | `transcript {text, language}` à `audio-stop` |
| `synthesize {text, voice?}` | `audio-start {rate, width:2, channels}` → `audio-chunk`… → `audio-stop`, à la fréquence réelle de la voix |
| `ping` | `pong` |
| Erreur | `error {text, code}` (`unsupported-language`, `model-not-installed`, `protocol-error`…) |
| Autre type (ex. `select-program`) | Ignoré, comme le prévoit la spécification |

Le décodeur accepte les deux formes de `data` (dans l'en-tête ou séparée par `data_length`), les messages fragmentés ou regroupés, et rejette les longueurs invalides ou excessives. Chaque connexion a sa propre session, et les requêtes simultanées sont traitées en parallèle. `Arrêter` et `Quitter` ferment l'écoute et toutes les sessions.

## Vérifications effectuées

Toutes ont été faites sous Linux, sans Mac disponible :

- **Compilation de `WyomingKit`** (Swift 6.0.3, mode Swift 6 strict) : sans erreur ni avertissement. Cela couvre la bibliothèque, l'outil de dev et les tests.
- **40 tests unitaires réussis** : codec (fragmentation octet par octet, fragmentation et regroupement aléatoires, CRLF, JSON invalide, longueurs négatives, non entières ou excessives, en-tête trop long, bloc data invalide), séquences STT/TTS, réalignement des trames, erreurs, fermeture en cours de transcription, 8 sessions concurrentes, filtrage d'adresses.
- **Interopérabilité avec la bibliothèque Python officielle `wyoming` 1.11.0**, via `wyoming-dev-server` (même machine à états, moteurs déterministes) : `Info.from_event`, flux STT et TTS reproduisant le code de l'intégration Home Assistant, describe octet par octet, longueur invalide, 6 requêtes simultanées. Résultat : **OK**.
- Schéma `info` comparé à `wyoming/info.py`, et flux comparé à `homeassistant/components/wyoming/{data,stt,tts}.py` (branche `dev`, novembre 2026).
- Analyse syntaxique de tous les fichiers Swift de l'app ; validation du `project.pbxproj` (références), du schéma, des plists et des entitlements.

## Vérifications qui nécessitent un Mac ou Home Assistant

- **Compilation de la cible app** (SwiftUI, Speech, AVFAudio, ServiceManagement) avec Xcode 26, puis `⌘U`. Les tests `ServerTests` (NWListener : port occupé, arrêt qui ferme les sessions, redémarrage, inactivité, clients parallèles) ne s'exécutent que sur macOS.
- Disponibilité réelle de `SpeechTranscriber` sur votre Mac et téléchargement du modèle depuis l'app sandboxée.
- Formats PCM réels renvoyés par `AVSpeechSynthesizer.write` selon la voix. Ils sont affichés dans la fenêtre **Test** après « Play ».
- Ajout dans Home Assistant, sélection dans Assist et lecture par l'Echo Dot (procédure dans `Docs/2-HOME-ASSISTANT.md` §6).
- Signature, archive et validation App Store Connect.

## Limites connues de la v1

- Pas de streaming : le texte arrive à `audio-stop`, et l'audio de synthèse est envoyé dès qu'il est produit, mais sans `synthesize-start/chunk`.
- Une seule langue annoncée. Après un changement de langue ou une installation du modèle, rechargez l'intégration Wyoming dans Home Assistant.
- Pas d'annonce Bonjour (`_wyoming._tcp`) : l'ajout se fait par IP et port.
