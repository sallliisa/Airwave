import SwiftUI

struct EqualizerSettingsView: View {
    @ObservedObject private var manager = EqualizerManager.shared
    @ObservedObject private var profiles = DeviceProfileManager.shared
    @EnvironmentObject private var actions: MenuBarViewModel

    var body: some View {
        PresetLibraryView(manager: manager, chrome: .equalizer, presets: manager.presets,
                          selectedID: profiles.editingProfile?.equalizerPresetID, name: \.displayName,
                          onSelect: { actions.selectEditingEqualizerPreset($0?.id) })
    }
}
