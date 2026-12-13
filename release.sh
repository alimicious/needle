#!/bin/bash
# Publishes a new version of Needle. Installed copies find it within a few hours (or straight away
# with Check for Updates…) and update themselves.
#
#   ./release.sh 0.2.0                       bump VERSION to 0.2.0, commit, build, publish
#   ./release.sh 0.2.0 --notes "Fixed …"     the same, with your own release notes
#   ./release.sh                             publish the version already in VERSION
#
# Without --notes, the notes list the commit messages since the last release.
# Commit your changes first. It builds for Apple Silicon and Intel, signs the zip with the update
# key in your Keychain, pushes, creates the GitHub release, then downloads it back and runs the
# real updater against it to prove installed copies will accept it.
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="Needle"
IDENTITY="ShotShelf Code Signing"       # code-signing certificate; keeps the Spotify permission across updates
KEY_NAME="Needle update signing key"     # private key the app's built-in public key checks updates against
FEED="https://api.github.com/repos/alimicious/needle/releases/latest"

NEW_VERSION=""
NOTES=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --notes) NOTES="${2:-}"; shift 2 ;;
        [0-9]*) NEW_VERSION="$1"; shift ;;
        *) echo "Usage: ./release.sh [version] [--notes \"text\"]" >&2; exit 1 ;;
    esac
done

GH=$(command -v gh || true)
[[ -z "$GH" && -x "$HOME/.local/bin/gh" ]] && GH="$HOME/.local/bin/gh"
if [[ -z "$GH" ]]; then
    echo "The GitHub CLI (gh) isn't installed." >&2
    exit 1
fi

# Everything that could stop the release is checked before anything is changed.
if [[ -n "$(git status --porcelain)" ]]; then
    echo "Commit your changes before releasing." >&2
    exit 1
fi
if ! git remote get-url origin >/dev/null 2>&1; then
    echo "This repo has no GitHub remote yet." >&2
    exit 1
fi
if [[ -n "$NEW_VERSION" && ! "$NEW_VERSION" =~ ^[0-9]+(\.[0-9]+)*$ ]]; then
    echo "\"$NEW_VERSION\" isn't a version number like 0.2.0." >&2
    exit 1
fi
VERSION=${NEW_VERSION:-$(cat VERSION)}
TAG="v$VERSION"
ZIP="build/$APP_NAME-$VERSION.zip"
if "$GH" release view "$TAG" >/dev/null 2>&1; then
    echo "Release $TAG already exists; pass a newer version, e.g. ./release.sh 1.2.3" >&2
    exit 1
fi
if ! security find-certificate -c "$IDENTITY" >/dev/null 2>&1; then
    echo "No \"$IDENTITY\" certificate in your Keychain; releases must be signed with it" \
         "so the Spotify permission carries over between versions." >&2
    exit 1
fi
if ! security find-generic-password -s "$KEY_NAME" >/dev/null 2>&1; then
    echo "No \"$KEY_NAME\" in your Keychain, so the update can't be signed." >&2
    exit 1
fi

if [[ -n "$NEW_VERSION" && "$NEW_VERSION" != "$(cat VERSION)" ]]; then
    echo "$NEW_VERSION" > VERSION
    git commit -q -m "$APP_NAME $NEW_VERSION" VERSION
    echo "Bumped VERSION to $NEW_VERSION and committed it."
fi

./build.sh --universal
BIN="build/$APP_NAME.app/Contents/MacOS/$APP_NAME"

# Refuse to publish anything that mentions this Mac: home folder path or account name. The symbol
# list is read whole before matching, because `nm | grep -q` under pipefail can turn a match into a pass.
ME="${USER:-$(id -un)}"
if /usr/bin/grep -rlaF -e "$HOME" -e "/Users/$ME" "build/$APP_NAME.app" >/dev/null \
    || [[ $(nm -ap "$BIN" 2>/dev/null) == *"$ME"* ]]; then
    echo "The app contains this Mac's home folder or username; not publishing." >&2
    exit 1
fi

rm -f "$ZIP" "$ZIP.sig"
# Leave out macOS file metadata (extended attributes) so the zip carries nothing about this Mac.
ditto -c -k --norsrc --noextattr --keepParent "build/$APP_NAME.app" "$ZIP"
# The key goes in through stdin, so it never shows up in a command line or the process list.
security find-generic-password -s "$KEY_NAME" -w | "$BIN" --sign-update "$ZIP" > "$ZIP.sig"
"$BIN" --verify-update "$ZIP" "$ZIP.sig"

if [[ -z "$NOTES" ]]; then
    PREVIOUS=$(git describe --tags --abbrev=0 2>/dev/null || true)
    if [[ -n "$PREVIOUS" ]]; then
        NOTES=$(git log "$PREVIOUS..HEAD" --no-merges --format='- %s' | grep -v -x -F -e "- $APP_NAME $VERSION" || true)
    fi
    NOTES=${NOTES:-First release.}
fi

BRANCH=$(git rev-parse --abbrev-ref HEAD)
git push -u origin "$BRANCH"
"$GH" release create "$TAG" "$ZIP" "$ZIP.sig" --target "$(git rev-parse HEAD)" --title "$APP_NAME $VERSION" --notes-file - <<NOTES_END
$NOTES

## Install

1. Download **$APP_NAME-$VERSION.zip** below and double-click it to unzip.
2. Drag **$APP_NAME** into your **Applications** folder and open it.
3. macOS will say it can't verify the app, because it isn't notarized by Apple. Click **Done**, then open **System Settings → Privacy & Security**, scroll down and click **Open Anyway**. You only need to do this once.
4. Play something in Spotify or Apple Music, right-click the cog in your menu bar and choose **Connect to Spotify…** (or **Connect to Apple Music…**), then click **OK** when macOS asks.

Already have Needle? It updates itself: within a few hours, or straight away with right-click → Settings → **Check for Updates…**

Requires macOS 26 or later and Spotify or Apple Music. Runs on Apple Silicon and Intel Macs. Needle controls Spotify or the Music app on your Mac, loads album art from Spotify (Apple Music's comes from the song itself), and checks GitHub for updates. It collects nothing.
NOTES_END

# Prove it: a copy of the app in a scratch folder fetches the live release the way installed copies
# will, checks its signature and installs it over itself. GitHub's "latest" feed can keep listing the
# previous release for a minute or two, so a fresh copy tries again until it installs this version.
INSTALLED=""
for attempt in $(seq 1 24); do
    CHECK=$(mktemp -d)
    ditto "build/$APP_NAME.app" "$CHECK/$APP_NAME.app"
    "$BIN" --test-update "$FEED" "$CHECK" --pretend-version 0 > "$CHECK/result.txt" 2>&1 || true
    INSTALLED=""
    if grep -q "^installed" "$CHECK/result.txt"; then
        INSTALLED=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$CHECK/$APP_NAME.app/Contents/Info.plist")
    fi
    [[ "$INSTALLED" == "$VERSION" ]] && { rm -rf "$CHECK"; break; }
    RESULT=$(cat "$CHECK/result.txt")
    rm -rf "$CHECK"
    sleep 10
done
if [[ "$INSTALLED" != "$VERSION" ]]; then
    echo "$RESULT" >&2
    if [[ -n "$INSTALLED" ]]; then
        echo "Published, but after 4 minutes GitHub still serves $INSTALLED as the latest release. Look at the release on GitHub." >&2
    else
        echo "Published, but installed copies couldn't fetch and verify it. Look at the release on GitHub." >&2
    fi
    exit 1
fi
echo "Published $APP_NAME $VERSION. Installed copies will update to it."
