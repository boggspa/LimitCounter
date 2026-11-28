import SwiftUI
import AppKit

#if os(macOS)


// MARK: - MiniMetadataLine

struct MiniMetadataLine: View {
    let plan: String?
    let updatedAt: Date

    var body: some View {
        HStack(spacing: 4) {
            if let plan, !plan.isEmpty {
                Text(plan)
                    .lineLimit(1)
                Text("-")
            }
            Text("Updated \(updatedAt.relativeString)")
                .lineLimit(1)
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(.secondary)
        .minimumScaleFactor(0.75)
    }
}


#endif
