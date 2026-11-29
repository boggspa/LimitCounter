import Charts
import SwiftUI


// MARK: - CodexDetailView_Previews

struct CodexDetailView_Previews: PreviewProvider {
    static var previews: some View {
        NavigationStack {
            CodexDetailView(usageSnapshot: MockData.codexSnapshot, telemetrySnapshot: MockData.codexTelemetrySnapshot)
        }
        .preferredColorScheme(.dark)
    }
}

