import Foundation














// MARK: - ModelUsageError

nonisolated enum ModelUsageError: LocalizedError {
    case invalidArchive, database(String), folderAccess, incompleteFile
    var errorDescription: String? {
        switch self {
        case .invalidArchive: return "The analytics archive is invalid or from an unsupported version."
        case .database(let message): return "Analytics storage: \(message)"
        case .folderAccess: return "Connect the local log folder in provider setup to backfill model usage."
        case .incompleteFile: return "A log changed during the scan; it will be retried on the next refresh."
        }
    }
}

