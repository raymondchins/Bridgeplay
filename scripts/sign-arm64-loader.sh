#!/bin/bash
# Signs the arm64 engine for distribution: every Mach-O file with the Developer ID, hardened
# runtime and a secure timestamp, and the Wine loader (lib/wine/aarch64-unix/wine.app) also
# with its provisioning profile and com.apple.developer.cross-architecture-support, which
# FEX needs for hardware TSO and 4 KiB pages. With --notarize it then submits the engine to
# Apple, staples the loader and checks Gatekeeper's verdict. See docs/ARM64-ENGINE.md.
#
#   scripts/sign-arm64-loader.sh <path/to/Bridgeplay ARM64.app> [--notarize]
#
# Env: BRIDGEPLAY_SIGN_IDENTITY     (default "Developer ID Application: Raymond Chin (AF38EA29BA)")
#      BRIDGEPLAY_LOADER_PROFILE    the loader's Developer ID provisioning profile (required)
#      BRIDGEPLAY_NOTARY_PROFILE    notarytool keychain profile (default "bridgeplay-notary")
#
# Never re-sign the loader ad hoc afterwards: that drops the entitlement and FEX falls back to
# software TSO, or the loader cannot map its 4 KiB pages at all.

set -euo pipefail

die() { echo "==> error: $*" >&2; exit 1; }
step() { echo "==> $*"; }

[ "$#" -ge 1 ] && [ -d "$1" ] || die "usage: $0 <path/to/Bridgeplay ARM64.app> [--notarize]"
bundle=$1
notarize=0
case ${2:-} in
  --notarize) notarize=1 ;;
  '') ;;
  *) die "unknown option $2" ;;
esac
root=$bundle/Contents/SharedSupport/CrossOver
app=$root/lib/wine/aarch64-unix/wine.app
[ -d "$app" ] || die "$app not found"
identity=${BRIDGEPLAY_SIGN_IDENTITY:-"Developer ID Application: Raymond Chin (AF38EA29BA)"}
profile=${BRIDGEPLAY_LOADER_PROFILE:-}
[ -f "$profile" ] || die "set BRIDGEPLAY_LOADER_PROFILE to the loader's .provisionprofile"
notary=${BRIDGEPLAY_NOTARY_PROFILE:-bridgeplay-notary}
security find-identity -v -p codesigning | grep -F "\"$identity\"" >/dev/null || die "no signing identity \"$identity\""

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# The profile decides the loader's bundle id and its entitlements.
security cms -D -i "$profile" > "$work/profile.plist"
pb() { /usr/libexec/PlistBuddy -c "Print :$1" "$work/profile.plist"; }
team=$(pb TeamIdentifier:0)
appid=$(pb Entitlements:com.apple.application-identifier)
[ "$(pb Entitlements:com.apple.developer.cross-architecture-support 2>/dev/null)" = true ] \
  || die "the profile does not grant cross-architecture-support"
case $identity in *"($team)") ;; *) die "the profile is for team $team, not \"$identity\"" ;; esac
expires=$(pb ExpirationDate)
step "profile $(pb Name) (team $team, App ID $appid, expires $expires)"

# allow-dyld-environment-variables: the run script's launcher starts the loader with
# DYLD_INSERT_LIBRARIES (Steam's overlay, Bridgeplay's overlay-shim), which the hardened runtime
# would otherwise drop. Library validation is off, so the inserted dylibs need no team match.
cat > "$work/entitlements.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>com.apple.application-identifier</key><string>$appid</string>
<key>com.apple.developer.team-identifier</key><string>$team</string>
<key>com.apple.developer.cross-architecture-support</key><true/>
<key>com.apple.security.cs.allow-dyld-environment-variables</key><true/>
<key>com.apple.security.cs.allow-jit</key><true/>
<key>com.apple.security.cs.disable-executable-page-protection</key><true/>
<key>com.apple.security.cs.disable-library-validation</key><true/>
<key>com.apple.security.custom-x18-abi-toggle</key><true/>
<key>com.apple.security.device.audio-input</key><true/>
</dict></plist>
EOF

sign() { codesign --force --options runtime --timestamp --sign "$identity" "$@"; }

# Everything but the loader first: unix halves, the wineserver, bundled libraries.
step "signing the Mach-O files"
count=0
while IFS= read -r -d '' f; do
  case $f in "$app"/*) continue ;; esac
  [[ $(file -b "$f") == Mach-O* ]] || continue
  sign "$f" 2>"$work/err" || { cat "$work/err" >&2; die "codesign failed for $f"; }
  count=$((count + 1))
done < <(find "$root" -type f -print0)
step "signed $count files"

step "signing the loader"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier ${appid#"$team".}" "$app/Contents/Info.plist"
# A game's process is this loader: the category lets macOS turn Game Mode on for it.
plutil -replace LSApplicationCategoryType -string public.app-category.games "$app/Contents/Info.plist"
cp "$profile" "$app/Contents/embedded.provisionprofile"
sign --entitlements "$work/entitlements.plist" "$app"

# Checks: valid deep signature, the entitlement and profile in place, a timestamp.
codesign --verify --strict --deep --verbose=1 "$app"
grep -q cross-architecture-support <<<"$(codesign -d --entitlements - --xml "$app" 2>/dev/null)" \
  || die "the loader lost cross-architecture-support"
info=$(codesign -dvv "$app" 2>&1)
grep -q '^Timestamp=' <<<"$info" || die "the loader has no secure timestamp"
grep -q 'flags=.*runtime' <<<"$info" || die "the loader has no hardened runtime"
[ -f "$app/Contents/embedded.provisionprofile" ] || die "the loader has no embedded profile"
[ "$(plutil -extract LSApplicationCategoryType raw -o - "$app/Contents/Info.plist")" = public.app-category.games ] \
  || die "the loader is not in the games category"
while IFS= read -r -d '' f; do
  [[ $(file -b "$f") == Mach-O* ]] || continue
  codesign --verify --strict "$f" 2>/dev/null || die "invalid signature: $f"
  grep -q "^TeamIdentifier=$team" <<<"$(codesign -dvv "$f" 2>&1)" || die "not signed by $team: $f"
done < <(find "$root" -type f -print0)
step "signatures verified"

[ "$notarize" = 1 ] || { step "not notarized (pass --notarize)"; exit 0; }

# notarytool takes a zip. The folder in it is not an .app (it has no executable of its own);
# tickets are issued per code signature, so they cover the files wherever they are installed.
step "notarizing (profile $notary), usually a few minutes"
ditto -c -k --keepParent "$root" "$work/engine.zip"
xcrun notarytool submit "$work/engine.zip" --keychain-profile "$notary" --wait \
  --output-format json > "$work/result.json" || { cat "$work/result.json" >&2; die "notarytool submit failed"; }
id=$(plutil -extract id raw -o - "$work/result.json" 2>/dev/null || true)
status=$(plutil -extract status raw -o - "$work/result.json" 2>/dev/null || true)
if [ "$status" != Accepted ]; then
  [ -z "$id" ] || xcrun notarytool log "$id" --keychain-profile "$notary" >&2 || true
  die "notarization: ${status:-no status} (submission ${id:-unknown})"
fi
step "notarized (submission $id)"
xcrun stapler staple "$app" || echo "==> warning: stapling the loader failed; Gatekeeper checks online" >&2
spctl --assess --type execute --verbose=2 "$app" 2>&1 | tee "$work/spctl"
grep -q 'source=Notarized Developer ID' "$work/spctl" || die "Gatekeeper does not report Notarized Developer ID"
