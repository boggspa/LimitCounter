import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif

// MARK: - Generic Web Billing Client (Meta / Cerebras)

/// A balance reading scraped from a provider's billing page. `balance` is the
/// current available credit; `spend` is the billing-period spend when the page
/// exposes it; `periodEnd` is the next reset when the page exposes it.
// MARK: - WebBillingReading
public nonisolated struct WebBillingReading: Sendable, Codable {
    public let balance: Double?
    public let spend: Double?
    public let currency: String
    public let periodEnd: Date?

    public init(
        balance: Double?,
        spend: Double?,
        currency: String,
        periodEnd: Date?
     ) {
        self.balance = balance
        self.spend = spend
        self.currency = currency
        self.periodEnd = periodEnd
     }

    public var isEmpty: Bool {
        balance == nil && spend == nil
    }
}




