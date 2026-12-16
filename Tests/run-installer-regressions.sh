#!/bin/bash
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
work="$(mktemp -d -t BoxCutter.InstallerTests)"
trap 'rm -r -- "$work"' EXIT
mkdir "$work"/{home,tmp,cache,fixtures}
export TMPDIR="$work/tmp" HOME="$work/home" CFFIXED_USER_HOME="$work/home"
export CLANG_MODULE_CACHE_PATH="$work/cache" SWIFT_MODULECACHE_PATH="$work/cache"
xcrun swiftc -parse-as-library -swift-version 5 -default-isolation MainActor \
    BoxCutter/Models/*.swift \
    BoxCutter/Services/{CompletionSound,DMGService,FileAccess,PackageInspector,UniversalBinary}.swift \
    BoxCutter/ViewModels/AppViewModel.swift Tests/InstallerRegressionTests.swift \
    -o "$work/test-regressions"
"$work/test-regressions" "$work/fixtures"
