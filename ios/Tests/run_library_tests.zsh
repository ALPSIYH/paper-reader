#!/bin/zsh
# File/catalog/cache/search regressions. Fixtures and binaries are temporary; no live library is touched.
set -euo pipefail
reader_ios_dir=${0:A:h:h}
reader_test_build=$(mktemp -d "${TMPDIR:-/tmp}/reader-library-tests.XXXXXX")
trap 'rm -rf "$reader_test_build"' EXIT
for reader_test_name in LibraryFilesTests LibraryDataTests LibraryStoreTests CacheConcurrencyTests LibraryThreadingTests; do
  xcrun swiftc -swift-version 5 \
    "$reader_ios_dir/Sources/FileWork.swift" \
    "$reader_ios_dir/Sources/Models.swift" \
    "$reader_ios_dir/Sources/LibraryFiles.swift" \
    "$reader_ios_dir/Sources/LibrarySearch.swift" \
    "$reader_ios_dir/Sources/LibraryStore.swift" \
    "$reader_ios_dir/Tests/$reader_test_name.swift" \
    -o "$reader_test_build/$reader_test_name"
  "$reader_test_build/$reader_test_name"
done
cd "$reader_ios_dir"
xcrun swiftc -swift-version 5 Sources/{Models,LibraryTypeLabels,LibraryExperienceStore,MobileLibraryFilters}.swift Tests/MobileLibraryFilterTests.swift -o "$reader_test_build/filters"
"$reader_test_build/filters"
