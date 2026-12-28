#!/bin/bash
# Compile, installe et lance MyCam sans ouvrir Xcode.
#   ./mycam.sh verif    contrôle que tout est prêt (Xcode, compte, iPhone)
#   ./mycam.sh simu     compile et lance dans le simulateur (pas de caméra, fausse image)
#   ./mycam.sh iphone   compile, installe et lance sur l'iPhone branché ou en Wi-Fi
#   ./mycam.sh journal  relance l'app sur l'iPhone et affiche ses messages en direct
#   ./mycam.sh plantage résume le dernier rapport de plantage récupéré par Xcode
#   ./mycam.sh auto     installe les mises à jour tout seul (iPhone et Mac sur le même Wi-Fi)
#   ./mycam.sh etat     montre où en sont les mises à jour automatiques
#   ./mycam.sh stop     arrête les mises à jour automatiques
set -euo pipefail
cd "$(dirname "$0")"

APP=MyCam
BUNDLE=fr.maradantom.mycam
SIMU="${SIMU:-iPhone 18 Pro}"
# TEAM=... se trouve dans reglages.local (hors de GitHub), ici ou dans le dossier principal si on est dans un worktree
PRINCIPAL=$(dirname "$(git rev-parse --path-format=absolute --git-common-dir 2> /dev/null || echo "$PWD/.git")")
for f in "$PRINCIPAL/reglages.local" ./reglages.local; do if [ -f "$f" ]; then . "$f"; fi; done

# Copie réservée aux mises à jour automatiques : macOS interdit aux tâches de fond d'ouvrir Documents ou Bureau.
AUTO="$HOME/Library/Application Support/MyCam"
AGENT="$HOME/Library/LaunchAgents/fr.maradantom.mycam.maj.plist"
DEPOT=https://github.com/Maradantom/mycam

dire() { printf '\n▸ %s\n' "$*"; }
stop() { printf '\n✖ %s\n' "$*" >&2; exit 1; }

compiler() { # $1 = sdk, le reste = options de xcodebuild
  local sdk=$1 journal; shift
  mkdir -p build; journal="build/$sdk.log"
  dire "Compilation ($sdk)"
  if ! xcodebuild -project $APP.xcodeproj -target $APP -configuration Release -sdk "$sdk" \
       SYMROOT="$PWD/build" "$@" build > "$journal" 2>&1; then
    grep -E "error:|requires|No (profiles|Account)" "$journal" | sort -u | head -30 || true
    stop "La compilation a échoué. Journal complet : $journal"
  fi
  echo "Compilé."
}

trouver_iphone() { # affiche « identifiant<tab>nom<tab>modèle<tab>iOS »
  local liste; liste=$(mktemp)
  xcrun devicectl list devices --json-output "$liste" > /dev/null 2>&1 || true
  python3 - "$liste" <<'PY'
import json, sys
try:
    appareils = json.load(open(sys.argv[1]))["result"]["devices"]
except Exception:
    sys.exit(0)
def note(d):
    c = d.get("connectionProperties", {})
    return (c.get("transportType") == "wired", c.get("tunnelState") == "connected", c.get("tunnelState") != "unavailable")
iphones = [d for d in appareils
           if d.get("hardwareProperties", {}).get("platform") == "iOS"
           and d.get("hardwareProperties", {}).get("reality", "physical") == "physical"
           and d.get("connectionProperties", {}).get("pairingState") == "paired"
           and d.get("connectionProperties", {}).get("tunnelState") != "unavailable"]
if iphones:
    d = max(iphones, key=note)
    p, h = d.get("deviceProperties", {}), d.get("hardwareProperties", {})
    print("\t".join([d["identifier"], p.get("name", "iPhone"), h.get("marketingName", "?"), p.get("osVersionNumber", "?")]))
PY
  rm -f "$liste"
}

choisir_iphone() {
  local ligne; ligne=$(trouver_iphone)
  [ -n "$ligne" ] || stop "Aucun iPhone trouvé. Branche-le, déverrouille-le et vérifie que le Mode développeur est actif."
  ID=$(printf '%s' "$ligne" | cut -f1)
  dire "$(printf '%s' "$ligne" | cut -f2) ($(printf '%s' "$ligne" | cut -f3), iOS $(printf '%s' "$ligne" | cut -f4))"
}

lancer() { # options supplémentaires de devicectl
  xcrun devicectl device process launch --device "$ID" --terminate-existing "$@" "$BUNDLE" \
    || stop "L'app n'a pas pu s'ouvrir. Déverrouille l'iPhone. Si « Développeur non approuvé » s'affiche : Réglages > Général > VPN et gestion de l'appareil."
}

avertir() { osascript -e "display notification \"$1\" with title \"MyCam\"" > /dev/null 2>&1 || true; }

app_ouverte() { # vrai si MyCam tourne sur l'iPhone : l'installer couperait une prise en cours
  local liste; liste=$(mktemp)
  xcrun devicectl device info processes --device "$ID" --json-output "$liste" > /dev/null 2>&1 || { rm -f "$liste"; return 1; }
  if grep -q "/$APP.app/" "$liste"; then rm -f "$liste"; return 0; fi
  rm -f "$liste"; return 1
}

mise_a_jour() { # appelée toutes les 10 minutes par macOS
  local version faite="" quand=0 ligne
  date "+%d/%m %H:%M"
  git fetch -q origin main || { echo "Pas d'internet."; exit 0; }
  version=$(git rev-parse origin/main:MyCam)-$(git rev-parse origin/main:MyCam.xcodeproj)
  if [ -f .installe ]; then faite=$(cut -d' ' -f1 .installe); quand=$(cut -d' ' -f2 .installe); fi
  # Même version : on ne réinstalle qu'au bout de 5 jours, avant l'expiration du 7e.
  if [ "$faite" = "$version" ] && [ $(( $(date +%s) - quand )) -lt 432000 ]; then echo "À jour."; exit 0; fi
  if [ -f .echec ] && [ "$(cut -d' ' -f1 .echec)" = "$version" ] && [ $(( $(date +%s) - $(cut -d' ' -f2 .echec) )) -lt 21600 ]; then
    echo "Dernier essai raté, nouvel essai plus tard."; exit 0
  fi
  ligne=$(trouver_iphone)
  [ -n "$ligne" ] || { echo "Version en attente : iPhone hors de portée."; exit 0; }
  ID=$(printf '%s' "$ligne" | cut -f1)
  if app_ouverte; then echo "Version en attente : MyCam est ouverte."; exit 0; fi
  git reset -q --hard origin/main
  if (compiler iphoneos -allowProvisioningUpdates DEVELOPMENT_TEAM="$TEAM"); then
    if xcrun devicectl device install app --device "$ID" "build/Release-iphoneos/$APP.app"; then
      echo "$version $(date +%s)" > .installe; rm -f .echec
      if [ "$faite" = "$version" ]; then echo "Renouvelée pour 7 jours."; else echo "Installée."; avertir "Nouvelle version installée sur ton iPhone."; fi
    else echo "Installation impossible pour l'instant (iPhone verrouillé ?), nouvel essai dans 10 minutes."; fi
  else
    echo "$version $(date +%s)" > .echec; avertir "La mise à jour n'a pas pu être compilée. Lance : mycam.sh etat"
  fi
}

case "${1:-aide}" in
  auto)
    [ -n "${TEAM:-}" ] || stop "Il manque TEAM=... dans reglages.local."
    dire "Préparation des mises à jour automatiques"
    if [ -d "$AUTO/.git" ]; then git -C "$AUTO" fetch -q origin && git -C "$AUTO" reset -q --hard origin/main
    else git clone -q "$DEPOT" "$AUTO"; fi
    echo "TEAM=$TEAM" > "$AUTO/reglages.local"
    grep -q '^.installe$' "$AUTO/.git/info/exclude" || printf 'reglages.local\n.installe\n.echec\n.lanceur.sh\nmaj.log\n' >> "$AUTO/.git/info/exclude"
    mkdir -p "$HOME/Library/LaunchAgents"
    cat > "$AGENT" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>fr.maradantom.mycam.maj</string>
  <key>ProgramArguments</key><array>
    <string>/bin/bash</string><string>-c</string>
    <string>cd "\$HOME/Library/Application Support/MyCam" &amp;&amp; cp mycam.sh .lanceur.sh &amp;&amp; exec /bin/bash .lanceur.sh maj</string>
  </array>
  <key>StartInterval</key><integer>600</integer>
  <key>RunAtLoad</key><true/>
  <key>StandardOutPath</key><string>$AUTO/maj.log</string>
  <key>StandardErrorPath</key><string>$AUTO/maj.log</string>
</dict></plist>
PLIST
    launchctl bootout "gui/$(id -u)" "$AGENT" 2> /dev/null || true
    launchctl bootstrap "gui/$(id -u)" "$AGENT" || stop "macOS a refusé la tâche automatique."
    dire "C'est actif. Le Mac vérifie toutes les 10 minutes et installe dès que l'iPhone est sur le même Wi-Fi, déverrouillé, MyCam fermée."
    echo "Si macOS demande un mot de passe pour « codesign », entre celui de ta session et choisis Toujours autoriser."
    ;;
  maj) mise_a_jour ;;
  etat)
    if launchctl print "gui/$(id -u)/fr.maradantom.mycam.maj" > /dev/null 2>&1; then echo "Mises à jour automatiques : actives"; else echo "Mises à jour automatiques : arrêtées"; fi
    if [ -f "$AUTO/maj.log" ]; then tail -n 25 "$AUTO/maj.log"; fi
    ;;
  stop)
    launchctl bootout "gui/$(id -u)" "$AGENT" 2> /dev/null || true
    rm -f "$AGENT"; echo "Mises à jour automatiques arrêtées."
    ;;
  verif)
    dire "Xcode"; xcodebuild -version || stop "Xcode n'est pas prêt : ouvre-le une fois, puis réessaie."
    dire "Équipe de signature"; echo "${TEAM:-absente : ajoute TEAM=... dans reglages.local}"
    dire "Simulateur « $SIMU »"; xcrun simctl list devices available | grep -F "$SIMU (" || echo "Absent. Choisis-en un autre avec SIMU=\"nom\" ./mycam.sh simu"
    ligne=$(trouver_iphone); dire "iPhone"; if [ -n "$ligne" ]; then printf '%s\n' "$ligne" | cut -f2-; else echo "Aucun iPhone joignable"; fi
    ;;
  simu)
    compiler iphonesimulator ARCHS=arm64 CODE_SIGNING_ALLOWED=NO
    dire "Simulateur $SIMU"
    xcrun simctl boot "$SIMU" 2> /dev/null || true
    xcrun simctl bootstatus "$SIMU" > /dev/null || stop "Simulateur « $SIMU » introuvable. Liste : xcrun simctl list devices available"
    xcrun simctl install "$SIMU" "build/Release-iphonesimulator/$APP.app"
    for acces in camera microphone photos; do xcrun simctl privacy "$SIMU" grant $acces $BUNDLE 2> /dev/null || true; done
    xcrun simctl launch --terminate-running-process "$SIMU" $BUNDLE
    ;;
  iphone)
    [ -n "${TEAM:-}" ] || stop "Il manque TEAM=... dans reglages.local."
    choisir_iphone
    compiler iphoneos -allowProvisioningUpdates DEVELOPMENT_TEAM="$TEAM"
    dire "Installation"
    xcrun devicectl device install app --device "$ID" "build/Release-iphoneos/$APP.app" || stop "Installation refusée. Lis le message au-dessus."
    lancer
    dire "MyCam est lancée sur l'iPhone."
    ;;
  journal)
    choisir_iphone
    dire "Messages en direct (Ctrl+C pour arrêter)"
    lancer --console
    ;;
  plantage)
    python3 - <<'PY'
import glob, json, os, sys
f = glob.glob(os.path.expanduser("~/Library/Developer/Xcode/DeviceLogs/**/MyCam-*.ips"), recursive=True)
if not f: sys.exit("Aucun rapport. Ouvre Xcode > Window > Devices and Simulators > View Device Logs, puis réessaie.")
f = max(f, key=os.path.basename)
tete, corps = open(f).read().split("\n", 1)
tete, r = json.loads(tete), json.loads(corps)
print(os.path.basename(f), "|", tete.get("timestamp"), "| version", tete.get("app_version"), "| iOS", r.get("osVersion", {}).get("train"))
print("Exception :", r.get("exception", {}).get("type"), r.get("exception", {}).get("signal"), r.get("asi", ""))
images = r.get("usedImages", [])
def montrer(titre, trames):
    print("\n" + titre)
    for t in trames[:16]:
        i = t.get("imageIndex", -1)
        nom = images[i].get("name", "?") if 0 <= i < len(images) else "?"
        print("  %-24s %s %s" % (nom, t.get("symbol", hex(t.get("imageOffset", 0))), t.get("sourceLine", "")))
if r.get("lastExceptionBacktrace"): montrer("Origine de l'exception", r["lastExceptionBacktrace"])
for fil in r.get("threads", []):
    if fil.get("triggered"): montrer("Fil fautif : %s" % fil.get("queue", ""), fil.get("frames", []))
PY
    ;;
  *) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//' ;;
esac
