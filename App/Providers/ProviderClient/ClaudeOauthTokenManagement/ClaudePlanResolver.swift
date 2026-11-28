import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - resolveClaudePlanInfo

/// Maps the raw `subscriptionType` / `rateLimitTier` fields out of the
/// `claudeAiOauth` keychain dict into a `ClaudePlanInfo`. Returns nil if
/// the keychain entry doesn't exist or doesn't carry a subscription type
/// (older Claude Code CLI builds) — in which case the caller falls back
/// to the generic "Claude Code" label.
///
/// Important caveat: these fields are baked into the OAuth credential at
/// the moment Claude Code CLI authorized, and Anthropic doesn't refresh
/// them on token rotation. If a user upgrades from Pro to Max but never
/// re-runs `/login` in the CLI, the keychain still reads "pro". The
/// `/api/oauth/usage` response itself is the live source of truth for
/// which model-specific meters actually exist for this token — see
/// `fetchOAuthQuota` for that gate.

