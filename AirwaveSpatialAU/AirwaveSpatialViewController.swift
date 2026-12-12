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

@MainActor private final class SpatialPresetPickerModel: PresetEditor<AirwaveSpatialAudioUnit> {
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
        choose(panel) { try $0.importPreset(from: $1) }
    }
}

private struct SpatialPresetPicker: View {
    @ObservedObject var model: SpatialPresetPickerModel
    @State private var presetToDelete: AUAudioUnitPreset?
    @State private var hoveringPresetActions = false
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("HRIR Presets").font(.headline).accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                rows
                Divider()
                footer
            }
            .background(.primary.opacity(0.045), in: .rect(cornerRadius: 8))
            if let name = model.detachedName {
                Text("Current preset · \(name)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            if let error = model.error { Text(error).font(.callout).foregroundStyle(.red).lineLimit(2) }
        }
        .padding(14).frame(minWidth: 320, minHeight: 220).disabled(model.unit == nil)
        .editingPresets(model, renameTitle: "Rename Preset")
        .alert("Delete “\(presetToDelete?.name ?? "")”?", isPresented: Binding(
            get: { presetToDelete != nil }, set: { if !$0 { presetToDelete = nil } }), presenting: presetToDelete) { preset in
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
                Text("No presets").font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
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
                                        Image(systemName: "checkmark").font(.caption.weight(.semibold)).accessibilityHidden(true)
                                    }
                                }
                                .padding(.horizontal, 12).padding(.vertical, 8).contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            .background(selected ? Color.primary.opacity(0.08) : .clear, in: .rect(cornerRadius: 6))
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .accessibilityIdentifier("spatial-preset.\(preset.number)")
                        }
                    }
                    .padding(6)
                }
            }
        }
        .frame(minHeight: 88, maxHeight: .infinity).accessibilityIdentifier("spatial-preset-list")
    }

    private var footer: some View {
        let selected = model.selection
        return HStack(spacing: 8) {
            Button("Import…", action: model.importPreset).buttonStyle(.borderedProminent)
            Spacer()
            PresetActions {
                if let selected {
                    Button("Rename…") { model.renaming = selected }
                    Button("Delete…") { presetToDelete = selected }
                }
            }
            .frame(width: 28, height: 28).disabled(selected == nil)
            .background(hoveringPresetActions && selected != nil ? Color.primary.opacity(0.08) : .clear,
                        in: .rect(cornerRadius: 6))
            .onHover { hoveringPresetActions = $0 }
            .accessibilityLabel("Manage selected preset").accessibilityIdentifier("spatial-preset-actions")
            .help("Manage selected preset")
        }
        .controlSize(.small).padding(10)
    }
}

private struct PresetActions<Items: View>: NSViewRepresentable {
    @ViewBuilder let items: () -> Items

    func makeNSView(context: Context) -> ActionsButton {
        let button = ActionsButton(frame: .zero)
        button.image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .semibold))
        button.imagePosition = .imageOnly
        button.isBordered = false
        button.target = button
        button.action = #selector(ActionsButton.openMenu)
        return button
    }

    func updateNSView(_ button: ActionsButton, context: Context) {
        button.isEnabled = context.environment.isEnabled
        button.makeMenu = { NSHostingMenu(rootView: items()) }
    }
}

private final class ActionsButton: NSButton {
    var makeMenu: (() -> NSMenu)?
    @objc func openMenu() {
        guard let menu = makeMenu?() else { return }
        menu.popUp(positioning: nil, at: CGPoint(x: bounds.maxX - menu.size.width, y: 0), in: self)
    }
}
