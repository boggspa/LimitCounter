import Foundation



// MARK: - ModelPricingStatus

nonisolated enum ModelPricingStatus: String, Codable {
    case estimated, subscription, free, pending
    var title: String {
        switch self {
        case .estimated: return "API equivalent"
        case .subscription: return "Subscription"
        case .free: return "Free API model"
        case .pending: return "Price pending"
        }
    }
}

