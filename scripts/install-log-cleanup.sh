#!/bin/bash
# Per-user fallback for periods when the menu bar app has been quit.
# Never opens the GUI or grants permissions.
set -euo pipefail
label=local.vocamac.live.log-expiry
domain="gui/$(id -u)"
plist="$HOME/Library/LaunchAgents/$label.plist"
if [[ "${1:-}" == --remove ]]; then
    launchctl bootout "$domain/$label" 2>/dev/null || true
    rm -f "$plist"
    exit 0
fi
app='/Applications/VocaMac Live.app'
test "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" = local.vocamac.live
codesign --verify --strict --deep "$app"
mkdir -p "$HOME/Library/LaunchAgents"
umask 077
draft="$(mktemp "$HOME/Library/LaunchAgents/.$label.XXXXXX")"
trap 'rm -f "$draft"' EXIT
cat > "$draft" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>local.vocamac.live.log-expiry</string>
    <key>ProcessType</key><string>Background</string>
    <key>RunAtLoad</key><true/>
    <key>StartInterval</key><integer>60</integer>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/sh</string>
        <string>-c</string>
        <string><![CDATA[
binary='/Applications/VocaMac Live.app/Contents/MacOS/VocaMac'
[ -x "$binary" ] || exit 0
/usr/bin/pgrep -u "$(/usr/bin/id -u)" -x VocaMac >/dev/null && exit 0
dir="$HOME/Library/Application Support/VocaMac Live/logs"
for path in "$dir"/vocamac.log "$dir"/vocamac.[123].log; do
    if [ -s "$path" ]; then exec "$binary" --prune-diagnostics; fi
done
exit 0
        ]]></string>
    </array>
</dict>
</plist>
PLIST
plutil -lint "$draft"
if launchctl print "$domain/$label" >/dev/null 2>&1; then
    launchctl bootout "$domain/$label"
fi
mv "$draft" "$plist"
launchctl bootstrap "$domain" "$plist"
