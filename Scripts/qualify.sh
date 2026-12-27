#!/bin/bash
# Deterministic unit and integration tests by default. Desktop layers are explicit.
set -euo pipefail
cd "$(dirname "$0")/.."
output="$PWD/.build/qualification"
mkdir -p "$output"
core=(invoke/Search.swift invoke/Filesystem.swift invoke/Tools.swift invoke/Arithmetic.swift invoke/Catalog.swift
      invoke/SearchController.swift invoke/Interaction.swift invoke/Diagnostics.swift)
compile() {
    local name="$1"; shift
    xcrun swiftc -swift-version 6 -O -module-cache-path "$output/modules" "$@" -o "$output/$name"
}
case "${1:-}" in
    --signing)
        case "${2:-}" in
            ""|--adhoc) ;;
            *) echo "Usage: Scripts/qualify.sh --signing [--adhoc]" >&2; exit 2 ;;
        esac
        signing="$output/signing${2:+-adhoc}"
        mkdir -p "$signing"
        for revision in 1 2; do
            app=$(INVOKE_DERIVED_DATA="$signing/$revision" INVOKE_BUILD_NUMBER="$revision" Scripts/build.sh Release "${2:-}")
            version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$app/Contents/Info.plist")
            [[ "$version" == "$revision" ]] || { echo "Unexpected build number: $version" >&2; exit 1; }
            signature=$(/usr/bin/codesign -dv --verbose=4 "$app" 2>&1)
            printf 'Release %s\n' "$version"
            sed -nE '/^(Identifier|Authority|TeamIdentifier|CDHash|CodeDirectory|Signature)[ =]/p' <<< "$signature"
            /usr/bin/codesign -d --entitlements - "$app" > "$signing/$revision.entitlements"
            if [[ -s "$signing/$revision.entitlements" ]]; then
                cat "$signing/$revision.entitlements"
                echo "Unexpected Release entitlements." >&2
                exit 1
            fi
            echo "Entitlements: none"
            /usr/bin/codesign -d -r - "$app" 2>&1 | sed -nE 's/^(# )?designated => /=/p' > "$signing/$revision.requirement"
            [[ -s "$signing/$revision.requirement" ]]
            cat "$signing/$revision.requirement"
            /usr/bin/codesign --verify --strict -R "$(cat "$signing/$revision.requirement")" "$app"
            apps[$revision]="$app"
            hashes[$revision]=$(sed -n 's/^CDHash=//p' <<< "$signature")
        done
        [[ -n "${hashes[1]}" && -n "${hashes[2]}" && "${hashes[1]}" != "${hashes[2]}" ]] ||
            { echo "Expected two distinct signed revisions." >&2; exit 1; }
        for revision in 1 2; do
            other=$((3 - revision))
            if /usr/bin/codesign --verify --strict -R "$(cat "$signing/$revision.requirement")" "${apps[other]}"; then
                [[ "${2:-}" != --adhoc ]] || { echo "Ad-hoc revisions unexpectedly share a requirement" >&2; exit 1; }
                echo "Release $other satisfies Release $revision's designated requirement"
            else
                [[ "${2:-}" == --adhoc ]] || exit 1
                echo "Release $other is rejected by Release $revision's ad-hoc requirement (expected)"
            fi
        done ;;
    ""|--stress|--soak|--indexed|--catalog)
        compile qualify "${core[@]}" invoke/HotKey.swift Tests/Support.swift Tests/Qualification.swift \
            Tests/InteractionTests.swift Tests/PublicationTests.swift Tests/FileActionTests.swift \
            Tests/Corpus.swift Tests/SearchTests.swift
        exec "$output/qualify" "$@" ;;
    --explain)
        # Explains one query, or one application, on this Mac. Prints local paths and stores nothing.
        compile explain "${core[@]}" Tests/Support.swift Tests/Corpus.swift Tests/Explain.swift
        exec "$output/explain" "${@:2}" ;;
    --interface)
        # Shows the launcher panel. Keys stay inside the test process.
        compile presentation "${core[@]}" invoke/Palette.swift Tests/Presentation.swift &
        first=$!
        compile interface "${core[@]}" invoke/Palette.swift invoke/EditingMenu.swift Tests/Support.swift Tests/Interface.swift
        wait "$first"
        if [[ "${2:-}" == --compile-only ]]; then exit 0; fi
        "$output/presentation"
        exec "$output/interface" "${@:2}" ;;
    --desktop)
        # Takes the keyboard for about a minute. Uses a separate bundle identifier, so the
        # installed copy and its settings stay as they are. Extra: --soak N or --idle N.
        app=$(Scripts/build.sh Release --qualification)
        compile desktop Tests/Support.swift Tests/Desktop.swift
        if [[ "${2:-}" == --compile-only ]]; then exit 0; fi
        fixture="$(mktemp -d /private/tmp/invoke-desktop.XXXXXX)"
        trap 'rm -rf "$fixture"' EXIT
        for index in $(seq 1 80); do echo "item $index" > "$fixture/item-$index.txt"; done
        INVOKE_DESKTOP_FIXTURE="$fixture" "$output/desktop" "$app" "${@:2}" ;;
    *) echo "Usage: Scripts/qualify.sh [--stress|--soak|--indexed|--catalog|--explain <query>|--explain --application <id>|--explain --corpus|--interface [--compile-only]|--signing [--adhoc]|--desktop [--compile-only|--soak N|--idle N]]" >&2; exit 2 ;;
esac
