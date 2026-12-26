# MyCam

App caméra manuelle pour iPhone (iOS 18 ou plus récent).

## Installer et recevoir les mises à jour
1. Installe AltStore Classic ou SideStore sur l'iPhone (à faire une seule fois, avec ton Mac).
2. Ajoute cette source : `https://github.com/Maradantom/mycam/releases/latest/download/apps.json`
3. Installe MyCam depuis cette source.

Chaque modification poussée sur `main` est compilée puis publiée comme nouvelle version, qui apparaît dans la source.
Avec un compte Apple gratuit, la signature est à renouveler tous les 7 jours depuis AltStore ou SideStore.

## Installer avec Xcode
Ouvre `MyCam.xcodeproj`, choisis ton compte dans **Signing & Capabilities**, branche l'iPhone et appuie sur ▶.

## LUT
- Les LUT intégrées convertissent aussi l'Apple Log vers Rec.709, de façon approchée.
- Pour l'Apple Log 2, ou une conversion exacte, importe la LUT officielle d'Apple au format `.cube`.
- En log, un `.cube` importé reçoit le signal log. Il doit donc être prévu pour l'Apple Log.
