import SwiftUI

struct PresetLibraryChrome {
    let configuration: PresetLibraryConfiguration
    let empty: AirwaveEmptyLibraryState
    let dropLabel: String
    let manageHelp: String
    let linkTitle: String
    let linkDestination: URL
    let linkHelp: String
    let deleteHelp: String
    let libraryFolderName: String
    let isSpatial: Bool

    static let hrir = PresetLibraryChrome(
        configuration: .hrir,
        empty: .init(
            systemImage: "waveform", title: "No HRIR presets",
            description: "Airwave normally ships NeutralSH1.0, RoomSH1.0, and StageSH1.0. Import a compatible WAV file to add another spatial profile."
        ),
        dropLabel: "Drop HRIR WAV files",
        manageHelp: "Reveal the managed HRIR Presets folder",
        linkTitle: "Get more HRIRs…",
        linkDestination: AirwaveResourceLinks.hrir,
        linkHelp: "Open the HeSuVi HRTF Database",
        deleteHelp: "Delete the selected managed HRIR preset",
        libraryFolderName: "HRIR Presets", isSpatial: true
    )

    static let equalizer = PresetLibraryChrome(
        configuration: .equalizer,
        empty: .init(
            systemImage: "slider.horizontal.3", title: "No equalizer presets",
            description: "Airwave normally ships five EQ presets. Import an EqualizerAPO .txt preset to add another profile."
        ),
        dropLabel: "Drop EQ presets or config folders",
        manageHelp: "Reveal the managed Equalizer Presets folder",
        linkTitle: "Get more equalizer presets…",
        linkDestination: AirwaveResourceLinks.equalizer,
        linkHelp: "Open AutoEq",
        deleteHelp: "Delete the selected managed preset",
        libraryFolderName: "Equalizer Presets", isSpatial: false
    )
}

struct PresetLibraryView<Preset: Identifiable & Equatable>: View {
    @StateObject private var coordinator: PresetLibraryCoordinator
    let chrome: PresetLibraryChrome
    let presets: [Preset]
    let selectedID: Preset.ID?
    let presetName: (Preset) -> String
    let deletion: (Preset) -> PresetLibraryDeletion
    let onSelect: (Preset?) -> Void
    let onDeleted: (Preset) -> Void

    init<Manager: PresetLibraryManaging>(
        manager: Manager, chrome: PresetLibraryChrome, presets: [Preset], selectedID: Preset.ID?,
        name: @escaping (Preset) -> String, onSelect: @escaping (Preset?) -> Void,
        onDeleted: @escaping (Preset) -> Void = { _ in }
    ) where Manager.Preset == Preset {
        _coordinator = StateObject(wrappedValue: PresetLibraryCoordinator(manager: manager, configuration: chrome.configuration))
        self.chrome = chrome
        self.presets = presets
        self.selectedID = selectedID
        self.presetName = name
        self.deletion = manager.libraryDeletion(for:)
        self.onSelect = onSelect
        self.onDeleted = onDeleted
    }

    private var selectedPreset: Preset? { presets.first { $0.id == selectedID } }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isTargeted = false
    @State private var pendingDelete: Preset?

    var body: some View {
        card
            .overlay {
                RoundedRectangle(cornerRadius: AirwaveLayout.cardCornerRadius)
                    .strokeBorder(
                        Color.primary.opacity(isTargeted ? 0.8 : 0),
                        style: StrokeStyle(lineWidth: 2, dash: [6, 4])
                    )
            }
            .overlay(alignment: .bottom) {
                if isTargeted {
                    Label(chrome.dropLabel, systemImage: "square.and.arrow.down")
                        .font(.callout.weight(.medium))
                        .padding(8)
                        .background(.regularMaterial, in: Capsule())
                        .padding(10)
                        .transition(.opacity)
                }
            }
            .dropDestination(for: URL.self) { urls, _ in
                coordinator.receive(urls)
                return true
            } isTargeted: { targeted in
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) { isTargeted = targeted }
            }
            .confirmationDialog(
                coordinator.conflicts.count == 1
                    ? "Replace existing preset?"
                    : "Replace \(coordinator.conflicts.count) existing presets?",
                isPresented: Binding(
                    get: { !coordinator.conflicts.isEmpty },
                    set: { if !$0 && !coordinator.conflicts.isEmpty { coordinator.resolveConflicts(.cancel) } }
                )
            ) {
                Button("Replace") { coordinator.resolveConflicts(.replace) }
                Button("Keep Existing", role: .cancel) {
                    coordinator.resolveConflicts(.keepExisting)
                }
            } message: {
                Text("Files with the same name can replace the managed copy. Other valid files will still import.")
            }
            .confirmationDialog(
                "Delete \(pendingDelete.map(presetName) ?? "preset")?",
                isPresented: Binding(
                    get: { pendingDelete != nil },
                    set: { if !$0 { pendingDelete = nil } }
                ),
                presenting: pendingDelete
            ) { preset in
                Button("Delete", role: .destructive) {
                    if coordinator.delete(deletion(preset), decision: .confirm) {
                        onDeleted(preset)
                    }
                    pendingDelete = nil
                }
                Button("Cancel", role: .cancel) { pendingDelete = nil }
            } message: { preset in
                Text("This deletes the managed copy of \(presetName(preset)) from Airwave’s \(chrome.libraryFolderName) folder.")
            }
            .confirmationDialog(
                coordinator.message?.title ?? "Preset library",
                isPresented: Binding(
                    get: { coordinator.message != nil },
                    set: { if !$0 { coordinator.dismissMessage() } }
                ),
                titleVisibility: .visible,
                presenting: coordinator.message
            ) { message in
                if let folder = message.folderToChoose {
                    Button("Choose Folder…") { coordinator.presentImportPanel(folderToChoose: folder) }
                }
                Button(message.folderToChoose == nil ? "OK" : "Cancel", role: .cancel) { coordinator.dismissMessage() }
            } message: { message in
                Text(message.text)
            }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                if presets.isEmpty {
                    chrome.empty
                } else {
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(PresetLibraryRowModel.rows(presets: presets, selectedID: selectedID,
                                                               name: presetName, sortedByName: chrome.isSpatial)) { row in
                                if chrome.isSpatial {
                                    button(row).accessibilityAddTraits(row.isSelected ? .isSelected : [])
                                } else {
                                    button(row).accessibilityValue(row.isSelected ? "Selected" : "Not selected")
                                }
                            }
                        }
                        .padding(6)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
        }
        .background(chrome.isSpatial ? .clear : AirwavePalette.raised, in: RoundedRectangle(cornerRadius: AirwaveLayout.cardCornerRadius))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func button(_ row: PresetLibraryRow<Preset>) -> some View {
        Button { onSelect(row.preset) } label: {
            HStack(spacing: chrome.isSpatial ? nil : 8) {
                Text(row.name).font(.callout).lineLimit(1)
                Spacer(minLength: chrome.isSpatial ? nil : 4)
                if row.isSelected { Image(systemName: "checkmark").font(.caption.weight(.semibold)) }
            }
            .padding(.horizontal, AirwaveLayout.rowHorizontalPadding)
            .padding(.vertical, AirwaveLayout.rowVerticalPadding)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(row.isSelected ? AirwavePalette.hover : .clear, in: RoundedRectangle(cornerRadius: 6))
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Button("Import…") { coordinator.presentImportPanel() }
                .buttonStyle(.borderedProminent).controlSize(.small)
            Button("Manage…") { coordinator.showInFinder() }
                .buttonStyle(.bordered).controlSize(.small)
                .help(chrome.manageHelp)
            Link(chrome.linkTitle, destination: chrome.linkDestination)
                .buttonStyle(.plain)
                .foregroundStyle(.tint)
                .font(.system(size: 11, weight: .medium))
                .help(chrome.linkHelp)
            Spacer(minLength: 0)
            Button("Delete", role: .destructive) {
                pendingDelete = selectedPreset
            }
            .buttonStyle(.bordered).controlSize(.small)
            .disabled(selectedPreset == nil)
            .help(chrome.deleteHelp)
        }
        .padding(AirwaveLayout.cardPadding)
    }
}
