#!/bin/bash
# Publie une version Mac dont l'app se met à jour toute seule : construit l'app, la signe, la
# notarie, dépose l'archive dans la version GitHub et ajoute cette version au flux que les copies
# installées lisent (docs/appcast.xml, servi à
# https://atomtoto.github.io/LiteLLM-App/appcast.xml par GitHub Pages).
#
#   scripts/release-macos.sh 1.2                  # publie v1.2
#   scripts/release-macos.sh 1.2 --dry-run        # tout sauf l'envoi et le push
#   scripts/release-macos.sh 1.2 --no-notarize    # sans notarisation
#
# Mettre MARKETING_VERSION à 1.2 et augmenter CURRENT_PROJECT_VERSION avant de lancer (Sparkle
# compare le numéro de build, pas la version affichée : un build qui n'augmente pas ne serait
# jamais proposé — le script le refuse). Les notes de version s'écrivent ensuite sur GitHub.
#
# Sparkle n'installe qu'une version qui satisfait l'exigence de signature de la version installée :
# chaque version doit donc être signée par le même certificat que la précédente. L'identité vient
# de LITELLM_SIGN_IDENTITY si elle est définie, sinon du premier certificat Developer ID
# Application, Apple Distribution ou Apple Development de l'équipe du projet. Une signature ad-hoc
# est refusée ici plutôt que publiée : Sparkle ne pourrait jamais l'accepter.
#
# La notarisation n'a lieu qu'avec un certificat Developer ID Application, le seul qu'Apple
# accepte. Enregistrer les identifiants une fois, dans le profil lu (LITELLM_NOTARY_PROFILE change
# son nom) :
#
#   xcrun notarytool store-credentials litellm-app-notary \
#       --apple-id <votre identifiant Apple> --team-id TJ7B7U4PH4 --password <mot de passe d'app>
#
# La clé qui signe les archives est celle du compte « com.litellm.app » du trousseau (créée par
# `generate_keys --account com.litellm.app`, elle correspond à SUPublicEDKey dans Info.plist).
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
project="$root/LiteLLMApp.xcodeproj"
appcast="$root/docs/appcast.xml"
asset_name="LiteLLM-App-macOS.zip"
sparkle_account="com.litellm.app"

version="${1:-}"
if [ -z "$version" ] || [ "${version#--}" != "$version" ]; then
    echo "Usage: scripts/release-macos.sh <version> [--dry-run] [--no-notarize]" >&2
    exit 2
fi
shift
dry_run=false
notarize=true
for flag in "$@"; do
    case "$flag" in
        --dry-run) dry_run=true ;;
        --no-notarize) notarize=false ;;
        *) echo "Option inconnue '$flag'." >&2; exit 2 ;;
    esac
done
tag="v$version"
notary_profile="${LITELLM_NOTARY_PROFILE:-litellm-app-notary}"

if [ "$(uname -s)" != Darwin ]; then
    echo "Publier demande macOS et Xcode." >&2
    exit 2
fi
if [ ! -f "$appcast" ]; then
    echo "Flux introuvable : $appcast" >&2
    exit 2
fi
if ! "$dry_run"; then
    branch="$(git -C "$root" rev-parse --abbrev-ref HEAD)"
    [ "$branch" = main ] || { echo "Les versions se publient depuis main ; ici '$branch'." >&2; exit 2; }
    [ -z "$(git -C "$root" status --porcelain)" ] || {
        echo "Committer ou remiser vos changements d'abord : le flux est committé à la fin." >&2
        exit 2
    }
    gh auth status > /dev/null 2>&1 || { echo "gh n'est pas connecté : lancez gh auth login." >&2; exit 2; }
    if gh release view "$tag" > /dev/null 2>&1; then
        echo "La version $tag existe déjà." >&2
        exit 2
    fi
fi

work="$root/build/macos-$version"
rm -rf "$work"
mkdir -p "$work"

# --- Construire -----------------------------------------------------------------------------
# La signature est faite plus bas, à la main : Xcode en voudrait une automatique, et la version
# publiée doit être signée Developer ID pour être notarisée et acceptée par Sparkle.
echo "Construction de ${version}…"
if ! xcodebuild -project "$project" -scheme LiteLLMApp -configuration Release \
        -destination 'generic/platform=macOS' -derivedDataPath "$work/DerivedData" \
        build CODE_SIGNING_ALLOWED=NO > "$work/build.log" 2>&1; then
    tail -40 "$work/build.log" >&2
    exit 1
fi

app="$work/DerivedData/Build/Products/Release/LiteLLMApp.app"
plist="$app/Contents/Info.plist"
[ -d "$app" ] || { echo "Aucune app à $app." >&2; exit 1; }
built_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")"
built_build="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist")"
minimum_system="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$plist")"
bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")"
[ "$built_version" = "$version" ] || {
    echo "Le projet construit $built_version, pas $version : montez MARKETING_VERSION d'abord." >&2
    exit 1
}
# Sparkle compare CFBundleVersion : une version dont le build n'augmente pas passerait inaperçue.
newest="$(sed -n 's|.*<sparkle:version>\([0-9][0-9]*\)</sparkle:version>.*|\1|p' "$appcast" | sort -n | tail -1)"
if [ -n "$newest" ] && [ "$built_build" -le "$newest" ]; then
    echo "Le build $built_build n'est pas plus récent que $newest (déjà publié) :" >&2
    echo "augmentez CURRENT_PROJECT_VERSION avant de publier $tag." >&2
    exit 1
fi

# --- Signer ---------------------------------------------------------------------------------
settings="$(xcodebuild -project "$project" -scheme LiteLLMApp -configuration Release \
    -sdk macosx -showBuildSettings 2>/dev/null)"
team="$(printf '%s\n' "$settings" | sed -n 's/^ *DEVELOPMENT_TEAM = //p' | head -1)"

identity="${LITELLM_SIGN_IDENTITY:-}"
if [ -z "$identity" ]; then
    identities="$(security find-identity -v -p codesigning | sed -n 's/^ *[0-9]*) [0-9A-F]* "\(.*\)"$/\1/p')"
    for prefix in "Developer ID Application" "Apple Distribution" "Apple Development"; do
        candidates="$(printf '%s\n' "$identities" | grep -F "$prefix: " || true)"
        if [ -n "$candidates" ] && [ -n "$team" ]; then
            by_team="$(printf '%s\n' "$candidates" | grep -F "($team)" || true)"
            [ -n "$by_team" ] && candidates="$by_team"
        fi
        if [ -n "$candidates" ]; then
            identity="$(printf '%s\n' "$candidates" | head -1)"
            break
        fi
    done
fi
[ -n "$identity" ] || {
    echo "Aucun certificat de signature. Installez-en un, ou définissez LITELLM_SIGN_IDENTITY." >&2
    exit 1
}
echo "Signature avec : $identity"

# Apple ne notarise que les signatures Developer ID. Avec un autre certificat la version part
# comme avant : signée, mais Gatekeeper demande un clic droit ▸ Ouvrir la première fois.
if "$notarize" && [ "${identity#Developer ID Application:}" = "$identity" ]; then
    echo "Pas de notarisation : '$identity' n'est pas un certificat Developer ID Application." >&2
    notarize=false
fi

# Le code imbriqué d'abord : le framework Sparkle et ses services, puis l'app. `--deep` les
# parcourt dans cet ordre ; les services de Sparkle sont re-signés avec notre certificat, ce que
# sa documentation autorise hors d'un Archive/Export Xcode.
sign_flags=(--force --deep --sign "$identity" --options runtime)
"$notarize" && sign_flags+=(--timestamp)
codesign "${sign_flags[@]}" "$app"
codesign --verify --deep --strict "$app"

requirement="$(codesign -d -r- "$app" 2>&1 | sed -n 's/^designated => //p')"
case "$requirement" in
    cdhash*|"")
        echo "L'app est signée ad-hoc, ce que Sparkle refuse de mettre à jour. Vérifiez le certificat." >&2
        exit 1
        ;;
esac
echo "Exigence de signature : $requirement"

# --- Empaqueter -----------------------------------------------------------------------------
mkdir -p "$work/upload"
zip="$work/upload/$asset_name"
# `ditto` conserve la signature et les resource forks dont un .app a besoin ; `zip -r` non.
ditto -c -k --keepParent "$app" "$zip"

if "$notarize"; then
    echo "Envoi à Apple pour notarisation ; cela prend quelques minutes…"
    submission="$work/notarization.log"
    if ! xcrun notarytool submit "$zip" --keychain-profile "$notary_profile" --wait > "$submission" 2>&1; then
        tail -20 "$submission" >&2
        echo "La notarisation demande des identifiants dans le profil '$notary_profile' :" >&2
        echo "  xcrun notarytool store-credentials $notary_profile --apple-id … --team-id … --password …" >&2
        exit 1
    fi
    if ! grep -q "status: Accepted" "$submission"; then
        tail -5 "$submission" >&2
        submission_id="$(sed -n 's/^ *id: //p' "$submission" | head -1)"
        if [ -n "$submission_id" ]; then
            xcrun notarytool log "$submission_id" --keychain-profile "$notary_profile" 2>&1 | tail -40 >&2
        fi
        echo "Apple n'a pas accepté l'app pour la notarisation." >&2
        exit 1
    fi
    # Le ticket est agrafé dans le bundle, donc l'archive est refaite ensuite — et c'est cette
    # seconde archive que Sparkle signe et sert.
    xcrun stapler staple "$app"
    codesign --verify --deep --strict "$app"
    rm -f "$zip"
    ditto -c -k --keepParent "$app" "$zip"
    assessment="$(spctl -a -vvv -t exec "$app" 2>&1 || true)"
    printf '%s\n' "$assessment" | sed 's/^/  /'
    case "$assessment" in
        *rejected*) echo "Gatekeeper refuse toujours l'app après notarisation." >&2; exit 1 ;;
    esac
fi

# --- Signer l'archive avec la clé Sparkle ---------------------------------------------------
resolved="$project/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
sparkle_version="$(python3 - "$resolved" <<'PY'
import json, sys
with open(sys.argv[1]) as handle:
    pins = json.load(handle)["pins"]
print(next(pin["state"]["version"] for pin in pins if pin["identity"] == "sparkle"))
PY
)"
tools="$root/build/sparkle-tools-$sparkle_version"
if [ ! -x "$tools/bin/sign_update" ]; then
    echo "Téléchargement des outils Sparkle $sparkle_version…"
    mkdir -p "$tools"
    curl -fsSL "https://github.com/sparkle-project/Sparkle/releases/download/$sparkle_version/Sparkle-for-Swift-Package-Manager.zip" \
        -o "$work/Sparkle.zip"
    unzip -q "$work/Sparkle.zip" -d "$tools"
fi
signed="$("$tools/bin/sign_update" --account "$sparkle_account" "$zip")"   # sparkle:edSignature="…" length="…"
signature="$(printf '%s\n' "$signed" | sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p')"
length="$(printf '%s\n' "$signed" | sed -n 's/.*length="\([0-9]*\)".*/\1/p')"
[ -n "$signature" ] && [ -n "$length" ] || { echo "sign_update a échoué : $signed" >&2; exit 1; }

url="https://github.com/atomtoto/LiteLLM-App/releases/download/$tag/$asset_name"
published="$(date -u '+%a, %d %b %Y %H:%M:%S +0000')"

# --- Publier --------------------------------------------------------------------------------
if "$dry_run"; then
    echo
    echo "Simulation : rien n'a été envoyé ni committé."
    echo "  app    : $zip"
    echo "  flux   : $url"
    echo "  version $built_build ($built_version), macOS $minimum_system, bundle $bundle_id"
    echo "  edSignature: $signature"
    exit 0
fi

echo "Envoi vers la version ${tag}…"
if gh release view "$tag" > /dev/null 2>&1; then
    gh release upload "$tag" "$zip" --clobber
else
    # Pas encore de version : ceci crée l'étiquette et la version, les notes se corrigent ensuite.
    gh release create "$tag" "$zip" --title "$tag" --generate-notes \
        --notes "Version Mac, publiée par scripts/release-macos.sh."
fi

echo "Ajout de $tag au flux…"
python3 - "$appcast" "$built_build" "$built_version" "$minimum_system" "$url" "$signature" \
    "$length" "$published" "$tag" <<'PY'
import sys

path, build, version, minimum, url, signature, length, published, tag = sys.argv[1:]
marker = "\t\t<!-- La prochaine version se place juste sous cette ligne. -->\n"
entry = f"""\t\t<item>
\t\t\t<title>Version {version}</title>
\t\t\t<pubDate>{published}</pubDate>
\t\t\t<sparkle:version>{build}</sparkle:version>
\t\t\t<sparkle:shortVersionString>{version}</sparkle:shortVersionString>
\t\t\t<sparkle:minimumSystemVersion>{minimum}</sparkle:minimumSystemVersion>
\t\t\t<sparkle:releaseNotesLink>https://github.com/atomtoto/LiteLLM-App/releases/tag/{tag}</sparkle:releaseNotesLink>
\t\t\t<enclosure url="{url}" sparkle:edSignature="{signature}" length="{length}" type="application/octet-stream" />
\t\t</item>
"""

with open(path, encoding="utf-8") as handle:
    feed = handle.read()
if marker not in feed:
    sys.exit("docs/appcast.xml a perdu sa ligne repère ; restaurez-la et relancez.")
if url in feed:
    sys.exit(f"{tag} est déjà dans le flux.")
with open(path, "w", encoding="utf-8") as handle:
    handle.write(feed.replace(marker, marker + entry, 1))
PY

python3 -c "import xml.etree.ElementTree as ET, sys; ET.parse(sys.argv[1])" "$appcast"

git -C "$root" add "$appcast"
git -C "$root" commit -q -m "Publie $tag dans le flux de mises à jour"
git -C "$root" push -q origin main

echo
echo "$tag publiée."
echo "  archive : $zip"
echo "  flux    : https://atomtoto.github.io/LiteLLM-App/appcast.xml (en ligne dans une minute ou deux)"
echo "  notes   : https://github.com/atomtoto/LiteLLM-App/releases/tag/$tag"
