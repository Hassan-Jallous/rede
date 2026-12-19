#!/bin/bash
# Publish a reviewed, notarized DMG. Does not upload any credentials or models separately.
set -euo pipefail
repo=Hassan-Jallous/rede
version="${1:?Usage: scripts/publish-rede.sh VERSION DMG NOTES}"
file="${2:?Missing DMG}"
notes="${3:?Missing release notes}"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || exit 1
test "$(basename "$file")" = "Rede-$version-arm64.dmg"
test -s "$notes"
test "$(stat -f %z "$file")" -lt 2147483648
test -z "$(git status --porcelain)" || { echo "Commit the reviewed source first"; exit 1; }
head="$(git rev-parse HEAD)"
test "$head" = "$(gh api "repos/$repo/commits/$head" --jq .sha)"
out="$(mktemp -d)"
mkdir -p "$out/mnt"
trap 'hdiutil detach "$out/mnt" >/dev/null 2>&1 || true' EXIT
hdiutil verify "$file" >"$out/verify.log"
hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$out/mnt" "$file" >"$out/attach.log"
app="$out/mnt/Rede.app"
test "$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" = "$version"
test "$(plutil -extract LiveUpdateChannel raw "$app/Contents/Info.plist")" = true
codesign --verify --strict --deep -R='identifier "local.vocamac.live" and anchor apple generic and certificate leaf[subject.OU] = "29GTMLPS48" and certificate leaf[field.1.2.840.113635.100.6.1.13]' "$app"
xcrun stapler validate "$app"
spctl --assess --type execute -vv "$app"
unzip -tq "$out/mnt/Quellcode.zip"
hdiutil detach "$out/mnt" >/dev/null
trap - EXIT
tag="v$version"
asset="$(basename "$file")"
checksum="$(shasum -a 256 "$file" | cut -d' ' -f1)"
printf '%s  %s\n' "$checksum" "$asset" > "$out/$asset.sha256"
# The in-app updater requires the versioned name. Keep a second, identical
# download at releases/latest/download/Rede.dmg for first-time installs.
trap 'rm -f "$out/Rede.dmg"' EXIT
cp "$file" "$out/Rede.dmg"
gh release create "$tag" --repo "$repo" --target "$head" --draft --title "Rede $version" --notes-file "$notes"
gh release upload "$tag" "$file" "$out/$asset.sha256" "$out/Rede.dmg#Rede für Mac herunterladen" --repo "$repo"
rid="$(gh release view "$tag" --repo "$repo" --json databaseId --jq .databaseId)"
for name in "$asset" Rede.dmg; do
    remote="$(gh api "repos/$repo/releases/$rid" --jq ".assets[] | select(.name==\"$name\") | .digest")"
    test "sha256:$checksum" = "$remote" || { echo "Digest mismatch for $name. Release remains a draft."; exit 1; }
done
gh release edit "$tag" --repo "$repo" --draft=false --latest
gh release view "$tag" --repo "$repo" --json url --jq .url
