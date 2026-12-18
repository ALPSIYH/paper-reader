#!/bin/bash
# 只用临时库与合成文献。第一组接入 Mac 版真正的 ReaderCore，后两组独立检查手机业务文件。
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="$(mktemp -d "${TMPDIR:-/tmp}/ReaderMobileSync.XXXXXXXX")"
trap 'rm -rf -- "$scratch"' EXIT
echo "[1/3] Mac ReaderCore ↔ MobileSyncEngine"
if ! swift build --package-path ../swiftcore/ReaderCore --scratch-path "$scratch" --build-system native --target ReaderCore -j 4 >"$scratch/build.log" 2>&1; then
    tail -n 60 "$scratch/build.log"
    exit 1
fi
build="$scratch/debug"
common=(-parse-as-library -swift-version 5 -I "$build/Modules" -lsqlite3
        Sources/MobileSyncEngine*.swift "$build"/ReaderSync.build/*.swift.o)
xcrun swiftc "${common[@]}" -DREADER_MAC_SYNC Tests/MobileSyncEngineTests.swift \
    "$build"/ReaderCore.build/*.swift.o -o "$scratch/engine"
"$scratch/engine"
echo "[2/3] 阅读状态、清单、位置与朗读"
xcrun swiftc "${common[@]}" Sources/{Models,ReaderNavigation,SpeechModel,LibraryTypeLabels,LibraryExperienceStore,MobileSyncLink}.swift \
    Sources/MobileSyncReading*.swift Tests/MobileSyncReadingTests.swift -o "$scratch/reading"
"$scratch/reading"
echo "[3/3] 笔记、对话与 PDF 批注"
xcrun swiftc "${common[@]}" Sources/{FileWork,ReaderNotes,ReaderPDFAnnotations,ReaderDigestSource,ReaderMarkdownSource,ReaderSuiteMarkdown,ReaderServicePrompts,MobileSyncLink}.swift \
    Sources/MobileSyncNotes*.swift Tests/MobileSyncNotesTests.swift -o "$scratch/notes"
READER_CORE_SCRIPT="$PWD/Resources/Reader/reader-core.js" "$scratch/notes"
