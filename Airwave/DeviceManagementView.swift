import Combine
import SwiftUI

nonisolated enum DeviceManagementAction: Equatable {
    case reset
    case forget
}

nonisolated struct DeviceManagementRow: Equatable, Identifiable {
    let id: String
    let deviceName: String
    let transport: String
    let status: String
    let hrirName: String
    let equalizerName: String
    let canConfigureOutput: Bool
    let canReset: Bool
    let canForget: Bool
}

nonisolated struct DeviceManagementConfirmation: Equatable {
    let action: DeviceManagementAction
    let deviceUID: String
    let deviceName: String
    let title: String
    let message: String
    let destructiveButtonTitle: String
}

@MainActor
final class DeviceManagementCoordinator: ObservableObject {
    @Published private(set) var pendingConfirmation: DeviceManagementConfirmation?
    @Published private(set) var rows: [DeviceManagementRow] = []

    private let profileManager: DeviceProfileManager
    private let hrirManager: HRIRManager
    private let equalizerManager: EqualizerManager
    private let resetOperation: (String) -> Bool
    private let forgetOperation: (String) -> Bool
    private var observation: AnyCancellable?

    init(
        profileManager: DeviceProfileManager,
        hrirManager: HRIRManager,
        equalizerManager: EqualizerManager,
        resetOperation: ((String) -> Bool)? = nil,
        forgetOperation: ((String) -> Bool)? = nil
    ) {
        self.profileManager = profileManager
        self.hrirManager = hrirManager
        self.equalizerManager = equalizerManager
        self.resetOperation = resetOperation ?? profileManager.resetProfile(deviceUID:)
        self.forgetOperation = forgetOperation ?? profileManager.forgetProfile(deviceUID:)
        rebuildRows()
        observation = profileManager.objectWillChange
            .merge(with: hrirManager.objectWillChange, equalizerManager.objectWillChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.rebuildRows() }
    }

    private func rebuildRows() {
        let rebuilt = profileManager.targets.map { target in
            let profile = target.savedProfile
            let hrirName = profile?.hrirPresetID.flatMap { id in
                hrirManager.presets.first { $0.id == id }?.name
            } ?? "None"
            let equalizerName = equalizerManager.preset(id: profile?.equalizerPresetID)?.displayName ?? "None"
            return DeviceManagementRow(
                id: target.deviceUID,
                deviceName: target.deviceName,
                transport: displayTransport(target.transport),
                status: target.isCurrent ? "Current" : (target.isAvailable ? "Connected" : "Not Connected"),
                hrirName: hrirName,
                equalizerName: equalizerName,
                canConfigureOutput: target.isAvailable,
                canReset: profile?.hrirPresetID != nil
                    || profile?.equalizerPresetID != nil
                    || profile?.outputChannels != nil,
                canForget: profile != nil && !target.isCurrent
            )
        }
        if rows != rebuilt { rows = rebuilt }
    }

    private func displayTransport(_ transport: String) -> String {
        switch transport.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) {
        case "buil", "built", "built-in", "builtin": "Built-in"
        case "blth", "bluetooth": "Bluetooth"
        case "usb": "USB"
        case "fire", "firewire": "FireWire"
        case "dprt", "displayport": "DisplayPort"
        case "hdmi": "HDMI"
        case "thun", "thunderbolt": "Thunderbolt"
        case "airp", "airplay": "AirPlay"
        case "virt", "virtual": "Virtual"
        case "grup", "aggregate": "Aggregate"
        default: transport.isEmpty ? "Unknown transport" : transport
        }
    }

    func requestReset(deviceUID: String) {
        guard let row = rows.first(where: { $0.id == deviceUID }), row.canReset else { return }
        pendingConfirmation = DeviceManagementConfirmation(
            action: .reset,
            deviceUID: row.id,
            deviceName: row.deviceName,
            title: "Reset " + row.deviceName + " profile?",
            message: "HRIR, EQ, and the saved output channel assignment will be cleared.",
            destructiveButtonTitle: "Reset Profile"
        )
    }

    func requestForget(deviceUID: String) {
        guard let row = rows.first(where: { $0.id == deviceUID }), row.canForget else { return }
        pendingConfirmation = DeviceManagementConfirmation(
            action: .forget,
            deviceUID: row.id,
            deviceName: row.deviceName,
            title: "Forget " + row.deviceName + "?",
            message: "A connected device stays listed. A profile is created when you save an output assignment or choose a preset.",
            destructiveButtonTitle: "Forget Device"
        )
    }

    func cancelConfirmation() {
        pendingConfirmation = nil
    }

    @discardableResult
    func confirmPendingAction() -> Bool {
        guard let confirmation = pendingConfirmation else { return false }
        pendingConfirmation = nil

        defer { rebuildRows() }
        switch confirmation.action {
        case .reset:
            return resetOperation(confirmation.deviceUID)
        case .forget:
            return forgetOperation(confirmation.deviceUID)
        }
    }
}

struct DeviceManagementView: View {
    @StateObject private var coordinator = DeviceManagementCoordinator(
        profileManager: .shared, hrirManager: .shared, equalizerManager: .shared
    )
    @StateObject private var outputPresentation = ConfigureOutputPopoverCoordinator(profiles: .shared)
    @State private var selectedDeviceUID: String?

    var body: some View {
        VStack(spacing: 0) {
            devices.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            actionFooter
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .airwaveCard()
        .onAppear { selectedDeviceUID = nil }
        .onChange(of: coordinator.rows) { _, rows in
            let devices = Set(rows.map(\.id))
            if let selectedDeviceUID, !devices.contains(selectedDeviceUID) { self.selectedDeviceUID = nil }
            outputPresentation.pruneDrafts(retaining: devices)
        }
        .onDisappear { outputPresentation.discardAllDrafts() }
        .confirmationDialog(
            coordinator.pendingConfirmation?.title ?? "",
            isPresented: Binding(
                get: { coordinator.pendingConfirmation != nil },
                set: { if !$0 { coordinator.cancelConfirmation() } }
            ),
            presenting: coordinator.pendingConfirmation
        ) { confirmation in
            Button(confirmation.destructiveButtonTitle, role: .destructive) {
                if coordinator.confirmPendingAction() { outputPresentation.discardDraft(for: confirmation.deviceUID) }
            }
            Button("Cancel", role: .cancel, action: coordinator.cancelConfirmation)
        } message: { Text($0.message) }
    }

    @ViewBuilder
    private var devices: some View {
        if coordinator.rows.isEmpty {
            AirwaveEmptyLibraryState(
                systemImage: "headphones", title: "No physical outputs available",
                description: "Connected physical outputs and devices Airwave remembers will appear here."
            )
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(coordinator.rows) { row in
                        deviceRow(row)
                        if row.id != coordinator.rows.last?.id { Divider().padding(.leading, 16) }
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    private func deviceRow(_ row: DeviceManagementRow) -> some View {
        let selected = selectedDeviceUID == row.id
        return Button { selectedDeviceUID = row.id } label: {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(row.deviceName)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Text("\(row.transport) · \(row.status)")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 3) {
                    Text("HRIR: \(row.hrirName)")
                    Text("EQ: \(row.equalizerName)")
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, AirwaveLayout.rowHorizontalPadding)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(selected ? AirwavePalette.hover : .clear, in: RoundedRectangle(cornerRadius: 6))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityValue(selected ? "Selected" : "Not selected")
    }

    private var actionFooter: some View {
        let selectedRow = coordinator.rows.first { $0.id == selectedDeviceUID }
        return HStack(spacing: 8) {
            Button("Configure output…") {
                guard let selectedRow else { return }
                outputPresentation.present(deviceUID: selectedRow.id, deviceName: selectedRow.deviceName)
            }
            .buttonStyle(.bordered).controlSize(.small)
            .disabled(selectedRow?.canConfigureOutput != true)
            .accessibilityLabel(
                selectedRow.map { "Configure output for \($0.deviceName)" } ?? "Configure output"
            )
            .popover(isPresented: Binding(
                get: { outputPresentation.presentedDeviceUID != nil },
                set: { if !$0 { outputPresentation.dismissTransiently() } }
            )) {
                if let editor = outputPresentation.presentedEditor {
                    ConfigureOutputView(
                        coordinator: editor,
                        onCancel: { outputPresentation.cancelPresentedDraft(for: editor.deviceUID) },
                        onSave: { outputPresentation.savePresentedDraft(for: editor.deviceUID) }
                    )
                }
            }
            if let selectedRow, !selectedRow.canConfigureOutput {
                Text("Reconnect device to configure output channels")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            Spacer(minLength: 0)
            Button("Reset Profile") {
                if let selectedDeviceUID { coordinator.requestReset(deviceUID: selectedDeviceUID) }
            }
            .buttonStyle(.bordered).controlSize(.small)
            .disabled(selectedRow?.canReset != true)
            .accessibilityLabel(selectedRow.map { "Reset Profile for \($0.deviceName)" } ?? "Reset Profile")
            Button("Forget Device") {
                if let selectedDeviceUID { coordinator.requestForget(deviceUID: selectedDeviceUID) }
            }
            .buttonStyle(.bordered).controlSize(.small)
            .disabled(selectedRow?.canForget != true)
            .accessibilityLabel(selectedRow.map { "Forget \($0.deviceName)" } ?? "Forget Device")
        }
        .padding(AirwaveLayout.cardPadding)
    }
}
