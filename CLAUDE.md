# MyCam

App iPhone de caméra manuelle, comme un boîtier photo/vidéo pro. SwiftUI + AVFoundation + Core Image/Metal, sans dépendance externe. iOS 18 minimum.
Dépôt : https://github.com/Maradantom/mycam (public). Identifiant : `fr.maradantom.mycam`.
Tom parle français et débute en code : réponds en français, simplement, et fais les étapes techniques toi-même.

## Commandes
```
./mycam.sh verif      # Xcode, signature, simulateur, iPhone
./mycam.sh simu       # compile et lance dans le simulateur
./mycam.sh iphone     # compile, installe et lance sur l'iPhone
./mycam.sh journal    # messages de l'app en direct depuis l'iPhone
./mycam.sh plantage   # résume le dernier rapport de plantage
./mycam.sh auto       # mises à jour automatiques par Wi-Fi (etat / stop)
```
Après chaque modification : `simu` pour l'interface, `iphone` pour tout ce qui touche à la caméra.

## Règles
- Ce dossier est la seule copie de travail. `~/Desktop/mycam` est l'ancienne, ne pas s'en servir.
- **Demander à Tom avant tout push sur `main`** : un push qui touche `MyCam/`, `MyCam.xcodeproj/` ou `scripts/` publie une nouvelle version (GitHub Actions).
- `reglages.local` contient l'équipe de signature. Il est exclu de git et le script s'en sert : ne pas l'envoyer sur GitHub, ne pas écrire `DEVELOPMENT_TEAM` dans `project.pbxproj`.
- Le projet utilise un dossier synchronisé : un fichier ajouté dans `MyCam/` est compilé sans modifier `project.pbxproj`.
- L'app doit marcher hors ligne : aucun appel réseau.
- Textes de l'interface en français.
- Ne jamais dire que la caméra marche sans l'avoir vérifiée sur l'iPhone.

## Matériel de test
- iPhone 15 Pro (`iPhone16,1`), iOS 27.0 : Apple Log, ProRes et ProRAW en principe disponibles, ouverture fixe.
- Compte Apple gratuit (Personal Team) : l'app expire au bout de 7 jours, il suffit de relancer `./mycam.sh iphone`.
- Le simulateur n'a pas de caméra : `PreviewRenderer.startDemo()` affiche un fond bleu avec un carré orange.
- `MYCAM_SIZE=466x620` simule un autre écran : `SIMCTL_CHILD_MYCAM_SIZE=466x620 xcrun simctl launch --terminate-running-process booted fr.maradantom.mycam`

## Code (`MyCam/`)
| Fichier | Rôle |
|---|---|
| `Camera.swift` | Session, formats, exposition, bracketing, capture, enregistrement |
| `Preview.swift` | Rendu Metal (LUT, zebra, peaking, histogramme) au-dessus de l'aperçu système |
| `Recorder.swift` | Écriture vidéo, avec ou sans LUT incrustée |
| `LUT.swift` | Lecture des `.cube`, LUT intégrées, Apple Log vers Rec.709 (approché) |
| `Settings.swift` | Réglages sauvegardés, calculs d'exposition |
| `Aperture.swift` | Ouverture variable (iPhone 18 Pro, iOS 27, Xcode 27) |
| `CameraView.swift` | Écran principal et molette. Trois dispositions selon la place : `tall`, `squat`, `side` |
| `Orientation.swift` | Rotation de l'interface par le capteur de mouvement, verrou |
| `Fusion.swift` | Fusion HDR du bracketing (Metal compilé à l'exécution), auto-test au simulateur |
| `Panels.swift`, `Editor.swift` | Réglages et LUT ; développement après la prise |
| `LaunchView.swift`, `CrashGuard.swift` | Animation de lancement ; protection contre les plantages en boucle |

Files d'exécution dans `Camera` : la session se configure sur `queue`, les images arrivent sur `dataQueue`, l'interface est sur le fil principal. Respecter ce qui est indiqué à côté de chaque propriété.

## Pièges déjà rencontrés
- AVFoundation lève des exceptions que Swift ne peut pas rattraper : toujours vérifier la prise en charge (`isXxxSupported`, bornes ISO/vitesse, listes de formats) avant d'écrire une propriété.
- `deliversPreviewSizedOutputBuffers` ne se modifie qu'après avoir mis `automaticallyConfiguresOutputBufferDimensions` à `false`. C'était le plantage des premières versions.
- Une LUT log doit recevoir le signal brut : garder les contextes Core Image sans gestion des couleurs.
- RAW Bayer : objectif physique, sans zoom, priorité `.speed`.

## État au 28 décembre 2026
- 1.7 confirmée sur l'iPhone par Tom : l'app démarre et la caméra marche.
- 1.8 : rotation avec verrou, formats d'image, zoom et 2×, couleur et style des boutons, fusion HDR, mises à jour automatiques.
- Vérifié au simulateur seulement : disposition, paysage, fusion sur images de synthèse. À vérifier sur l'iPhone : changement d'objectif, sens des photos et vidéos en paysage, recadrage vidéo, fusion réelle.
- Jamais testés sur l'iPhone : RAW, ProRAW, Log, ProRes, LUT incrustée, export depuis Développer, `mycam.sh auto`.
- La branche `essai` compile et teste sans rien publier. `MYCAM_ORIENTATION=3` (ou 4) affiche le paysage au simulateur.

Piège ajouté : la vue caméra (UIKit) ne doit jamais donner sa taille à SwiftUI. Le viseur est un cadre `Color.black` au bon rapport, l'aperçu est en `overlay`. Sinon l'app plante en tournant.
