import Combine
import XCTest
@testable import Airwave

@MainActor
final class OutputDeviceDiscoveryCoordinatorTests: XCTestCase {
    func testInventoryRecoversFromAnUnreadableDeviceListAndReplacesDisconnectedDevices() async throws {
        let profiles = DeviceProfileManager(defaults: try profileDefaults())
        let client = DiscoveryClient()
        let discovery = OutputDeviceDiscoveryCoordinator(profiles: profiles, client: client)
        discovery.launch()
        XCTAssertTrue(profiles.availableOutputs.isEmpty)

        for device in [profileDevice(id: 1, uid: "usb", name: "USB", channels: 4, channelLabels: [1, 2, 1, 2]),
                       profileDevice(id: 2, uid: "built-in", name: "Built-in")] {
            let published = expectation(description: "Connected \(device.name)")
            let observation = profiles.$availableOutputs.dropFirst().sink { outputs in
                XCTAssertEqual(outputs, [device])
                published.fulfill()
            }
            client.handler?([device])
            await fulfillment(of: [published], timeout: 2)
            observation.cancel()
        }
    }
}

private final class DiscoveryClient: OutputDeviceDiscovering {
    var handler: AvailableOutputChangeHandler?
    func availableOutputDevices() throws -> [OutputDeviceDescriptor] { throw AudioRuntimeError.deviceLost }
    func observeAvailableOutputs(_ handler: @escaping AvailableOutputChangeHandler) throws { self.handler = handler }
    func stopObservingAvailableOutputs() { handler = nil }
}
