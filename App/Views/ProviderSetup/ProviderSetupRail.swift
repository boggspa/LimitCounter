import SwiftUI

#if os(macOS)

/// The setup sheet's left rail: navigation and status only, deliberately quiet.
///
/// Rows are grouped by status because the two questions people actually arrive
/// with are "what is broken?" and "what have I not done yet?". Each state has a
/// distinct glyph *shape* as well as a colour, so reading down the leading
/// gutter gives the whole picture before any colour is processed.
struct ProviderSetupRail: View {
    @ObservedObject var model: ProviderSetupModel
    /// Extra space above the first row, for the window's traffic lights. A
    /// padding rather than a safe-area inset: an inset spacer is flexible in
    /// width and makes the rail stretch in its `HStack`.
    var topInset: CGFloat = 0
    @State var showAddProvider = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    overviewRow

                    section("Needs attention", model.attentionProviderIDs)
                    section("Connected", model.connectedProviderIDs)
                    section("Not set up", model.notSetUpProviderIDs)
                }
                .padding(.horizontal, 10)
                .padding(.top, 12 + topInset)
                .padding(.bottom, 12)
            }
            .scrollContentBackground(.hidden)

            Divider().opacity(0.18)

            footer
        }
        .frame(width: 240)
        .background(
            GlassPanel(
                style: .darkPanel,
                accent: .white,
                shape: Rectangle(),
                intensity: .settings
            )
        )
    }

    // MARK: Rows








}


#endif
