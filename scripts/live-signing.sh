# Sourced by build.sh for local release updates on this Mac.
# Reuse the installed app's identity even if another signing key is added.
live_update_identity() {
    local installed="$1" signer fingerprint
    codesign --verify --strict --deep -R='identifier "local.vocamac.live" and anchor apple generic' "$installed" || return 1
    signer=$(codesign -dvvv "$installed" 2>&1 | sed -n 's/^Authority=//p' | head -1)
    case "$signer" in
        "Apple Development: "*|"Developer ID Application: "*) ;;
        *) echo "Unrecognized VocaMac Live signing identity." >&2; return 1 ;;
    esac
    fingerprint=$(security find-identity -v -p codesigning |
        awk -F'"' -v signer="$signer" '$2 == signer { split($1, parts, " "); print parts[2] }')
    if ! [[ "$fingerprint" =~ ^[[:xdigit:]]{40}$ ]]; then
        echo "VocaMac Live needs one matching, valid signing identity. Check Keychain." >&2
        return 1
    fi
    if [[ -n "${CODE_SIGN_IDENTITY:-}" && "$CODE_SIGN_IDENTITY" != "$signer" && "$CODE_SIGN_IDENTITY" != "$fingerprint" ]]; then
        echo "Refusing a signing change for the installed VocaMac Live." >&2
        return 1
    fi
    printf '%s\n' "$fingerprint"
}

verify_live_update() {
    local installed="$1" candidate="$2" requirement team
    requirement=$(codesign -d -r- "$installed" 2>&1 | sed -n 's/^designated => //p')
    team=$(codesign -dvvv "$installed" 2>&1 | sed -n 's/^TeamIdentifier=//p')
    [[ -n "$requirement" && "$team" =~ ^[A-Z0-9]{10}$ ]] || return 1
    codesign --verify --deep --strict -R="($requirement) and certificate leaf[subject.OU] = \"$team\"" "$candidate" || return 1
    codesign --verify --strict "$candidate/Contents/lib/llama.framework"
}
