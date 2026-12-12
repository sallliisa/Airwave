import AppKit
import AudioToolbox
import Combine
import CoreAudioKit
import SwiftUI
import UniformTypeIdentifiers

final class AirwaveSpatialViewController: AUViewController, AUAudioUnitFactory {
    private let editor = SpatialPresetPickerModel()

    nonisolated func createAudioUnit(with componentDescription: AudioComponentDescription) throws -> AUAudioUnit {
        try editor.attach(AirwaveSpatialAudioUnit(componentDescription: componentDescription))
    }

    override func loadView() {
        preferredContentSize = NSSize(width: 360, height: 270)
        view = NSHostingView(rootView: SpatialPresetPicker(model: editor))
        view.frame.size = preferredContentSize
    }
}

@MainActor
private final class SpatialPresetPickerModel: PresetEditor<AirwaveSpatialAudioUnit> {
    @Published var presets: [AUAudioUnitPreset] = []
    @Published var selection: AUAudioUnitPreset?
    @Published var detachedName: String?

    override func refresh() {
        guard let unit else { return }
        presets = unit.userPresets
        selection = unit.selectedUserPreset(in: presets)
        detachedName = selection == nil ? unit.presetName : nil
    }

    func importPreset() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.wav]
        panel.prompt = "Import"
        panel.begin { [weak self] result in
            guard result == .OK, let url = panel.url else { return }
            self?.apply { try $0.importPreset(from: url) }
        }
    }
}

private struct SpatialPresetPicker: View {
    @ObservedObject var model: SpatialPresetPickerModel
    @State private var presetToRename: AUAudioUnitPreset?
    @State private var presetName = ""
    @State private var presetToDelete: AUAudioUnitPreset?
    @State private var hoveringPresetActions = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("HRIR Presets")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)

            VStack(spacing: 0) {
                rows
                Divider()
                footer
            }
            .background(.primary.opacity(0.045), in: .rect(cornerRadius: 8))

            if let name = model.detachedName {
                Text("Current preset · \(name)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if let error = model.error {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }
        }
        .padding(14)
        .frame(minWidth: 320, minHeight: 220)
        .disabled(model.unit == nil)
        .observePresets(model, event: AirwaveSpatialAudioUnit.presetDidChange)
        .renamePreset("Rename Preset", preset: $presetToRename, name: $presetName) { preset, name in
            model.apply { try $0.renameUserPreset(preset, to: name) }
        }
        .alert("Delete “\(presetToDelete?.name ?? "")”?", isPresented: Binding(
            get: { presetToDelete != nil }, set: { if !$0 { presetToDelete = nil } }
        ), presenting: presetToDelete) { preset in
            Button("Delete", role: .destructive) { model.apply { try $0.deleteUserPreset(preset) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Effects using this preset will keep their current settings.")
        }
    }

    private var rows: some View {
        let presets = model.presets
        return Group {
            if presets.isEmpty {
                Text("No presets")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(presets, id: \.number) { preset in
                            let selected = preset.number == model.selection?.number
                            Button { model.apply { try $0.useUserPreset(preset) } } label: {
                                HStack {
                                    Text(preset.name).font(.callout).lineLimit(1)
                                    Spacer()
                                    if selected {
                                        Image(systemName: "checkmark")
                                            .font(.caption.weight(.semibold))
                                            .accessibilityHidden(true)
                                    }
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            .background(selected ? Color.primary.opacity(0.08) : .clear,
                                        in: .rect(cornerRadius: 6))
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .accessibilityIdentifier("spatial-preset.\(preset.number)")
                        }
                    }
                    .padding(6)
                }
            }
        }
        .frame(minHeight: 88, maxHeight: .infinity)
        .accessibilityIdentifier("spatial-preset-list")
    }

    private var footer: some View {
        let selected = model.selection
        return HStack(spacing: 8) {
            Button("Import…", action: model.importPreset)
                .buttonStyle(.borderedProminent)
            Spacer()
            Menu {
                if let selected {
                    Button("Rename…") {
                        presetName = selected.name
                        presetToRename = selected
                    }
                    Button("Delete…") { presetToDelete = selected }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 28, height: 28)
                    .contentShape(.rect)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(selected == nil)
            .background(hoveringPresetActions && selected != nil ? Color.primary.opacity(0.08) : .clear,
                        in: .rect(cornerRadius: 6))
            .onHover { hoveringPresetActions = $0 }
            .accessibilityLabel("Manage selected preset")
            .accessibilityIdentifier("spatial-preset-actions")
            .help("Manage selected preset")
        }
        .controlSize(.small)
        .padding(10)
    }
}
