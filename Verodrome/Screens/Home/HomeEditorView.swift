import SwiftUI
import VerodromeKit

struct HomeEditorView: View {
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Visible Sections") {
                    ForEach(settings.enabledHomeSections) { section in
                        Text(section.title)
                    }
                    .onMove { from, to in
                        settings.enabledHomeSections.move(fromOffsets: from, toOffset: to)
                        settings.save()
                    }
                    .onDelete { indexSet in
                        settings.enabledHomeSections.remove(atOffsets: indexSet)
                        settings.save()
                    }
                }
                .verodromePlainRow()

                Section("Hidden Sections") {
                    // Its own identity, not the section's: with a shared one the list moves
                    // the hidden row up into Visible Sections as it is, and it arrives
                    // without the remove and drag controls.
                    ForEach(hiddenSections, id: \.hiddenRowID) { section in
                        Button {
                            settings.enabledHomeSections.append(section)
                            settings.save()
                        } label: {
                            Label(section.title, systemImage: "plus.circle")
                        }
                    }
                }
                .verodromePlainRow()
            }
            .verodromePlainList()
            // Reordering and removing are all this screen is for, so the handles are
            // always out rather than behind an Edit button.
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Customize Home")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private var hiddenSections: [HomeSection] {
        HomeSection.allCases.filter { !settings.enabledHomeSections.contains($0) }
    }
}

private extension HomeSection {
    var hiddenRowID: String { "hidden.\(rawValue)" }
}
