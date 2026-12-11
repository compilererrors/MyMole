import MyMoleDesign
import SwiftUI

struct StatusLayoutEditor: View {
    @Binding var layout: StatusLayout
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        DSDialog(
            "Customize Live Status",
            message: "Choose visible cards and their size. Drag rows or use the arrows to change order. Your layout is saved on this Mac.",
            symbol: "square.grid.2x2"
        ) {
            List {
                ForEach(layout.cards) { card in
                    HStack(spacing: DS.Space.md) {
                        Toggle(isOn: Binding(get: { card.visible }, set: { layout.setVisible($0, for: card.id) })) {
                            Label(card.id.title, systemImage: card.id.symbol)
                        }
                        .toggleStyle(.checkbox)
                        .accessibilityIdentifier("status.visible." + card.id.rawValue)
                        Spacer(minLength: DS.Space.sm)
                        Picker("Size", selection: Binding(get: { card.size }, set: { layout.setSize($0, for: card.id) })) {
                            ForEach(StatusCardSize.allCases) { Text($0.title).tag($0) }
                        }
                        .fixedSize()
                        .accessibilityLabel("Size for \(card.id.title)")
                        .accessibilityIdentifier("status.size." + card.id.rawValue)
                        Button {
                            layout.move(card.id, by: -1)
                        } label: {
                            Image(systemName: "arrow.up")
                        }
                        .disabled(layout.cards.first?.id == card.id)
                        .accessibilityLabel("Move \(card.id.title) earlier")
                        .accessibilityIdentifier("status.earlier." + card.id.rawValue)
                        Button {
                            layout.move(card.id, by: 1)
                        } label: {
                            Image(systemName: "arrow.down")
                        }
                        .disabled(layout.cards.last?.id == card.id)
                        .accessibilityLabel("Move \(card.id.title) later")
                        .accessibilityIdentifier("status.later." + card.id.rawValue)
                    }
                    .padding(.vertical, DS.Space.xs)
                }
                .onMove { layout.move(from: $0, to: $1) }
            }
            .scrollContentBackground(.hidden)
            .dialogWell(height: 380)
            DSText("You can also use Edit Layout on the page. Row heights stay aligned, and hidden cards remain available from the hidden-cards menu.", .metadata)
        } actions: {
            Button("Done") { dismiss() }.primaryAction().keyboardShortcut(.cancelAction)
        }
        .status {
            DSFlow(spacing: DS.Space.sm) {
                Button("Show All Cards") { layout.showAll() }.disabled(layout.hidden.isEmpty)
                    .accessibilityIdentifier("status.show-all")
                Button("Restore Default Layout") { layout = StatusLayout() }
                    .accessibilityIdentifier("status.restore-default")
            }
        }
    }
}
