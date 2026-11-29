# Architecture — Limit Counter

SwiftUI quota tracker for LLM providers (Claude, Codex, Cursor, Devin, Kimi,
Qwen, MiniMax, Mistral, Gemini, Grok, OpenRouter, Ollama, and more), with a
macOS menu-bar app, an iOS viewer, and a WidgetKit extension. This document is
the map for humans and agents: what each module owns, which directions
dependencies may point, the conventions to follow, and the measured entropy
backlog that the refactoring program works down.

## Module map and dependency rules

```
App/                  macOS/iOS app target sources (not shared with the widget)
  Providers/          one provider adapter per file + shared client plumbing
  Views/              SwiftUI screens (Dashboard, Settings, ProviderDetail, …)
  Keychain/           KeychainService — credential storage
  AppStateStore.swift, MenuBarController.swift, SyncCoordinator.swift, CloudKitSync.swift
Shared/               compiled into BOTH the app and the widget target
  Models/             QuotaModels, QuotaResetDetector, ModelUsageAnalytics, …
  Storage/            QuotaSnapshotStore (App Group UserDefaults), ledgers, caches
  Views/              QuotaCardView, GlassChrome, LLMActivityHeatmapView (shared UI)
  Notifications/      alert payload content
Widget/               AIUsageWidgetExtension target — reads App Group storage only
CodexUsageKit/        standalone SwiftPM package (Codex auth/telemetry reading),
                      consumed by the app target; depends on nothing in App/Shared
Tests/                one file per suite; compiled directly with swiftc (no xcodebuild test)
scripts/              test runner + agent tooling (see docs/agent-doctrine/AGENT_WORKFLOW.md)
docs/                 architecture + agent doctrine
```

Dependency rules (enforced by target membership, keep them that way):

1. `Widget` → `Shared` only. Never import App code from the widget.
2. `App` → `Shared` + `CodexUsageKit`. `Shared` never imports `App`.
3. `CodexUsageKit` is self-contained (its own `Package.swift`, own tests).
4. `Tests/` suites compile selected files directly via `swiftc`; the source
   list per suite lives in `scripts/test_suites.sh`, not in the pbxproj.

## Data flow

`App/Providers/*` fetch provider usage (local files, CLIs, web sessions, APIs)
→ `SyncCoordinator` normalizes results into `QuotaSnapshot` →
`QuotaSnapshotStore` writes sanitized snapshots to App Group `UserDefaults`
→ app views (`Shared/Views`, `App/Views`) and the widget render them →
`CloudKitSync` publishes snapshots to the user's private iCloud database for
the iOS viewer (write-only; see README "iCloud sync").

## Conventions

- One provider adapter per file under `App/Providers/`; shared plumbing
  (credentials, parsing helpers, fetch errors) in clearly named support files
  — not in a god file. Split files at `// MARK: - <Section>` boundaries.
- Models and stores in `Shared/` are platform-neutral; wrap platform APIs
  behind `#if os(macOS)` / `#if os(iOS)` inside the same file (see
  `App/LocalNotificationPublisher.swift`).
- Errors are non-fatal: log with a `[Tag]` prefix and return nil/empty; a
  failing provider must never break another provider's fetch.
- Tests: one `Tests/<Topic>Tests.swift` per suite, registered in
  `scripts/test_suites.sh`, run via `scripts/run_tests.sh <suite|all>`.
- Shell: bash 3.2-compatible (macOS `/bin/bash`), `set -euo pipefail`,
  repo root resolved with `git rev-parse --show-toplevel`.

## Parallel-agent workflow

WIP claims, resource gates and git hooks are documented in
[docs/agent-doctrine/AGENT_WORKFLOW.md](agent-doctrine/AGENT_WORKFLOW.md)
(contract: [WORK_CLAIM_LIFECYCLE.md](agent-doctrine/WORK_CLAIM_LIFECYCLE.md)).
In short: claim your paths for ≤20 min, run heavy jobs through
`scripts/agent/gate.sh`, commit explicit paths through a private index, and
let the hooks check claims and release them.

## Entropy backlog (measured 2026-11-27, main @ 7e0f1b4)

Work down this list top-first; each item is independently verifiable with
`xcodebuild -scheme LLMUsageCounter build` plus `scripts/run_tests.sh all`.

| # | Hotspot | Size | Problem | Plan |
|---|---------|------|---------|------|
| 1 | `App/Providers/ProviderClient.swift` | was 15,804 lines, 154 top-level decls, ~650 KB | God file: 19 providers' clients, credential import, file pickers, mock client in one file | DONE: split into `App/Providers/ProviderClient/` (22 files) via `scripts/refactor/split_swift_file.rb`; 13 cross-section `private` decls promoted to internal; app + widget builds green, all suites pass |
| 2 | `App/Providers/SpendProviderClients.swift` | was 7,434 lines | Mistral + Meta/Cerebras + Qwen/MiMo + Muse web/CLI clients in one file | DONE: split into `App/Providers/SpendProviderClients/` (8 files incl. a synthesized `…Support.swift` for pre-MARK content); 12 private decls + the `String.nilIfEmpty` extension promoted; Antigravity's duplicate `nilIfEmpty` deleted; both targets build green |
| 3 | Duplicated parsing helpers | — | were duplicated across `ProviderClient/`, `SpendProviderClients/`, `GrokProvider/`, widget views (`nilIfEmpty` already deduped) | DONE (body-aware scan, only identical bodies merged): `GrokTextUtilities` (parseISODate/isoString/compactPercent/clampedPercent/firstNonEmpty, 5×2 copies), `JSONValueParsing` (numericValue ×3, nonEmptyString ×2), `SecurityScopedBookmarkResolver` (×4), `SpendMonthKey`, `SpendWatermarkMath` + shared `SpendAdjustment`, `WebReadingPersistence` (persist/fingerprint ×2), free-func `supplementalSection`, `QuotaWindowFormatting.compactResetText` (Shared+Widget). Differing bodies kept separate (Antigravity `compactPercent`, Muse `clampedPercent(Double?)`, Kimi `number`). Tooling: `scripts/refactor/dedupe_helper.rb`; builds green, 29/29 suites |
| 4 | `Shared/Models/QuotaModels.swift` | was 3,152 lines | All quota models in one file | DONE: split into `Shared/Models/QuotaModels/` (14 files, one per MARK section); both targets build green, all suites pass |
| 5 | >800-line single-type files | 8 files, 800–1464 lines each | One cohesive type per file; members unseparable by the decl splitter | DONE: `scripts/refactor/extract_members.rb` (members → `Type+Topic.swift` extensions, auto-promotes referenced privates to internal, handles overloads/`#if` warnings) and `extract_toplevel.rb` (top-level decls → own files, append mode). ProviderCredentialView 1464→202+4, DashboardView 1376→331+5, CodexTelemetry 1097→255+3, Cursor 1102→128+4, CredentialImportService 959→519+3, CloudKitSyncService 861→58+4, Grok trio→own files, Kimi env 813→233+5, OpenAI 808→175+2+models, Claude 787→93+2+bucketer. No file >800 lines remains; both targets build green, 29/29 suites |
| 6 | `Widget/QuotaTimelineProvider.swift` | was 2,110 lines | Timeline provider + all widget kinds/views in one file | DONE: split into `Widget/QuotaTimelineProvider/` (17 files; the `#if os(iOS)` before the Lock Screen MARK moved below it so sections stay balanced); both targets build green, widget suites pass |
| 7 | Test scripts | was 29 near-duplicate `run_*_tests.sh` | Divergent flags, outputs, source lists | DONE: consolidated into `scripts/test_suites.sh` + `scripts/run_tests.sh`; legacy names are shims |
| 8 | No lint config | — | no `.swiftlint.yml` / `.editorconfig` | DONE: `.swiftlint.yml` added, warn-only (length/complexity/force-cast thresholds matching the conventions above); not wired into any build step |
| 9 | Agent-collaboration infra | — | no claims/gates/hooks | DONE: `scripts/agent/claim.sh`, `scripts/agent/gate.sh`, `hooks/`, `docs/agent-doctrine/AGENT_WORKFLOW.md` |

Additional god files already split with `scripts/refactor/split_swift_file.rb`
(all verified: both targets build green + all suites pass): MARK-mode splits of
`Shared/Views/QuotaCardView.swift` (8 files),
`App/Providers/GeminiProviderClient.swift` (4),
`App/Views/CursorSessionImportView.swift` (9),
`Shared/Models/QuotaResetDetector.swift` (3); `--by-decls` splits (top-level
declaration chunks, ≤800 lines each, named after the first decl) of
`App/Providers/CodexTelemetryProviderClient.swift`, `App/CloudKitSync.swift`,
`App/SyncCoordinator.swift`, `App/MenuBarController.swift` (whole-file
`#if os(macOS)` wrapper is peeled and re-wrapped per chunk),
`Shared/Storage/QuotaSnapshotStore.swift`, `App/Views/ProviderDetailView.swift`,
`App/Views/SettingsView.swift`, `App/Views/DashboardView.swift`, plus a second
pass over every remaining file >800 lines (18 files). The splitter only breaks
at top-level declarations (brace-depth aware), keeps `#if/#endif` pairs
together, avoids basename collisions with existing files, handles pre-MARK
preambles, overloads, private extensions, standalone attribute lines, and
transitive private-type exposure. Test registry globs are two levels deep
(`Dir/*.swift Dir/*/*.swift`); `run_tests.sh` sets `nullglob`.

Remaining >800-line files are single cohesive types (e.g.
`ProviderClient/ClaudeOauthTokenManagement/…`, `Views/DashboardView/…`) —
splitting those further means member-level extraction, i.e. real design work,
not mechanical splitting. DONE via `extract_members.rb` / `extract_toplevel.rb`
(see backlog item 5): no source file exceeds 604 lines anymore (the largest is
a single SwiftUI view body, `ProviderCredentialView+StandardConfigBody.swift`).
The 550–672 tier is fully split; the 450–604 tier is nearly done (see below).
Gotchas encoded in the tooling: extracted `#if os(macOS)`-wrapped decls need their
own closing `#endif` in the new file; member-level `private` must be promoted when
moved code is called cross-file; stored properties can't live in extensions
(name-colliding `var`/`func` pairs need a manual move-back); brace-counting alone
mis-slices bodies with unbalanced-looking literals — slice by member boundaries
instead. `scripts/refactor/extract_ext_members.rb` covers extension-only files.

The 450–604 tier: MuseSubscriptionWebReading's cache/page-reader,
CloudAlertPayload's kind/publication/builder, Ollama's parser extension,
CredentialImportService's detection/import/Devin extensions, TelemetryParseCache's
types/disk extensions, UsageAnalytics split into 8 per-type files and deleted,
ProviderSetupCanvas's pages, ChatGPTLocal's state reader, MetaProviderClient's
Meters/Probing extensions, MistralProviderClient's Assembly extension,
The 700–800
tier was then also split (SettingsView, ModelUsageDashboardView, MenuBar views,
SyncCoordinator support types, GlassChrome, SpendProviderCredentialField's
Mistral types, TokenPlan*, KimiProviderClient, DevinLocalStateReader,
GeminiLocalStateReader, dashboard alert/sidebar views). The 550–672 tier is
being split now (MuseModelRate support types, DashboardReorder support views,
TaskWraithSpendReader's DeepSeek/Cerebras clients, Muse CLI metering helpers,
MistralProviderClient's DeepSeek spend support, ModelUsageAnalytics split into
15 per-type files and deleted, QuotaSnapshotStore's stores, Antigravity's
parsers/session access, ProviderSetupPolicy's member extensions,
MistralWebSubscriptionClient's cookie helpers, APIUsageReporting split into 8
files and deleted, OllamaWeeklyResetStore, MetaProviderClient's URL/parse helpers,
KimiOAuthRefreshCoordinator's refresh internals + KimiLocalTranscriptReader,
KimiProviderClient's Fetching/Auth/LocalEvents extensions, ProviderDetailView's
analytics subviews, ProviderID/ProviderAccounts split into 8 per-type files and
deleted (both were in both targets), ProviderSetupModel's page/health/banner types,
CodexTelemetry +Parsing split into Records/Tokens/Classify extensions and deleted,
CodexSession +Fetching/+Normalization, MistralWebSubscriptionClient's +Parsing
(23 members, boundary-sliced after the brace-counter mis-sliced it), Devin's
+SnapshotAssembly, KimiUsageNormalizer's KimiLimitsParser/CodexImportService
(fileprivate `number` promoted), OpenrouterProviderClient's models/builder split,
ClaudeCodeLocalStateReader's +TranscriptScan, MenuBarViews' overview row/metadata/
floating panel, SyncCoordinator's ProviderSyncOutcome + SyncInternals, ModelUsageLogParser,
QuotaResetDetector's +Outcomes (the 400–450 tier is now split too); the 330–452
tier is now split as well (QuotaSnapshot's +Derived, ProviderID's +Labels/
+ConfigText, OllamaProviderClient+Parsing's +HTMLParsing/+UsageMetrics
(boundary-sliced rebuild after the brace-counter mangled it), ProviderSetupModel's
+Accounts/+Rail with the stored `let accounts` and the `private(set)`-mutating
addAccount/removeAccount/rescanDetectedCredentials/disable moved back into the
type, MuseSubscriptionWebReading's MuseSubscriptionWebClient +Parsing/+ResetDates);
the 330–432 tier is now split too (DevinProviderClient+SnapshotAssembly's
+Labelling/+Merging, ClaudeProviderClient+OAuth's +Fetching/+Quota/+Profile,
ChatGPTDesktopLocalStateReader's +Metadata with `fileManager` promoted from
private, KimiUsageNormalizer's +Windows/+Names, ProviderCredentialView
+CredentialActions' +Import/+MuseCli, QuotaResetDetector's nested types into
+Types via boundary-sliced member extraction); the 330–392 tier is now split
too (GrokCLIUsageAccess's GrokTerminalQueryState/GrokTerminalProbe/
ProviderClientProtocols, CodexAccountIdentity's 7 per-type files,
ModelRateCatalog's ModelPricingStatus/ModelRate/ModelCostRange,
WebBillingReading's MetaWebBillingRefresh/WebBillingClient/MistralWebReadingCache,
TokenPlanSnapshot's TokenPlanResetAvailabilityReader/TokenPlanParsing,
ClaudeOAuthRefreshClient's TokenResolution/TokenManager/AccountContext;
`test_suites.sh` now globs `Shared/Models/ModelRate*.swift` +
ModelCostRange/ModelPricingStatus instead of naming ModelRateCatalog.swift); the
330–358 tier is now split too (CursorProviderClient+UsageParsing's +UsageHelpers
and +LocalState's +LocalStateDB (moved members re-wrapped in `#if os(macOS)`),
ModelUsageLedger's ModelUsageArchiveStore, CombinedCodexCard's RefreshHaloOverlay/
SnapshotBalanceListView/SnapshotMetricViews, MockData's +MoreSnapshots,
ProviderDetailView's +Sections with `accent`/`resetLedger` promoted from private;
`test_suites.sh` now globs `Shared/Storage/ModelUsage*.swift` and
`Shared/Models/MockData*.swift`); the 331–352 tier is now split too
(ModelUsageDashboardView's StackBar/TokenChart/Heatmap/SummaryCard,
MenuBarController's MenuBarFloatingPanel/MenuBarMiniViews, SignInBrowser's
+Delegates/+Popup/+SiteInfo/+View with SignInWebView/SignInPopupWindow promoted
from private, ClaudeKeychainStore's +KeychainIO with `account` promoted,
ProviderSetupModel's +Lifecycle/+Drafts/+Persisting with the `@Published
private(set)` setters relaxed to internal, TokenPlanWebClient's +Parsing;
`test_suites.sh` now globs `App/Views/SignInBrowser*.swift`); the 260–330 tier
is now split too (ClaudeProviderClient.swift's helper types into
ClaudeOAuthResponseCache/ClaudeTimeoutRaceState/ClaudeLocalEventScanCoordinator
and the empty shell deleted — careful: pbxproj cleanup patterns need
`(?<![\w+])`/`(?![\w+])` lookarounds so `X_ClaudeProviderClient.swift` isn't
matched, ModelUsageProviderLogs' parsers into +Parsers, GeminiCodeAssistLiveQuota's
private models into +Models + GeminiQuotaCache, LLMActivityHeatmapView's
+Types/+Color, MistralProviderClient+Assembly's +ReadingCache, ModelUsageLedger's
+SQL/+Rollups with stored props promoted from private; `test_suites.sh` globs
`App/Providers/ModelUsageProviderLogs*.swift`); the 260–363 widget/view tier is
now split too (LockScreenMeterStackWidget's +Rows re-wrapped in `#if os(iOS)`,
ActivityHeatmapWidget's +Grid, SettingsView's +CloudSyncDebug/+Rows,
DashboardView+iPad's +iPadViews, QuotaSnapshot+Derived's +With,
CloudKitSyncService+Publishing's +StatusRecords); the 260–331 tier is now split
too (DashboardView's +Shell with an orphaned `@ViewBuilder` re-attached — the
splitter now carries attribute lines with their member, GlassChromeAdditions
deleted into GlassChromeViewExtensions/GlassBackingMaterial
(`fileprivate anyStyle` promoted)/LiquidGlassCardModifier/GlassCardContainer/
TransparentWindowConfigurator, PersistentImportedBrowserSessions into
BrowserMeterResult/BrowserSessionRefreshPolicy/BrowserMeterRefreshStore/
ImportedSessionPageReader, CursorProviderClient+UsageParsing's +UsageResponse,
SupplementalStats' +Types, MetaProviderClient's big fetchSnapshot overload into
+Fetch with `museCliProbe` promoted); the 260–307 tier is now split too
(MistralProviderClient+Assembly's nested +AssemblyTypes, DevinLocalStateReader's
+DB, ModelRateCatalog's +Routing, CursorProviderClient+LocalStateDB's
+LocalStateJWT/+LocalStatePaths (guard re-balanced after the split),
UserSelectableTrioLockScreen's +Views (`#if os(iOS)` re-wrapped)/
SelectQuotaTrioRowBuilder, ProviderSetupProviderPage's +Accounts/+Copy with
`@State private` promoted); the 235–298 tier is now split too
(MistralProviderClient+Assembly's +MeterAssembly, LLMActivityHeatmapView's
+Internals with stored lets promoted from private, ModelUsageLogScanner's
+Parsing, MistralVibeUsageReader's +Models/+Helpers,
MistralVibeBudgetResolver's MistralAnchorWatermarkStore/+Legacy,
TelemetryParseCache+Disk's +DiskIO/+DiskLoad); the 235–287 tier is now split
too (MistralWebSubscriptionClient+Parsing's +ParsingText,
OpenAIUsageProviderClient+Fetching's +FetchingHelpers, MuseCliUsageParser's
+Helpers with `capture` promoted, GrokLocalBillingLogReader's +Models/+Parsing,
KimiWebMembershipClient's +API with stored props promoted from private,
CodexTelemetryProviderClient's +LocalScan with `supplementalEvents` promoted);
the 225–284 tier is now split too (ClaudeCodeLocalStateReader's +LoadSnapshot,
QuotaResetDetector's +Observe, AntigravityProviderClient's +Fetch with private
statics promoted, GrokCLIUsageParser's +Helpers with `usedDisplayFromInvertedLeft`
promoted, AIUsageTrackerApp's AIUsageAppDelegates with per-OS guards re-nested
correctly, CodexBankedResetCredits' +Fetch/+Models); the 245–279 tier is now split too
(MuseLocalUsageReader's +Helpers, QuotaCardViewSupport's ProviderBrandIconView/
ProviderCardTitleText/AccountLabelChip/+Staleness, ClaudePlanInfo's
ClaudePlanResolver/ClaudeOAuthLog, ClaudeCodeKeychainAccessInspector's +Internals
with private typealiases promoted, GrokUsageWindowMapper's +Window,
WidgetEntryViewDispatcher's +LockScreen/+Accessory with the `#if os(iOS)` guard
re-paired after the split); the 235–273 tier is now split too
(ProviderDetailView+Sections' +MoreSections, DashboardView+iPadViews'
+iPadInsight, MenuBarViews' +Sections with `@StateObject private` promoted,
CloudSnapshotTransport's +Codec, ProviderSetupRail's +Rows/AddProviderPopover,
KimiOAuthRefreshCoordinator+RefreshInternals' +Locking); the 230–267 tier is
now split too (GrokUsageWindowMapper+Window's +Parsing, QuotaCardFullAppSize's
+Sections with `@StateObject private`/`private var` promoted, TaskwraithUnified-
TelemetrySource's AGBenchBookmarkStore/AGBenchUsageReader+Cache,
ModelUsageDashboardData's +Types, MuseLocalUsageReader's +Read, ModelRateCatalog's
+Lookup; `test_suites.sh` globs `App/Views/ModelUsageDashboardData*.swift`);
the 225–263 tier is now split too (CerebrasWebSessionImportView's +Model,
ProviderHubUsageReader's +Types, TokenPlanWebClient+Parsing's +ParsingHelpers,
CodexDetailView's +Sections/CodexDetailView_Previews with `accent` promoted,
UsageResetAlertBuilder's +Helpers, SyncCoordinator+SyncInternals' +Internals2;
`test_suites.sh` globs `UsageResetAlertBuilder*.swift` and
`ProviderHubUsageReader*.swift`); the 225–257 tier is now split too
(GeminiCodeAssistLiveQuota's GeminiOAuthTokenManager, MetaSpendWatermarkStore's
MetaRemainingWatermarkStore with `monthKey` fileprivate promoted,
SyncCoordinator+Refresh's +Timeout, QuotaWindow's +Derived with the explicit
memberwise `init` moved back into the struct, CodexSessionProviderClient
+Normalization's +Normalization2); the 215–249 tier is now split too
(ChatGPTDesktopLocalStateReader+Metadata's +MetadataScan,
CodexTelemetryProviderClient+Discovery's +DiscoveryHelpers, DashboardView+Cards'
+Routing, TokenPlanConsoleAPIClient's +Parsing with `formEncodedBody` promoted,
KimiLocalTranscriptReader's +Parse with `Turn`/statics promoted,
TelemetryParseCache's +Core with `lock` promoted); the 195–242 tier is now
split too (AntigravityProviderClient+Fetch's +FetchSteps,
PeriodCompactDashboardCardView's +Blocks/CompactReadoutRow with
`meterOrderStore` promoted and trailing top-level decls re-homed,
CursorSessionImportViewSupport's CursorSessionImportModel/+Store/+WebView with
the import error enums promoted, QwenTokenPlanWebSessionImportView's
QwenWebSessionImportModel, ClaudeCodeSecurityToolReader's +Command,
PinnedPanelStore's +Defaults with the struct/class braces re-closed). Note: the
member-splitter's append path must use block-form `sub` — string-form
interprets `\\` in moved regex literals; and appends must insert before the
last `}` line, not match `\}\n?\z`, or a trailing `#endif` silently drops
members.
`test_suites.sh` globs `Shared/Models/ModelUsage*.swift`, `App/Providers/Antigravity*.swift`
and `App/Providers/ProviderSetupPolicy*.swift` so splits can't drop files from a
suite). `test_suites.sh` now
globs `Shared/Views/*.swift Shared/Views/*/*.swift` instead of naming single
files, so view splits can't drop files from a suite.

Rule of thumb for new work: add a file in the right module, register its test
suite, claim your paths, gate your builds. Do not grow any file past ~800
lines without a split plan in this table.
