#!/bin/bash
set -euo pipefail
# PACKAGE_DIR (absolute) tests another Swift package here, such as ios/HerebyCore.
package_dir="${PACKAGE_DIR:-$(cd "$(dirname "$0")/.." && pwd)}"
mkdir -p "$package_dir/.tmp"
export TMPDIR="$package_dir/.tmp"
export CLANG_MODULE_CACHE_PATH="$package_dir/.cache/clang"
export SWIFTPM_MODULECACHE_OVERRIDE="$package_dir/.cache/swift"
# CI points SWIFTPM_CACHE_DIR outside its wiped checkout, so a dependency is downloaded once, not every run.
arguments=(--disable-sandbox --disable-xctest --package-path "$package_dir" --cache-path "${SWIFTPM_CACHE_DIR:-$package_dir/.cache}" --config-path "$package_dir/.config" --security-path "$package_dir/.security")
dev_dir="${DEVELOPER_DIR:-$(xcode-select -p 2>/dev/null || true)}"
frameworks=/Library/Developer/CommandLineTools/Library/Developer/Frameworks
if [[ "$dev_dir" == /Library/Developer/CommandLineTools && -d "$frameworks/Testing.framework" ]]; then
    arguments+=(-Xswiftc -F -Xswiftc "$frameworks" -Xlinker -rpath -Xlinker "$frameworks" -Xlinker -rpath -Xlinker "$frameworks/../usr/lib")
    testing_macros="$dev_dir/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib"
    [[ -f "$testing_macros" ]] && arguments+=(-Xswiftc -load-plugin-library -Xswiftc "$testing_macros")
    # CLT 27.2's MacOSX27.2.sdk uses SwiftUIMacros for @State, which only full Xcode ships; fall back to MacOSX26.sdk when present.
    if [[ -z "${SDKROOT:-}" && ! -f "$dev_dir/usr/lib/swift/host/plugins/libSwiftUIMacros.dylib" && -d "$dev_dir/SDKs/MacOSX26.sdk" ]]; then
        export SDKROOT="$dev_dir/SDKs/MacOSX26.sdk"
    fi
fi
# A CI runner's login keychain is locked, and SwiftPM's credential lookup for public downloads fails on it.
[[ -n "${CI:-}" ]] && arguments+=(--disable-keychain)
swift test "${arguments[@]}" "$@"
