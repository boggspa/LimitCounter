import Combine
import SwiftUI


// MARK: - ReorderableStack

/// A stack that owns its own controller: the meter rows of one block or one
/// period section.
struct ReorderableStack<Item, Row: View, Phantom: View>: View {
    let items: [Item]
    let key: (Item) -> String
    var spacing: CGFloat = 6
    let accent: (Item) -> Color
    let onMove: (_ key: String, _ gap: Int) -> Void
    @ViewBuilder let row: (Item, ReorderController) -> Row
    @ViewBuilder let phantom: (Item) -> Phantom

    @StateObject private var controller = ReorderController()

    var body: some View {
        let keyed = items.map { KeyedItem(id: key($0), item: $0) }
        let byKey = Dictionary(keyed.map { ($0.id, $0.item) }, uniquingKeysWith: { first, _ in first })
        VStack(alignment: .leading, spacing: spacing) {
            ForEach(keyed) { entry in
                row(entry.item, controller)
                    .reorderItem(entry.id, controller: controller)
            }
        }
        .reorderStack(
            controller: controller,
            order: keyed.map(\.id),
            accent: { byKey[$0].map(accent) ?? ProGlassTheme.accent },
            onMove: onMove,
            phantom: { key in
                if let item = byKey[key] {
                    phantom(item)
                }
            }
        )
    }

    private struct KeyedItem: Identifiable {
        let id: String
        let item: Item
    }
}

