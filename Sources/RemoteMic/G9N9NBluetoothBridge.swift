import AppKit
import CoreBluetooth
import Foundation

enum G9N9NDisconnectRecoveryAction: Equatable {
    case preserveSystemAutoReconnect
    case scheduleKnownDeviceConnect
    case scheduleDiscovery
}

/// One public G9N9N transport per host. Identity is proven through DIS before
/// subscribing to ATVV; a Google VID/PID or a Bluetooth name alone is insufficient.
final class G9N9NBluetoothBridge: NSObject, CBPeripheralDelegate {
    var onStatus: ((ChromecastLinkStatus) -> Void)?
    var onHCIIdentity: ((Data) -> Void)?
    var onCapabilities: ((ChromecastDeclaredCapabilities) -> Void)?
    var onVoiceStart: (() -> Void)?
    var onVoiceStop: ((ChromecastVoiceEndReason) -> Void)?
    var onSamples: (([Int16], Int) -> Void)?
    var onLog: ((String) -> Void)?
    var onWakeRecovery: (() -> Void)?
    let hid = G9N9NHIDMonitor()
    private let voice: G9N9NVoiceSession
    private var central: CBCentralManager?
    private var centralDelegate: CBCentralManagerDelegate?
    private var peripheral: CBPeripheral?
    private var transmit: CBCharacteristic?
    private var audio: CBCharacteristic?
    private var control: CBCharacteristic?
    private var model: String?
    private var manufacturer: String?
    private var serial: Data?
    private var serialCharacteristic: CBCharacteristic?
    private var identityPublished = false
    private(set) var enabled = false
    private var stopping = false
    private let makeCentral: (CBCentralManagerDelegate) -> CBCentralManager?
    private var admitted = false
    private var requestedCapabilities = false
    private var rejected = Set<UUID>()
    private var lastReadyPeripheral: UUID?
    private var retry: Timer?
    private var extend: Timer?
    private var initializationTimeout: DispatchWorkItem?
    private var reconnectWork: DispatchWorkItem?
    private var idle: DispatchWorkItem?
    private var tail: DispatchWorkItem?
    private let wakeNotifications: NotificationCenter
    private var wakeObserver: NSObjectProtocol?
    private var wakeRecoveryPending = false
    private var status: ChromecastLinkStatus = .disabled {
        didSet { if status != oldValue { onStatus?(status) } }
    }
    private static let service = CBUUID(string: ATVVProtocol.serviceUUID)
    private static let dis = CBUUID(string: "180A")
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(makeCentral: @escaping (CBCentralManagerDelegate) -> CBCentralManager? = {
        CBCentralManager(delegate: $0, queue: .main)
    }, wakeNotifications: NotificationCenter = NSWorkspace.shared.notificationCenter,
         voiceSession: G9N9NVoiceSession = G9N9NVoiceSession()) {
        self.makeCentral = makeCentral
        self.wakeNotifications = wakeNotifications
        voice = voiceSession
        super.init()
        voice.onWrite = { [weak self] in self?.write($0) }
        voice.onStart = { [weak self] in self?.onVoiceStart?() }
        voice.onStop = { [weak self] reason in
            self?.onVoiceStop?(reason)
            if reason.isNormal {
                // A normal live session proves the link recovered; leave the
                // host's asynchronous playback drain completely undisturbed.
                self?.wakeRecoveryPending = false
            } else {
                self?.recoverAfterWakeIfReady()
            }
        }
        voice.onSamples = { [weak self] in self?.onSamples?($0, $1) }
        voice.onLog = { [weak self] in self?.onLog?($0) }
        hid.onLog = { [weak self] in self?.onLog?($0) }
    }

    deinit {
        retry?.invalidate()
        extend?.invalidate()
        initializationTimeout?.cancel()
        reconnectWork?.cancel()
        idle?.cancel()
        tail?.cancel()
        if let wakeObserver { wakeNotifications.removeObserver(wakeObserver) }
        peripheral?.delegate = nil
        central?.delegate = nil
        central?.stopScan()
        centralDelegate = nil
    }

    func start() {
        guard !enabled, !stopping else { return }
        enabled = true
        wakeObserver = wakeNotifications.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.enabled else { return }
            self.wakeRecoveryPending = true
            self.recoverAfterWakeIfReady()
        }
        let delegate = makeCentralDelegate()
        centralDelegate = delegate
        central = makeCentral(delegate)
        retry = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            guard let self, self.enabled else { return }
            self.hid.refreshAccess()
            if self.central?.state == .unauthorized,
               CBCentralManager.authorization == .allowedAlways {
                self.central?.delegate = nil
                let refreshedDelegate = self.makeCentralDelegate()
                self.centralDelegate = refreshedDelegate
                self.central = self.makeCentral(refreshedDelegate)
            } else { self.discover() }
        }
        extend = Timer.scheduledTimer(withTimeInterval: 50, repeats: true) { [weak self] _ in
            self?.voice.extend()
        }
    }

    func stop() {
        guard !stopping else { return }
        stopping = true
        defer { stopping = false }
        enabled = false
        if let wakeObserver { wakeNotifications.removeObserver(wakeObserver) }
        wakeObserver = nil
        wakeRecoveryPending = false
        reconnectWork?.cancel()
        reconnectWork = nil
        retry?.invalidate()
        extend?.invalidate()
        retry = nil
        extend = nil
        central?.stopScan()
        clearConnection()
        lastReadyPeripheral = nil
        central?.delegate = nil
        central = nil
        centralDelegate = nil
        status = .disabled
    }

    func reconnect() {
        reconnect(preservingKnownPeripheral: false)
    }

    private func reconnect(preservingKnownPeripheral: Bool) {
        guard !stopping else { return }
        let preservedPeripheral = preservingKnownPeripheral ? lastReadyPeripheral : nil
        // A cancelled link can deliver didDisconnect after connect on the same
        // peripheral. A fresh manager isolates that old callback from this retry.
        if enabled { stop() }
        lastReadyPeripheral = preservedPeripheral
        rejected.removeAll()
        start()
    }

    private func recoverAfterWakeIfReady() {
        guard enabled, wakeRecoveryPending, !voice.active else { return }
        wakeRecoveryPending = false
        // A pending connection already waits for this remote to become available.
        if peripheral != nil, status == .searching { return }
        onLog?("G9N9N LINK phase=recovering reason=system_wake active_voice=false")
        onWakeRecovery?()
        reconnect(preservingKnownPeripheral: true)
    }

    func makeCentralDelegate(supportsAutoReconnect: Bool? = nil) -> CBCentralManagerDelegate {
        if supportsAutoReconnect != false, #available(macOS 14.0, *) {
            return G9N9NAutoReconnectCentralDelegate(bridge: self)
        }
        return G9N9NLegacyCentralDelegate(bridge: self)
    }

    static func disconnectRecoveryAction(
        peripheralID: UUID,
        lastReadyPeripheral: UUID?,
        retryKnownDevice: Bool,
        isReconnecting: Bool
    ) -> G9N9NDisconnectRecoveryAction {
        guard retryKnownDevice, lastReadyPeripheral == peripheralID else {
            return .scheduleDiscovery
        }
        return isReconnecting ? .preserveSystemAutoReconnect : .scheduleKnownDeviceConnect
    }

    func prepareHCIIdentity() {
        guard admitted, let serial else { return }
        onHCIIdentity?(serial)
    }

    func requestHCIIdentityRead() {
        guard admitted, let peripheral, let serialCharacteristic else { return }
        peripheral.readValue(for: serialCharacteristic)
    }

    private func publishHCIIdentity() {
        guard admitted, !identityPublished, let serial else { return }
        identityPublished = true
        onHCIIdentity?(serial)
    }

    func hostEnded() { voice.cancel(reason: "host_stop", now: now) }

    private func discover() {
        guard enabled, let central, central.state == .poweredOn,
              peripheral == nil, reconnectWork == nil else { return }
        status = .searching
        let candidates = central.retrieveConnectedPeripherals(withServices: [Self.service])
        if let candidate = candidates.first(where: { !rejected.contains($0.identifier) }) {
            connect(candidate)
        } else if let knownID = lastReadyPeripheral,
                  !rejected.contains(knownID),
                  let known = central.retrievePeripherals(withIdentifiers: [knownID]).first {
            onLog?("G9N9N LINK phase=waiting reason=known_device_connect")
            connect(known, waitingForKnownDevice: true)
        } else if !central.isScanning {
            central.scanForPeripherals(withServices: [Self.service])
        }
    }

    private func connect(_ candidate: CBPeripheral, waitingForKnownDevice: Bool = false) {
        guard enabled, let central, central.state == .poweredOn,
              peripheral == nil, !rejected.contains(candidate.identifier) else { return }
        central.stopScan()
        peripheral = candidate
        candidate.delegate = self
        status = waitingForKnownDevice ? .searching : .connecting
        if !waitingForKnownDevice {
            armInitializationTimeout(for: candidate)
        }
        if #available(macOS 14.0, *) {
            central.connect(candidate, options: [CBConnectPeripheralOptionEnableAutoReconnect: true])
        } else {
            central.connect(candidate)
        }
    }

    private func armInitializationTimeout(for candidate: CBPeripheral) {
        initializationTimeout?.cancel()
        let timeout = DispatchWorkItem { [weak self, weak candidate] in
            guard let self, let candidate, self.peripheral === candidate else { return }
            self.onLog?("G9N9N LINK phase=failed reason=initialization_timeout")
            self.recoverFromLinkError(candidate)
        }
        initializationTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: timeout)
    }

    private func recoverFromLinkError(_ candidate: CBPeripheral) {
        if let central {
            disconnected(central, candidate, retryKnownDevice: true, isReconnecting: false)
        } else {
            clearConnection()
            status = .disconnected
        }
    }

    private func clearConnection(keepingSystemReconnect: Bool = false) {
        initializationTimeout?.cancel()
        initializationTimeout = nil
        tail?.cancel()
        tail = nil
        idle?.cancel()
        idle = nil
        // Deliver cancellation while the characteristic still belongs to this link.
        voice.reset(now: now)
        hid.stop()
        onCapabilities?([])
        if !keepingSystemReconnect, let peripheral {
            peripheral.delegate = nil
            central?.cancelPeripheralConnection(peripheral)
            self.peripheral = nil
        }
        transmit = nil
        audio = nil
        control = nil
        model = nil
        manufacturer = nil
        serial = nil
        serialCharacteristic = nil
        identityPublished = false
        admitted = false
        requestedCapabilities = false
    }

    private func verifyIdentity() {
        guard let peripheral, let model, let manufacturer, !admitted else { return }
        guard G9N9NVoiceSession.matches(model: model, manufacturer: manufacturer) else {
            if rejected.count < 64 { rejected.insert(peripheral.identifier) }
            onLog?("G9N9N IDENTITY phase=rejected reason=dis_mismatch")
            clearConnection()
            discover()
            return
        }
        admitted = true
        publishHCIIdentity()
        onLog?("G9N9N IDENTITY phase=accepted model=g9n9n")
        for service in peripheral.services ?? [] where service.uuid == Self.service {
            peripheral.discoverCharacteristics([
                CBUUID(string: ATVVProtocol.transmitUUID),
                CBUUID(string: ATVVProtocol.audioUUID),
                CBUUID(string: ATVVProtocol.controlUUID),
            ], for: service)
        }
    }

    private func negotiate() {
        guard admitted, transmit != nil, audio?.isNotifying == true,
              control?.isNotifying == true, !requestedCapabilities else { return }
        requestedCapabilities = true
        write(ATVVProtocol.getCapabilitiesV10)
    }

    private func armIdleTimeout() {
        idle?.cancel()
        guard voice.active || voice.awaitingAudio, voice.stopDeadline == nil else { return }
        let generation = voice.generation
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.voice.active || self.voice.awaitingAudio,
                  self.voice.generation == generation else { return }
            self.voice.cancel(reason: "audio_timeout", now: self.now)
        }
        idle = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: timeout)
    }

    private func write(_ data: Data) {
        guard admitted, let peripheral, let transmit else { return }
        let type: CBCharacteristicWriteType = transmit.properties.contains(.write) ? .withResponse : .withoutResponse
        if type == .withoutResponse, !peripheral.canSendWriteWithoutResponse {
            onLog?("G9N9N WRITE phase=failed reason=backpressure")
            if data.first != 0x0D { voice.cancel(reason: "write_backpressure", now: now) }
            return
        }
        peripheral.writeValue(data, for: transmit, type: type)
    }

    fileprivate func handleCentralStateUpdate(_ central: CBCentralManager) {
        guard self.central === central, enabled else { return }
        switch central.state {
        case .poweredOn:
            discover()
        case .unauthorized:
            reconnectWork?.cancel()
            reconnectWork = nil
            clearConnection()
            status = .unauthorized
        default:
            reconnectWork?.cancel()
            reconnectWork = nil
            clearConnection()
            status = .disconnected
        }
    }

    fileprivate func handleDiscover(_ central: CBCentralManager, peripheral: CBPeripheral) {
        guard self.central === central else { return }
        connect(peripheral)
    }

    fileprivate func handleConnect(_ central: CBCentralManager, peripheral: CBPeripheral) {
        guard self.central === central, self.peripheral === peripheral else { return }
        status = .connecting
        // Bound GATT initialization from the moment the link is up, not from
        // the moment we started waiting for a sleeping remote to advertise.
        armInitializationTimeout(for: peripheral)
        peripheral.discoverServices([Self.dis, Self.service])
    }

    fileprivate func handleFailToConnect(_ central: CBCentralManager, peripheral: CBPeripheral) {
        disconnected(central, peripheral, retryKnownDevice: true, isReconnecting: false)
    }

    fileprivate func handleDisconnect(_ central: CBCentralManager, peripheral: CBPeripheral, isReconnecting: Bool) {
        disconnected(central, peripheral, retryKnownDevice: true, isReconnecting: isReconnecting)
    }

    private func disconnected(_ central: CBCentralManager, _ peripheral: CBPeripheral,
                              retryKnownDevice: Bool = false, isReconnecting: Bool = false) {
        guard self.central === central, self.peripheral === peripheral else { return }
        let action = Self.disconnectRecoveryAction(
            peripheralID: peripheral.identifier,
            lastReadyPeripheral: lastReadyPeripheral,
            retryKnownDevice: retryKnownDevice,
            isReconnecting: isReconnecting
        )
        let keepSystemReconnect = action == .preserveSystemAutoReconnect
        // The disconnect path owns recovery, including when a voice session
        // was deferring a separate system-wake recovery.
        wakeRecoveryPending = false
        transmit = nil
        clearConnection(keepingSystemReconnect: keepSystemReconnect)
        status = .disconnected
        reconnectWork?.cancel()
        reconnectWork = nil
        if keepSystemReconnect {
            onLog?("G9N9N LINK phase=waiting reason=system_auto_reconnect")
            status = .searching
            return
        }
        let retryPeripheral = action == .scheduleKnownDeviceConnect ? peripheral : nil
        let retry = DispatchWorkItem { [weak self, weak central] in
            guard let self, let central, self.enabled, self.central === central else { return }
            self.reconnectWork = nil
            guard self.peripheral == nil else { return }
            if let retryPeripheral, central.state == .poweredOn {
                self.onLog?("G9N9N LINK phase=waiting reason=known_device_connect")
                self.connect(retryPeripheral, waitingForKnownDevice: true)
            } else {
                self.discover()
            }
        }
        reconnectWork = retry
        // Allow the disconnect callbacks to settle before issuing a new request.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: retry)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard self.peripheral === peripheral else { return }
        if error != nil {
            onLog?("G9N9N LINK phase=failed reason=service_discovery_failed")
            recoverFromLinkError(peripheral)
            return
        }
        guard peripheral.services?.contains(where: { $0.uuid == Self.service }) == true,
              let dis = peripheral.services?.first(where: { $0.uuid == Self.dis }) else { return }
        peripheral.discoverCharacteristics([CBUUID(string: "2A24"), CBUUID(string: "2A29"), CBUUID(string: "2A25")], for: dis)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard self.peripheral === peripheral else { return }
        if error != nil {
            onLog?("G9N9N LINK phase=failed reason=characteristic_discovery_failed")
            recoverFromLinkError(peripheral)
            return
        }
        for characteristic in service.characteristics ?? [] {
            switch characteristic.uuid {
            case CBUUID(string: "2A24"), CBUUID(string: "2A29"):
                peripheral.readValue(for: characteristic)
            case CBUUID(string: "2A25"):
                serialCharacteristic = characteristic
                peripheral.readValue(for: characteristic)
            case CBUUID(string: ATVVProtocol.transmitUUID): transmit = characteristic
            case CBUUID(string: ATVVProtocol.audioUUID):
                audio = characteristic
                peripheral.setNotifyValue(true, for: characteristic)
            case CBUUID(string: ATVVProtocol.controlUUID):
                control = characteristic
                peripheral.setNotifyValue(true, for: characteristic)
            default: break
            }
        }
        negotiate()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard self.peripheral === peripheral else { return }
        if error != nil {
            onLog?("G9N9N LINK phase=failed reason=subscription_failed")
            recoverFromLinkError(peripheral)
        } else { negotiate() }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard self.peripheral === peripheral, characteristic === transmit, error != nil else { return }
        onLog?("G9N9N WRITE phase=failed reason=transport_error")
        recoverFromLinkError(peripheral)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard self.peripheral === peripheral, error == nil, let data = characteristic.value else { return }
        switch characteristic.uuid {
        case CBUUID(string: "2A24"):
            model = String(data: data, encoding: .utf8)
            verifyIdentity()
        case CBUUID(string: "2A29"):
            manufacturer = String(data: data, encoding: .utf8)
            verifyIdentity()
        case CBUUID(string: "2A25"):
            guard (8...64).contains(data.count) else { return }
            serial = data
            publishHCIIdentity()
        case CBUUID(string: ATVVProtocol.controlUUID):
            guard admitted else { return }
            if data.first == 0x0B {
                guard voice.capabilities == nil else { return }
                guard requestedCapabilities, voice.acceptCapabilities(data) else {
                    clearConnection()
                    status = .unsupported(reason: "invalid_capabilities")
                    return
                }
                initializationTimeout?.cancel()
                initializationTimeout = nil
                lastReadyPeripheral = peripheral.identifier
                onCapabilities?([.voiceStream, .controlEdges])
                status = .connected(displayName: "G9N9N")
                hid.start()
            } else {
                voice.control(data, now: now)
                armIdleTimeout()
                if let deadline = voice.stopDeadline {
                    tail?.cancel()
                    let item = DispatchWorkItem { [weak self] in
                        guard let self else { return }
                        self.voice.drain(now: self.now)
                    }
                    tail = item
                    DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline - now), execute: item)
                } else {
                    tail?.cancel()
                    tail = nil
                }
            }
        case CBUUID(string: ATVVProtocol.audioUUID):
            guard admitted else { return }
            voice.audio(data, now: now)
            armIdleTimeout()
        default: break
        }
    }
}

/// macOS 14+ central delegate exposing ONLY the 5-argument disconnect callback.
/// CoreBluetooth caches delegate selector flags on CBCentralManager init; if the
/// legacy 3-argument disconnect selector is also present, macOS dispatches the
/// legacy callback instead of delivering `isReconnecting: true`, cancelling
/// `CBConnectPeripheralOptionEnableAutoReconnect`.
@available(macOS 14.0, *)
private final class G9N9NAutoReconnectCentralDelegate: NSObject, CBCentralManagerDelegate {
    private weak var bridge: G9N9NBluetoothBridge?

    init(bridge: G9N9NBluetoothBridge) {
        self.bridge = bridge
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        bridge?.handleCentralStateUpdate(central)
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        bridge?.handleDiscover(central, peripheral: peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        bridge?.handleConnect(central, peripheral: peripheral)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        bridge?.handleFailToConnect(central, peripheral: peripheral)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                        timestamp: CFAbsoluteTime, isReconnecting: Bool, error: Error?) {
        bridge?.handleDisconnect(central, peripheral: peripheral, isReconnecting: isReconnecting)
    }
}

/// Fallback central delegate for macOS 13 builds where AutoReconnect is unavailable.
private final class G9N9NLegacyCentralDelegate: NSObject, CBCentralManagerDelegate {
    private weak var bridge: G9N9NBluetoothBridge?

    init(bridge: G9N9NBluetoothBridge) {
        self.bridge = bridge
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        bridge?.handleCentralStateUpdate(central)
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        bridge?.handleDiscover(central, peripheral: peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        bridge?.handleConnect(central, peripheral: peripheral)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        bridge?.handleFailToConnect(central, peripheral: peripheral)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        bridge?.handleDisconnect(central, peripheral: peripheral, isReconnecting: false)
    }
}
