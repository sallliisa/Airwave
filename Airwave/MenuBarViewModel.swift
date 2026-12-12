import AppKit
import Combine

@MainActor
final class MenuBarViewModel: ObservableObject {
    static let shared = MenuBarViewModel()

    let runtime = AudioRuntimeState.shared
    let hrirManager = HRIRManager.shared
    let profileManager = DeviceProfileManager.shared

    /// Selection for the device Airwave is currently playing through.
    func selectPreset(_ preset: HRIRPreset?) {
        profileManager.setCurrentHRIRPresetID(preset?.id)
    }

    /// Selection for the device being edited in Settings, which is not
    /// necessarily the current output.
    func selectEditingHRIRPreset(_ preset: HRIRPreset?) {
        profileManager.setHRIRPresetID(preset?.id)
    }

    func selectEditingEqualizerPreset(_ presetID: UUID?) {
        profileManager.setEqualizerPresetID(presetID)
    }

    static func sortedPresets(_ presets: [HRIRPreset]) -> [HRIRPreset] {
        presets.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    var presentation: RuntimeMenuPresentation {
        .make(from: runtime.status)
    }

    func retryAudio() {
        AudioRuntimeController.shared.retryNow()
    }

    func openSystemAudioRecordingSettings() {
        AudioRuntimeController.shared.openSystemAudioRecordingSettings()
    }

    func showAbout() {
        closeMenuBarPopover()
        AppDelegate.windows.apply(.regular)
        NSApp.orderFrontStandardAboutPanel(nil)
        if let window = NSApp.windows.first(where: { $0.title.localizedCaseInsensitiveContains("About") }) {
            window.identifier = ApplicationWindows.aboutID
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    func closeMenuBarPopover() {
        AppDelegate.windows.closeMenuBarPopover()
    }

    func quitApp() {
        AppDelegate.quit()
    }
}
