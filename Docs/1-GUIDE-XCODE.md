# Phase 1 — Guide Xcode pas à pas

> **Projet `WyomingServer` (Xcode 27).** Dans ce dépôt, la cible et le dossier des sources s'appellent `WyomingServer/`, le point d'entrée est `WyomingServer/WyomingServerApp.swift`, et le Bundle ID est `fr.starn.WyomingServer`. Les droits sandbox (serveur entrant, connexion sortante vers 127.0.0.1, micro pour la fenêtre Test) sont dans `Config/WyomingServer.entitlements` et dans les réglages de build `ENABLE_*`. L'interface est en anglais et le nom affiché est « Wyoming Server ».

Ce guide explique comment recréer le projet depuis **File > New > Project** jusqu'au premier lancement. Le dépôt contient déjà `WyomingServer.xcodeproj` configuré exactement ainsi. Si vous l'ouvrez directement, passez à l'étape 9.

## 0. Prérequis vérifiés (novembre 2026)

| Élément | Exigence | Source |
|---|---|---|
| Xcode | **Xcode 26 ou ultérieur** : depuis le 28 avril 2026, App Store Connect n'accepte que des builds produits avec Xcode 26 et les SDK 26. | developer.apple.com/news/upcoming-requirements |
| SDK | SDK macOS 26 (inclus dans Xcode 26). Il est de toute façon requis pour `SpeechAnalyzer`. | Documentation Speech |
| Cible minimale | **macOS 26.0**, car `SpeechAnalyzer`, `SpeechTranscriber` et `AssetInventory` sont marqués « macOS 26.0+ ». | developer.apple.com/documentation/speech/speechanalyzer |
| Mac de développement | Une version de macOS qui fait tourner Xcode 26. Vérifiez la page « Xcode – Configuration requise » avant d'installer. | developer.apple.com/xcode |
| Compte | Apple Developer Program, nécessaire pour signer en vue du Mac App Store. | — |

> `SpeechTranscriber` dépend du matériel. Sur certains Mac, `SpeechTranscriber.isAvailable` vaut `false`. L'app le détecte : elle annonce alors le STT comme non installé et continue de servir le TTS.

## 1. Créer le projet

1. **File > New > Project…**
2. Onglet **macOS**, modèle **App**, puis **Next**.
3. Renseignez :
   - Product Name : `VoixLocale`
   - Team : votre équipe
   - Organization Identifier : votre domaine inversé, par exemple `fr.mondomaine`
   - Interface : **SwiftUI**, Language : **Swift**
   - Testing System : **None**. Les tests sont dans le package `WyomingKit`, voir l'étape 6.
   - Storage : **None**
4. Enregistrez le projet dans un dossier vide.

Xcode 26 crée des dossiers synchronisés : tout fichier ajouté dans `VoixLocale/` est compilé ou copié automatiquement.

## 2. Réglages de la cible (onglet *General* / *Build Settings*)

| Réglage | Valeur | Pourquoi |
|---|---|---|
| Minimum Deployments › macOS | **26.0** | API Speech de macOS 26. |
| Display Name | `Wyoming Server` | Nom affiché. |
| Bundle Identifier | `fr.mondomaine.voixlocale` | À remplacer : le dépôt utilise `com.example.voixlocale`. |
| App Category | Utilities | `LSApplicationCategoryType`, exigé par l'App Store. |
| Version / Build | `1.0` / `1` | `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION`. |
| Swift Language Version | 5 | Le code app reste en mode Swift 5. `WyomingKit` est en Swift 6 strict. |
| Default Actor Isolation | *nonisolated* (réglage supprimé) | Le modèle Xcode 27 met `MainActor` par défaut, ce qui est incompatible avec les moteurs appelés depuis le serveur. |
| Approachable Concurrency / Member Import Visibility | supprimés | Évite des écarts d'isolation avec le package. |
| Product Name | `$(TARGET_NAME)` = `WyomingServer` | Nom du bundle `.app`. |
| Product Module Name | `VoixLocale` | Évite l'espace dans le nom du module. |

## 3. Signature (*Signing & Capabilities*)

- **Automatically manage signing** : activé.
- Équipe : créez `Config/Signing.local.xcconfig` avec `DEVELOPMENT_TEAM = VOTRE_TEAM_ID`. Git ignore ce fichier. Le Bundle ID est celui de l'étape 2.
- Pour la soumission, Xcode signe l'archive avec le certificat *Apple Distribution* au moment de **Distribute App > App Store Connect**.
- **Hardened Runtime** : activé. Ce n'est pas exigé pour le Mac App Store, mais c'est sans effet négatif et cela rend l'app notarisable.

## 4. Capacités

Cliquez sur **+ Capability** et ajoutez **App Sandbox**. Ce sont les seuls droits de l'app :

| Entitlement | Valeur | Justification |
|---|---|---|
| `com.apple.security.app-sandbox` | YES | Obligatoire pour le Mac App Store. |
| `com.apple.security.network.server` (*Incoming Connections (Server)*) | YES | Le serveur Wyoming écoute un port TCP pour Home Assistant. |
| `com.apple.security.network.client` (*Outgoing Connections (Client)*) | YES | Le test de bout en bout de la fenêtre **Test** se connecte au serveur de l'app sur `127.0.0.1`, comme le ferait Home Assistant. Aucune autre connexion sortante. |
| `com.apple.security.device.audio-input` (*Audio Input*) | YES | Le micro sert uniquement au bouton d'enregistrement de la fenêtre **Test**. Le serveur, lui, reçoit l'audio par le réseau. |

Ne sont **pas** demandés : les Apple Events et les App Groups.

Ces droits figurent dans `Config/WyomingServer.entitlements` (`CODE_SIGN_ENTITLEMENTS`). Ils sont aussi repris dans les réglages de build `ENABLE_APP_SANDBOX`, `ENABLE_INCOMING_NETWORK_CONNECTIONS`, `ENABLE_OUTGOING_NETWORK_CONNECTIONS`, et `ENABLE_RESOURCE_ACCESS_AUDIO_INPUT`. Xcode fusionne les deux à la signature.

## 5. Clés Info.plist

Le projet utilise `GENERATE_INFOPLIST_FILE = YES` et ajoute `Config/Info.plist` pour les clés absentes de l'onglet *Info*.

| Clé | Valeur | Rôle |
|---|---|---|
| `LSUIElement` (*Application is agent (UIElement)*) | YES | Pas d'icône dans le Dock ni de menu principal. Seule l'icône de la barre des menus apparaît. |
| `LSApplicationCategoryType` | `public.app-category.utilities` | Catégorie App Store. |
| (pas de `NSSpeechRecognitionUsageDescription`) | — | Vérifié : SpeechAnalyzer/SpeechTranscriber transcrivent sur l'appareil sans l'autorisation « Reconnaissance vocale ». Cette autorisation, et son texte système qui annonce un envoi à Apple, ne concernent que l'ancienne API `SFSpeechRecognizer`. |
| `NSLocalNetworkUsageDescription` | Texte d'explication | Affiché si macOS demande l'accès au réseau local. |
| `ITSAppUsesNonExemptEncryption` | NO | Aucun chiffrement propriétaire. Cela évite la question d'export à chaque build. |
| `CFBundleDisplayName` | Wyoming Server | — |

`NSMicrophoneUsageDescription` explique que le micro ne sert qu'à la fenêtre **Test**. macOS demande l'autorisation au premier clic sur le bouton d'enregistrement, jamais au lancement.

## 6. Ajouter le package local `WyomingKit`

1. Copiez `Packages/WyomingKit` à côté du projet.
2. **File > Add Package Dependencies… > Add Local…** puis choisissez `Packages/WyomingKit`.
3. Ajoutez le produit **WyomingKit** à la cible `VoixLocale`.
4. Pour lancer ses tests avec ⌘U : **Product > Scheme > Edit Scheme… > Test > +** puis `WyomingKitTests`. Le schéma partagé du dépôt le fait déjà.

## 7. Fichiers à créer et leur rôle

```
VoixLocale/
├── WyomingServer.xcodeproj               Projet (dossiers synchronisés, package local, schéma partagé)
├── Config/
│   ├── Info.plist                     Clés ajoutées au Info.plist généré
│   └── VoixLocale.entitlements        Sandbox + serveur entrant + fichier choisi (lecture)
├── VoixLocale/                        Cible app (dossier synchronisé)
│   ├── App/
│   │   ├── AppModel.swift             État central : serveur, langues/voix, modèle STT, tests
│   │   ├── AppSettings.swift          Réglages persistants (UserDefaults)
│   │   ├── LoginItemController.swift  SMAppService.mainApp : inscription + état réel
│   │   ├── LogStore.swift             Journal en mémoire + niveaux de verbosité
│   │   └── LocalAddresses.swift       Adresses IPv4 du Mac à saisir dans Home Assistant
│   ├── Speech/
│   │   ├── AppleSpeechTranscriber.swift  STT : SpeechAnalyzer/SpeechTranscriber, test fichier
│   │   ├── AppleSpeechSynthesizer.swift  TTS : AVSpeechSynthesizer.write → PCM 16 bits
│   │   ├── VoiceCatalog.swift            Langues communes STT∩TTS, voix, qualité
│   │   └── VoiceServiceState.swift       État partagé avec le serveur (info, choix de voix)
│   ├── Audio/PCMConversion.swift      PCM Wyoming ↔ AVAudioPCMBuffer, convertisseur, WAV mémoire
│   ├── Audio/MicrophoneRecorder.swift Micro → PCM 16 kHz mono (fenêtre Test)
│   ├── Views/
│   │   ├── MenuBarContentView.swift   Fenêtre de la barre des menus (Start/Stop, Logs, Test, Settings…, Quit)
│   │   ├── LogsView.swift             Fenêtre Logs
│   │   ├── TestView.swift             Fenêtre Test (TTS, transcription d'un fichier)
│   │   └── SettingsView.swift         Réglages (langue, voix, port, démarrage, journal)
│   ├── WyomingServerApp.swift         @main : MenuBarExtra, fenêtres Logs/Test, Settings ; AppDelegate
│   ├── Assets.xcassets                AppIcon (toutes tailles Mac) + AccentColor
│   └── PrivacyInfo.xcprivacy          Manifeste de confidentialité
├── Packages/WyomingKit/               Protocole Wyoming en Swift natif (sans dépendance)
│   ├── Sources/WyomingKit/
│   │   ├── JSONValue.swift            Valeurs JSON typées
│   │   ├── WyomingEvent.swift         Événements + format audio
│   │   ├── WyomingCodec.swift         Décodeur incrémental + encodeur
│   │   ├── ServiceDescription.swift   Construction de `info` (STT + TTS, une langue)
│   │   ├── Engines.swift              Protocoles STT/TTS
│   │   ├── WyomingSessionHandler.swift Machine à états d'une connexion
│   │   ├── NetworkAddressPolicy.swift Filtrage LAN / liste d'autorisation
│   │   ├── WyomingServer.swift        NWListener + connexions (macOS)
│   │   ├── WyomingClient.swift        Client Wyoming (test de bout en bout, tests)
│   │   └── WyomingLogEvent.swift      Événements pour la fenêtre Logs
│   ├── Sources/wyoming-dev-server/    Serveur POSIX de test (outil de dev, non embarqué)
│   └── Tests/WyomingKitTests/         Tests : codec, sessions STT/TTS, serveur TCP
├── Tools/interop_test.py              Test avec la bibliothèque Python officielle `wyoming`
└── Docs/                              Ces guides
```

## 8. Arborescence dans Xcode

Avec les dossiers synchronisés, il suffit de déposer les fichiers dans `VoixLocale/`. `Config/` reste hors du dossier synchronisé : sinon `Info.plist` serait copié comme ressource, ce qui provoque l'erreur « Multiple commands produce ».

## 9. Premier lancement

1. Ouvrez `WyomingServer.xcodeproj`.
2. Renseignez votre équipe dans `Config/Signing.local.xcconfig` comme indiqué à la section 3.
3. Schéma **VoixLocale**, destination **My Mac**, puis **⌘R**.
4. Une icône en forme d'onde apparaît dans la barre des menus, sans icône dans le Dock.
5. Cliquez sur l'icône, puis sur **Settings…** :
   - **Langue** : choisissez par exemple *français (France)*. La mention « modèle à télécharger » indique que le modèle de transcription n'est pas encore installé.
   - **Install Model** : le système le télécharge via `AssetInventory`, avec une barre de progression.
   - **Voix** : choisissez une voix. Si la liste est vide, installez-en une dans *Réglages Système > Accessibilité > Contenu énoncé > Voix du système > Gérer les voix*.
   - *Settings > Language* : « Play Sample » doit produire une phrase. Menu **Test** : le bouton rouge enregistre, puis le texte reconnu s'affiche et est relu via Wyoming.
6. Cliquez sur **Start**. La fenêtre du menu affiche « Wyoming server running » et les adresses à saisir, par exemple `192.168.1.20 · port 10310`.
7. **⌘U** lance les tests `WyomingKitTests`. Vous pouvez aussi lancer `swift test --package-path Packages/WyomingKit` dans le Terminal.

Si macOS affiche « Voulez-vous que l'app accepte les connexions réseau entrantes ? » (pare-feu applicatif), répondez **Autoriser**.

## 10. Archiver pour l'App Store

1. Destination **Any Mac**, puis **Product > Archive**.
2. Dans l'Organizer : **Validate App**, puis **Distribute App > App Store Connect > Upload**.
3. Voir `3-APP-REVIEW.md` pour les métadonnées, la confidentialité et les notes de revue.
