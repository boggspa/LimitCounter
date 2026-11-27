import SwiftUI
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Previews

struct QuotaCardView_Previews: PreviewProvider {
    static var previews: some View {
        Group {
            ScrollView {
                VStack(spacing: 16) {
                    QuotaCardView(snapshot: MockData.claudeSnapshot)
                    QuotaCardView(snapshot: MockData.codexSnapshot)
                    QuotaCardView(snapshot: MockData.cursorSnapshot)
                    QuotaCardView(snapshot: MockData.errorSnapshot)
                    QuotaCardView(snapshot: MockData.notConfiguredSnapshot)
                }
                .padding()
            }
            .background(Color(hex: "#0A0A0F"))

            QuotaCardSmallView(snapshot: MockData.claudeSnapshot)
                .frame(width: 155, height: 155)
        }
        .preferredColorScheme(.dark)
    }
}
