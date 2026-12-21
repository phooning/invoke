#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
configuration="${1:-Release}"
mode="${2:-}"
settings=()
identifier=com.asynthetic.invoke
case "$configuration:$mode" in
    Debug:|Release:) ;;
    Debug:--adhoc|Release:--adhoc) settings+=(CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM=) ;;
    Release:--qualification)
        identifier=com.asynthetic.invoke.qualification
        settings+=(CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= "PRODUCT_BUNDLE_IDENTIFIER=$identifier") ;;
    *) echo "Usage: Scripts/build.sh [Debug|Release] [--adhoc|--qualification]" >&2; exit 2 ;;
esac
case "$mode" in
    --adhoc) default_derived="$PWD/.build/adhoc" ;;
    --qualification) default_derived="$PWD/.build/desktop" ;;
    *) default_derived="$PWD/.build/xcode" ;;
esac
derived="${INVOKE_DERIVED_DATA:-$default_derived}"
if [[ -n "${INVOKE_BUILD_NUMBER:-}" ]]; then
    settings+=("CURRENT_PROJECT_VERSION=$INVOKE_BUILD_NUMBER")
fi
mkdir -p "$PWD/.build"
log="$PWD/.build/build-$configuration${mode:+-${mode#--}}.log"
if ! xcodebuild -project invoke.xcodeproj -scheme invoke -destination 'platform=macOS' \
        -configuration "$configuration" -derivedDataPath "$derived" ${settings[@]+"${settings[@]}"} build > "$log" 2>&1; then
    tail -100 "$log" >&2
    exit 1
fi
application="$derived/Build/Products/$configuration/invoke.app"
/usr/bin/codesign --verify --strict "$application"
signature=$(/usr/bin/codesign --display --verbose=4 "$application" 2>&1)
if ! grep -Fxq "Identifier=$identifier" <<< "$signature"; then
    echo "Unexpected signing identifier: $application" >&2
    exit 1
fi
# Xcode's ad-hoc Debug signing leaves the runtime flag off for its debug dylib.
if [[ "$configuration" == Release ]] && ! grep -Eq '^CodeDirectory .*flags=.*\([^)]*runtime[),]' <<< "$signature"; then
    echo "Missing hardened runtime on Release build: $application" >&2
    exit 1
fi
if [[ -z "$mode" ]]; then
    grep -q '^Authority=Apple Development:' <<< "$signature" || { echo "Apple Development signature missing." >&2; exit 1; }
else
    grep -Fxq 'Signature=adhoc' <<< "$signature" || { echo "Ad-hoc signature missing." >&2; exit 1; }
fi
printf '%s\n' "$application"
