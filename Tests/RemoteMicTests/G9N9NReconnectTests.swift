import CoreBluetooth
import Foundation
import Testing
@testable import RemoteMic

@MainActor
@Suite("G9 auto-reconnect")
struct G9N9NReconnectTests {
    @Test func centralDelegateExposesOnlyAutoReconnectDisconnectSelectorOnMacOS14Plus() throws {
        var capturedDelegate: CBCentralManagerDelegate?
        let bridge = G9N9NBluetoothBridge(makeCentral: { delegate in
            capturedDelegate = delegate
            return nil
        })
        bridge.start()
        defer { bridge.stop() }

        let delegate = try #require(capturedDelegate as? NSObject)
        let legacySelector = NSSelectorFromString("centralManager:didDisconnectPeripheral:error:")
        let autoReconnectSelector = NSSelectorFromString(
            "centralManager:didDisconnectPeripheral:timestamp:isReconnecting:error:"
        )

        if #available(macOS 14.0, *) {
            #expect(delegate.responds(to: autoReconnectSelector))
            #expect(!delegate.responds(to: legacySelector))
        } else {
            #expect(delegate.responds(to: legacySelector))
            #expect(!delegate.responds(to: autoReconnectSelector))
        }
    }

    @Test func legacyFallbackDelegateExposesOnlyLegacyDisconnectSelector() throws {
        let bridge = G9N9NBluetoothBridge(makeCentral: { _ in nil })
        let delegate = try #require(bridge.makeCentralDelegate(supportsAutoReconnect: false) as? NSObject)
        let legacySelector = NSSelectorFromString("centralManager:didDisconnectPeripheral:error:")
        let autoReconnectSelector = NSSelectorFromString(
            "centralManager:didDisconnectPeripheral:timestamp:isReconnecting:error:"
        )

        #expect(delegate.responds(to: legacySelector))
        #expect(!delegate.responds(to: autoReconnectSelector))
    }

    @Test func disconnectRecoveryActionPreservesSystemAutoReconnectOnlyForVerifiedPeripheral() {
        let knownID = UUID()
        let otherID = UUID()

        #expect(
            G9N9NBluetoothBridge.disconnectRecoveryAction(
                peripheralID: knownID,
                lastReadyPeripheral: knownID,
                retryKnownDevice: true,
                isReconnecting: true
            ) == .preserveSystemAutoReconnect
        )
        #expect(
            G9N9NBluetoothBridge.disconnectRecoveryAction(
                peripheralID: knownID,
                lastReadyPeripheral: knownID,
                retryKnownDevice: true,
                isReconnecting: false
            ) == .scheduleKnownDeviceConnect
        )
        #expect(
            G9N9NBluetoothBridge.disconnectRecoveryAction(
                peripheralID: otherID,
                lastReadyPeripheral: knownID,
                retryKnownDevice: true,
                isReconnecting: true
            ) == .scheduleDiscovery
        )
        #expect(
            G9N9NBluetoothBridge.disconnectRecoveryAction(
                peripheralID: knownID,
                lastReadyPeripheral: nil,
                retryKnownDevice: true,
                isReconnecting: true
            ) == .scheduleDiscovery
        )
        #expect(
            G9N9NBluetoothBridge.disconnectRecoveryAction(
                peripheralID: knownID,
                lastReadyPeripheral: knownID,
                retryKnownDevice: false,
                isReconnecting: true
            ) == .scheduleDiscovery
        )
    }

    @Test func centralDelegateDoesNotRetainBridge() {
        weak var weakBridge: G9N9NBluetoothBridge?
        var retainedDelegate: CBCentralManagerDelegate?
        do {
            let bridge = G9N9NBluetoothBridge(makeCentral: { delegate in
                retainedDelegate = delegate
                return nil
            })
            weakBridge = bridge
            bridge.start()
            bridge.stop()
        }
        #expect(retainedDelegate != nil)
        #expect(weakBridge == nil)
    }
}
