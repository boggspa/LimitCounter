import Charts
import SwiftUI


// MARK: - ProviderDetailView_Previews

struct ProviderDetailView_Previews: PreviewProvider {
    static var previews: some View {
        NavigationStack {
            ProviderDetailView(snapshot: MockData.openAIAPISnapshot)
        }
        .preferredColorScheme(.dark)
    }
}

