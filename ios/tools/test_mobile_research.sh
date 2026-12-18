#!/bin/bash
# All fixtures are generated under a new temporary directory. No network calls.
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="$(mktemp -d "${TMPDIR:-/tmp}/ReaderMobileResearch.XXXXXXXX")"
trap 'rm -rf -- "$scratch"' EXIT
if ! swift build --package-path ../swiftcore/ReaderCore --scratch-path "$scratch" --build-system native --target ReaderCore -j 4 >"$scratch/build.log" 2>&1; then
    tail -n 60 "$scratch/build.log"
    exit 1
fi
build="$scratch/debug"
xcrun swiftc -DREADER_RESEARCH_TEST -parse-as-library -swift-version 5 -I "$build/Modules" -lsqlite3 \
    Sources/MobileSyncEngine*.swift Sources/{Models,FileWork,LibraryFiles,ReaderNavigation,SpeechModel,LibraryTypeLabels,LibraryExperienceStore,MobileSyncLink}.swift \
    Sources/MobileSyncReading*.swift Sources/MobileResearch{Model,Store}.swift Tests/MobileResearchTests.swift \
    "$build"/ReaderSync.build/*.swift.o "$build"/ReaderCore.build/*.swift.o -o "$scratch/research"
TWIN_FAKE_ENGINES=deepseek READER_FEEDS_LIVE=0 "$scratch/research"
