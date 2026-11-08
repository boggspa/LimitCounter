#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="$ROOT_DIR/.build/provider-hub-usage-tests"
mkdir -p "$(dirname "$OUTPUT")"
xcrun --sdk macosx swiftc -default-isolation MainActor \
  "$ROOT_DIR/Shared/Models/QuotaModels.swift" \
  "$ROOT_DIR/Shared/Models/ModelUsageAnalytics.swift" \
  "$ROOT_DIR/Shared/Models/ModelRateCatalog.swift" \
  "$ROOT_DIR/App/Providers/ProviderHubUsageReader.swift" \
  "$ROOT_DIR/Tests/ProviderHubUsageTests.swift" \
  -o "$OUTPUT"
"$OUTPUT"
