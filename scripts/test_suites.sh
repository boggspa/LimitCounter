# test_suites.sh — declarative registry of the swiftc one-off test suites.
# Sourced by scripts/run_tests.sh. Each suite__<name>() function sets:
#   SOURCES   (array, repo-relative swift files, in compile order)
#   FLAGS     (array, extra swiftc flags)
#   FRAMEWORKS(array, linked with -framework)
#   LIBS      (array, linker args, e.g. -lsqlite3)
#   PRE       (optional function run before compiling; may append to SOURCES)
#   RUN_ARGS_FROM_ROOT (1 = pass the repo root as the test binary's argv[1])
# Keep one suite per Tests/<Name>Tests.swift. The legacy scripts/run_*_tests.sh
# are thin shims that call `run_tests.sh <name>`.

# Shared building blocks (keep in sync with the app target's sources).
TS_CORE=(
  Shared/Models/QuotaModels/*.swift Shared/Models/QuotaModels/*/*.swift
  Shared/Storage/QuotaSnapshotStore/*.swift Shared/Storage/QuotaSnapshotStore/*/*.swift
  Shared/Storage/TelemetryParseCache*.swift
  App/Keychain/KeychainService.swift
  App/Providers/ProviderClient/*.swift App/Providers/ProviderClient/*/*.swift
)
TS_CORE_FW=(Security AppKit UniformTypeIdentifiers)
TS_WEB_FW=(Security AppKit WebKit UniformTypeIdentifiers)
TS_SQLITE=(-lsqlite3)
TS_MODEL_USAGE=(
  Shared/Models/QuotaModels/*.swift Shared/Models/QuotaModels/*/*.swift
  Shared/Models/ModelUsage*.swift Shared/Models/ModelTokenCounts.swift Shared/Models/LocalModelUsageSource.swift Shared/Models/TaskWraithBranding.swift
  Shared/Models/ModelRate*.swift Shared/Models/ModelCostRange.swift Shared/Models/ModelPricingStatus.swift
  Shared/Storage/ModelUsageLedger.swift
  App/Providers/ModelUsageLog*.swift
  App/Providers/ProviderHubUsageReader.swift
  App/Providers/ModelUsageProviderLogs.swift
  App/Views/ModelUsageDashboardData.swift
)

suite__additional_provider() {
  FLAGS=(-enable-testing)
  SOURCES=("${TS_CORE[@]}" App/Providers/Antigravity*.swift App/Providers/SpendProviderClients/*.swift App/Providers/SpendProviderClients/*/*.swift Tests/AdditionalProviderUsageTests.swift)
  FRAMEWORKS=("${TS_WEB_FW[@]}")
  LIBS=("${TS_SQLITE[@]}")
}

suite__claude_usage() {
  SOURCES=("${TS_CORE[@]}" Tests/ClaudeUsageTests.swift)
  FRAMEWORKS=("${TS_CORE_FW[@]}")
  LIBS=("${TS_SQLITE[@]}")
}

suite__cloud_snapshot() {
  SOURCES=(Shared/Models/QuotaModels/*.swift Shared/Models/QuotaModels/*/*.swift Shared/Storage/QuotaSnapshotStore/*.swift Shared/Storage/QuotaSnapshotStore/*/*.swift Tests/CloudSnapshotPayloadTests.swift)
}

suite__codex_session_usage() {
  FLAGS=(-enable-testing)
  SOURCES=("${TS_CORE[@]}" Tests/CodexSessionUsageTests.swift)
  LIBS=("${TS_SQLITE[@]}")
}

suite__codex_telemetry() {
  SOURCES=("${TS_CORE[@]}" App/Providers/CodexTelemetryProviderClient/*.swift App/Providers/CodexTelemetryProviderClient/*/*.swift Tests/CodexTelemetryTokenTests.swift)
  FRAMEWORKS=("${TS_CORE_FW[@]}")
  LIBS=("${TS_SQLITE[@]}")
}

suite__cursor() {
  FLAGS=(-enable-testing)
  SOURCES=("${TS_CORE[@]}" Tests/CursorCredentialTests.swift)
  LIBS=("${TS_SQLITE[@]}")
}

suite__gemini_summary() {
  SOURCES=("${TS_CORE[@]}" App/Providers/GeminiProviderClient/*.swift App/Providers/GeminiProviderClient/*/*.swift Tests/GeminiSummaryWindowTests.swift)
  LIBS=("${TS_SQLITE[@]}")
}

suite__grok_usage() {
  FLAGS=(-enable-testing)
  SOURCES=("${TS_CORE[@]}" Tests/GrokUsageTests.swift)
  FRAMEWORKS=("${TS_CORE_FW[@]}")
  LIBS=("${TS_SQLITE[@]}")
}

suite__kimi() {
  FLAGS=(-enable-testing)
  SOURCES=("${TS_CORE[@]}" Tests/KimiUsageTests.swift)
  LIBS=("${TS_SQLITE[@]}")
}

# The iOS publisher uses the same Foundation/UserNotifications APIs as macOS;
# compile its real implementation by flipping only the platform wrapper.
pre__local_notification_delivery() {
  mkdir -p "$TEST_SRC_DIR"
  sed '1s/^#if os(iOS)$/#if os(macOS)/' \
    "$ROOT_DIR/App/LocalNotificationPublisher.swift" \
    > "$TEST_SRC_DIR/LocalNotificationPublisher.swift"
  SOURCES+=("$TEST_SRC_DIR/LocalNotificationPublisher.swift")
}

suite__local_notification_delivery() {
  SOURCES=(
    Shared/Models/QuotaModels/*.swift Shared/Models/QuotaModels/*/*.swift
    Shared/Models/CloudAlertPayload*.swift Shared/Models/CloudAlertKind.swift Shared/Models/ResetAlertPublication.swift Shared/Models/UsageResetAlertBuilder.swift
    Shared/Storage/QuotaSnapshotStore/*.swift Shared/Storage/QuotaSnapshotStore/*/*.swift
    Shared/Storage/TelemetryParseCache*.swift
    Shared/Notifications/AlertNotificationContent.swift
    App/MacLocalNotificationPublisher.swift
    Tests/LocalNotificationDeliveryTests.swift
  )
  PRE=pre__local_notification_delivery
}

suite__meter_order() {
  SOURCES=(Shared/Models/QuotaModels/*.swift Shared/Models/QuotaModels/*/*.swift Shared/Storage/QuotaSnapshotStore/*.swift Shared/Storage/QuotaSnapshotStore/*/*.swift Tests/MeterOrderTests.swift)
}

suite__minimax() {
  FLAGS=(-enable-testing)
  SOURCES=("${TS_CORE[@]}" App/Providers/GeminiProviderClient/*.swift App/Providers/GeminiProviderClient/*/*.swift App/Providers/Antigravity*.swift App/Providers/SpendProviderClients/*.swift App/Providers/SpendProviderClients/*/*.swift App/Providers/ProviderSetupPolicy*.swift App/Providers/ProviderCredentialStoring.swift App/Providers/MiniMaxProviderClient.swift Tests/MiniMaxUsageTests.swift)
  FRAMEWORKS=("${TS_WEB_FW[@]}")
  LIBS=("${TS_SQLITE[@]}")
}

suite__model_usage_analytics() {
  FLAGS=(-default-isolation MainActor)
  SOURCES=("${TS_MODEL_USAGE[@]}" Tests/ModelUsageAnalyticsTests.swift)
  LIBS=("${TS_SQLITE[@]}")
}

suite__model_usage_source() {
  FLAGS=(-default-isolation MainActor)
  SOURCES=("${TS_MODEL_USAGE[@]}" Tests/ModelUsageSourceTests.swift)
  LIBS=("${TS_SQLITE[@]}")
}

suite__ollama() {
  SOURCES=("${TS_CORE[@]}" Tests/OllamaUsageTests.swift)
  FRAMEWORKS=("${TS_CORE_FW[@]}")
  LIBS=("${TS_SQLITE[@]}")
}

suite__pinned_panel() {
  SOURCES=(Shared/Models/QuotaModels/*.swift Shared/Models/QuotaModels/*/*.swift Shared/Storage/QuotaSnapshotStore/*.swift Shared/Storage/QuotaSnapshotStore/*/*.swift Tests/PinnedPanelStoreTests.swift)
}

suite__provider_account() {
  FLAGS=(-enable-testing)
  SOURCES=(
    Shared/Models/QuotaModels/*.swift Shared/Models/QuotaModels/*/*.swift
    Shared/Models/CloudAlertPayload*.swift Shared/Models/CloudAlertKind.swift Shared/Models/ResetAlertPublication.swift Shared/Models/UsageResetAlertBuilder.swift
    Shared/Models/QuotaResetDetector/*.swift Shared/Models/QuotaResetDetector/*/*.swift
    Shared/Storage/QuotaSnapshotStore/*.swift Shared/Storage/QuotaSnapshotStore/*/*.swift
    Shared/Storage/TelemetryParseCache*.swift
    App/Keychain/KeychainService.swift
    App/Providers/ProviderClient/*.swift App/Providers/ProviderClient/*/*.swift
    App/Providers/GeminiProviderClient/*.swift App/Providers/GeminiProviderClient/*/*.swift
    App/Providers/Antigravity*.swift
    App/Providers/SpendProviderClients/*.swift App/Providers/SpendProviderClients/*/*.swift
    App/Providers/ProviderSetupPolicy*.swift App/Providers/ProviderCredentialStoring.swift
    Tests/ProviderAccountTests.swift
  )
  FRAMEWORKS=("${TS_WEB_FW[@]}")
  LIBS=("${TS_SQLITE[@]}")
}

suite__provider_card_order() {
  SOURCES=(Shared/Models/QuotaModels/*.swift Shared/Models/QuotaModels/*/*.swift Shared/Storage/QuotaSnapshotStore/*.swift Shared/Storage/QuotaSnapshotStore/*/*.swift Tests/ProviderCardOrderTests.swift)
}

suite__provider_hub_usage() {
  FLAGS=(-default-isolation MainActor)
  SOURCES=(Shared/Models/QuotaModels/*.swift Shared/Models/QuotaModels/*/*.swift Shared/Models/ModelUsage*.swift Shared/Models/ModelTokenCounts.swift Shared/Models/LocalModelUsageSource.swift Shared/Models/TaskWraithBranding.swift Shared/Models/ModelRate*.swift Shared/Models/ModelCostRange.swift Shared/Models/ModelPricingStatus.swift App/Providers/ProviderHubUsageReader.swift Tests/ProviderHubUsageTests.swift)
}

suite__provider_setup() {
  FLAGS=(-enable-testing)
  SOURCES=("${TS_CORE[@]}" App/Providers/GeminiProviderClient/*.swift App/Providers/GeminiProviderClient/*/*.swift App/Providers/Antigravity*.swift App/Providers/SpendProviderClients/*.swift App/Providers/SpendProviderClients/*/*.swift App/Providers/ProviderSetupPolicy*.swift App/Providers/ProviderCredentialStoring.swift Tests/ProviderSetupPolicyTests.swift)
  FRAMEWORKS=("${TS_WEB_FW[@]}")
  LIBS=("${TS_SQLITE[@]}")
}

suite__quota_pace() {
  SOURCES=(Shared/Models/QuotaModels/*.swift Shared/Models/QuotaModels/*/*.swift Tests/QuotaPaceTests.swift)
}

suite__quota_period_grouping() {
  FLAGS=(-enable-testing)
  SOURCES=(Shared/Models/QuotaModels/*.swift Shared/Models/QuotaModels/*/*.swift Shared/Storage/QuotaSnapshotStore/*.swift Shared/Storage/QuotaSnapshotStore/*/*.swift Tests/QuotaPeriodGroupingTests.swift)
  FRAMEWORKS=(AppKit)
}

suite__quota_reset_detector() {
  SOURCES=(Shared/Models/QuotaModels/*.swift Shared/Models/QuotaModels/*/*.swift Shared/Models/CloudAlertPayload*.swift Shared/Models/CloudAlertKind.swift Shared/Models/ResetAlertPublication.swift Shared/Models/UsageResetAlertBuilder.swift Shared/Models/QuotaResetDetector/*.swift Shared/Models/QuotaResetDetector/*/*.swift Tests/QuotaResetDetectorTests.swift)
}

suite__quota_signal_merge() {
  FLAGS=(-enable-testing)
  SOURCES=("${TS_CORE[@]}" Tests/QuotaSignalMergeTests.swift)
  FRAMEWORKS=("${TS_WEB_FW[@]}")
  LIBS=("${TS_SQLITE[@]}")
}

suite__sign_in_browser() {
  FLAGS=(-enable-testing)
  SOURCES=(App/Views/SignInBrowser.swift Tests/SignInBrowserTests.swift)
  FRAMEWORKS=(AppKit WebKit)
}

suite__storage_cache() {
  SOURCES=(Shared/Models/QuotaModels/*.swift Shared/Models/QuotaModels/*/*.swift Shared/Storage/QuotaSnapshotStore/*.swift Shared/Storage/QuotaSnapshotStore/*/*.swift Shared/Storage/TelemetryParseCache*.swift Tests/StorageCacheTests.swift)
}

suite__usage_alert_builder() {
  SOURCES=(Shared/Models/QuotaModels/*.swift Shared/Models/QuotaModels/*/*.swift Shared/Models/CloudAlertPayload*.swift Shared/Models/CloudAlertKind.swift Shared/Models/ResetAlertPublication.swift Shared/Models/UsageResetAlertBuilder.swift Tests/UsageAlertBuilderTests.swift)
}

suite__widget_account_parity() {
  FLAGS=(-D WIDGET_ACCOUNT_PARITY_TESTS -target "$(uname -m)-apple-macosx26.0")
  SOURCES=(
    Shared/Models/QuotaModels/*.swift Shared/Models/QuotaModels/*/*.swift
    Shared/Models/MockData.swift
    Shared/Models/ModelRate*.swift Shared/Models/ModelCostRange.swift Shared/Models/ModelPricingStatus.swift
    Shared/Models/ModelUsage*.swift Shared/Models/ModelTokenCounts.swift Shared/Models/LocalModelUsageSource.swift Shared/Models/TaskWraithBranding.swift
    Shared/Storage/QuotaSnapshotStore/*.swift Shared/Storage/QuotaSnapshotStore/*/*.swift
    Shared/Storage/ModelUsageLedger.swift
    Shared/Views/*.swift Shared/Views/*/*.swift

    Widget/QuotaTimelineProvider/*.swift Widget/QuotaTimelineProvider/*/*.swift
    Tests/WidgetAccountParityTests.swift
  )
}

suite__widget_asset() {
  FLAGS=(-enable-testing)
  SOURCES=(Shared/Models/QuotaModels/*.swift Shared/Models/QuotaModels/*/*.swift Tests/WidgetAssetCatalogTests.swift)
  FRAMEWORKS=(AppKit)
  RUN_ARGS_FROM_ROOT=1
}
