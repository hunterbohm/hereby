#!/bin/bash
# Builds the release binaries and assembles an unsigned app bundle at APP. Usage: assemble-app.sh APP VERSION
# build-app.sh (source builds, local signing) and release.sh (Developer ID signing) both start from this bundle, and both
# sign its Contents/Helpers/hereby-mic before the bundle.
set -euo pipefail
umask 077
if [[ $# -ne 2 ]]; then printf 'usage: assemble-app.sh APP VERSION\n' >&2; exit 2; fi
app="$1"
version="$2"
package_dir="$(cd "$(dirname "$0")/.." && pwd)"
dev_dir="${DEVELOPER_DIR:-$(xcode-select -p 2>/dev/null || true)}"
# CLT 27.2's MacOSX27.2.sdk uses SwiftUIMacros for @State, which only full Xcode ships; fall back to MacOSX26.sdk when present.
if [[ -z "${SDKROOT:-}" && "$dev_dir" == /Library/Developer/CommandLineTools && ! -f "$dev_dir/usr/lib/swift/host/plugins/libSwiftUIMacros.dylib" && -d "$dev_dir/SDKs/MacOSX26.sdk" ]]; then
    export SDKROOT="$dev_dir/SDKs/MacOSX26.sdk"
fi
swift build --package-path "$package_dir" -c release
binary_dir="$(swift build --package-path "$package_dir" -c release --show-bin-path)"
mkdir -p "$app/Contents/MacOS"
cp "$binary_dir/hereby" "$app/Contents/MacOS/hereby"
cp "$package_dir/Info.plist" "$app/Contents/Info.plist"
mkdir -p "$app/Contents/Resources"
cp "$package_dir/../handoff/hereby-handoff.sh" "$app/Contents/Resources/hereby-handoff.sh"
# Ask and the live buttons run these on the Mac when there is no ssh_host.
mkdir -p "$app/Contents/Resources/mini"
cp -p "$package_dir"/../mini/*.py "$package_dir/../mini/live-meeting-ask" "$package_dir/../mini/live-meeting-quick" "$app/Contents/Resources/mini/"
cp "$package_dir/AppIcon.icns" "$app/Contents/Resources/AppIcon.icns"   # drawn by scripts/make-icon.swift
cp -R "$package_dir/en.lproj" "$app/Contents/Resources/en.lproj"   # the name Finder and System Settings show
# The mic helper rides in the app, so every update replaces the installed one. A downloaded app has no clone, so it also
# carries what install.sh and the updater need.
mkdir -p "$app/Contents/Helpers" "$app/Contents/Resources/scripts" "$app/Contents/Resources/LaunchAgent"
cp "$binary_dir/hereby-mic" "$app/Contents/Helpers/hereby-mic"
cp "$package_dir/scripts/install.sh" "$package_dir/scripts/install-app.sh" "$package_dir/scripts/migrate-names.sh" "$app/Contents/Resources/scripts/"
cp "$package_dir"/LaunchAgent/*.plist "$app/Contents/Resources/LaunchAgent/"
plutil -replace CFBundleShortVersionString -string "$version" "$app/Contents/Info.plist"
