import SwiftUI

/// Bambooed's Reflex switches and the tasks PandaDive remembers.
struct ReflexSettingsView: View {
    @ObservedObject var state: Session
    @State private var remembered: [Recipe] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            option("Fast programs (experimental)", isOn: $state.reflex.programs,
                   "Bambooed plans several steps at once, and PandaDive checks each one on this Mac before the next.")
            option("Remember tasks that worked (experimental)", isOn: $state.reflex.learning,
                   "Saved tasks stay on this Mac. During a run, Bambooed gets goal suggestions only for this app and, when recorded, this site.")
            if !remembered.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Remembered tasks").foregroundStyle(DiveColor.secondary)
                        Spacer(minLength: 0)
                        Button("Delete all") { change { try state.recipes.deleteAll() } }.controlSize(.small)
                    }
                    ForEach(remembered, id: \.id) { recipe in
                        HStack(spacing: 8) {
                            Text(verbatim: recipe.goal.display).lineLimit(1).truncationMode(.tail)
                                .foregroundStyle(DiveColor.ink).help(recipe.goal.display)
                            Spacer(minLength: 0)
                            Button("Delete") { change { try state.recipes.delete(recipe.id) } }.controlSize(.small)
                                .accessibilityLabel("Delete \(recipe.goal.display)")
                        }
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 10)
                .modifier(DiveGlass(shape: RoundedRectangle(cornerRadius: 12), fallback: DiveColor.raised))
            }
        }
        .font(.system(size: 13, weight: .medium)).buttonStyle(DiveButton())
        .onAppear { remembered = state.recipes.list() }
    }

    private func option(_ title: String, isOn: Binding<Bool>, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Toggle(title, isOn: isOn).toggleStyle(.switch).controlSize(.small).foregroundStyle(DiveColor.ink)
            Text(detail).font(.caption).foregroundStyle(DiveColor.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func change(_ body: () throws -> Void) {
        do { try body() } catch { NSLog("PandaDive couldn’t change remembered tasks: %@", "\(error)") }
        remembered = state.recipes.list()
    }
}
