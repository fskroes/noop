#!/usr/bin/env bash
# Build the iOS target with conservative concurrency for small-memory Macs.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

jobs="${NOOP_XCODE_JOBS:-1}"
configuration="${NOOP_CONFIGURATION:-Debug}"
destination="${NOOP_IOS_DESTINATION:-generic/platform=iOS}"
derived_data="${NOOP_DERIVED_DATA:-build/ios-low-memory-dd}"

echo "==> Regenerating Xcode project"
xcodegen generate

echo "==> Building NOOPiOS (${configuration}, jobs=${jobs})"
xcodebuild \
  -project Strand.xcodeproj \
  -scheme NOOPiOS \
  -configuration "${configuration}" \
  -destination "${destination}" \
  -derivedDataPath "${derived_data}" \
  -jobs "${jobs}" \
  IDEBuildOperationMaxNumberOfConcurrentCompileTasks="${jobs}" \
  build
