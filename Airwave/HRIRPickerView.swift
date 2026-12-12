import SwiftUI

struct AirwaveHRIRPicker: View {
    enum Target { case current, editing }
    let target: Target
    @ObservedObject private var manager = HRIRManager.shared
    @ObservedObject private var profiles = DeviceProfileManager.shared
    @EnvironmentObject private var actions: MenuBarViewModel

    private var selectedID: UUID? {
        let profile = target == .current ? profiles.currentProfile : profiles.editingProfile
        return profile?.hrirPresetID
    }

    var body: some View {
        PresetLibraryView(manager: manager, chrome: .hrir, presets: manager.presets,
                          selectedID: selectedID, name: \.name, onSelect: select) { deleted in
            if deleted.id == selectedID { select(nil) }
        }
    }

    private func select(_ preset: HRIRPreset?) {
        switch target {
        case .current: actions.selectPreset(preset)
        case .editing: actions.selectEditingHRIRPreset(preset)
        }
    }
}
