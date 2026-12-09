#if canImport(CoreBluetooth)
import CoreBluetooth
import Foundation

/// `A4BleTransport` on CoreBluetooth. Every CoreBluetooth object and all
/// mutable state live on one private serial queue (the central's delegate
/// queue); async callers hop onto it and park on a continuation that the
/// delegate callbacks resume, with a deadline and cancellation on each.
final class CoreBluetoothTransport: NSObject, A4BleTransport, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.abundance.devicekit.ble")
    private var central: CBCentralManager?

    private var stateWaiters: [UInt64: CheckedContinuation<Void, Error>] = [:]
    private var scanners: [UInt64: AsyncThrowingStream<A4Sighting, Error>.Continuation] = [:]
    private var lastYield: [String: (advert: A4Advert?, at: UInt64)] = [:]
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var links: [UUID: LinkState] = [:]
    /// Peripherals whose link was closed and whose disconnect CoreBluetooth
    /// has not confirmed yet, with the work waiting for that confirmation
    /// (`close()` returning, the next `.connect`). A late disconnect callback
    /// from the old link must not land on a new one: the A4 serves one link
    /// at a time and stops advertising while connected, so a lost link hides
    /// the unit until the firmware reaps it (8-13 s).
    private var disconnecting: [UUID: [() -> Void]] = [:]
    private var nextToken: UInt64 = 0
    /// How long `close()` waits for CoreBluetooth to confirm a disconnect.
    private static let disconnectWait: Double = 2

    private static var service: CBUUID { CBUUID(string: A4BleProtocol.serviceUUID) }
    private static var info: CBUUID { CBUUID(string: A4BleProtocol.infoUUID) }
    private static var command: CBUUID { CBUUID(string: A4BleProtocol.commandUUID) }

    /// Per-peripheral link state: one GATT request in flight at a time.
    private final class LinkState {
        let peripheral: CBPeripheral
        var pending: (token: UInt64, continuation: CheckedContinuation<Data, Error>)?
        var info: CBCharacteristic?
        var command: CBCharacteristic?
        /// Set by `didConnect`. A disconnect callback for a link that never
        /// connected belongs to an earlier link (CoreBluetooth reports a
        /// failed connect through `didFailToConnect`), so it is ignored.
        var connected = false
        init(peripheral: CBPeripheral) { self.peripheral = peripheral }
    }

    fileprivate enum Action: Sendable {
        case connect
        case discoverServices
        case discoverCharacteristics
        case read(A4BleCharacteristic)
        case write(A4BleCharacteristic, Data)
    }

    // MARK: - Central state

    /// Must run on `queue`. Creating the central is what prompts for
    /// Bluetooth permission, so it waits for the first scan or link.
    private func centralOnQueue() -> CBCentralManager {
        if let central { return central }
        let created = CBCentralManager(delegate: self, queue: queue, options: [
            CBCentralManagerOptionShowPowerAlertKey: true,
        ])
        central = created
        return created
    }

    private func token() -> UInt64 {
        nextToken &+= 1
        return nextToken
    }

    private static func unavailableReason(_ state: CBManagerState) -> String? {
        switch state {
        case .poweredOn, .unknown, .resetting: nil
        case .poweredOff: "Bluetooth is off."
        case .unauthorized: "Bluetooth permission was not granted to this app."
        case .unsupported: "This device has no Bluetooth LE."
        @unknown default: "Bluetooth is unavailable."
        }
    }

    /// Waits until the central is powered on.
    private func ready() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                let central = self.centralOnQueue()
                if central.state == .poweredOn {
                    continuation.resume()
                    return
                }
                if let reason = Self.unavailableReason(central.state) {
                    continuation.resume(throwing: A4BleError.bluetoothUnavailable(reason))
                    return
                }
                let token = self.token()
                self.stateWaiters[token] = continuation
                self.queue.asyncAfter(deadline: .now() + 10) {
                    self.stateWaiters.removeValue(forKey: token)?.resume(
                        throwing: A4BleError.bluetoothUnavailable("Bluetooth did not power on.")
                    )
                }
            }
        }
    }

    // MARK: - Scanning

    func scan() -> AsyncThrowingStream<A4Sighting, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(64)) { continuation in
            queue.async {
                let token = self.token()
                let central = self.centralOnQueue()
                if let reason = Self.unavailableReason(central.state) {
                    continuation.finish(throwing: A4BleError.bluetoothUnavailable(reason))
                    return
                }
                self.scanners[token] = continuation
                continuation.onTermination = { _ in
                    self.queue.async {
                        self.scanners.removeValue(forKey: token)
                        self.updateScanOnQueue()
                    }
                }
                self.updateScanOnQueue()
            }
        }
    }

    private func updateScanOnQueue() {
        guard let central, central.state == .poweredOn else { return }
        if scanners.isEmpty {
            if central.isScanning { central.stopScan() }
            lastYield.removeAll()
        } else if !central.isScanning {
            // No service filter: the advert carries none (manufacturer data
            // only), so the scan matches on that or the local name instead.
            central.scanForPeripherals(withServices: nil, options: [
                CBCentralManagerScanOptionAllowDuplicatesKey: true,
            ])
        }
    }

    // MARK: - Links

    func open(_ sighting: A4Sighting) async throws -> any A4BleLink {
        try await ready()
        let id = sighting.peripheralID
        do {
            _ = try await perform(id, .connect, timeout: 5)
            _ = try await perform(id, .discoverServices, timeout: 8)
            _ = try await perform(id, .discoverCharacteristics, timeout: 8)
        } catch {
            await disconnect(id)
            if let error = error as? A4BleError { throw error }
            throw A4BleError.link(error.localizedDescription)
        }
        return Link(transport: self, id: id)
    }

    /// Closes the link and returns once CoreBluetooth has confirmed the
    /// disconnect (or after `disconnectWait`), so the next `.connect` to the
    /// same unit never races the old link's disconnect callback.
    fileprivate func disconnect(_ id: UUID) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                guard let link = self.links.removeValue(forKey: id) else {
                    // Already closed: still wait for an outstanding disconnect.
                    if self.disconnecting[id] != nil {
                        self.disconnecting[id]?.append { continuation.resume() }
                    } else {
                        continuation.resume()
                    }
                    return
                }
                link.pending?.continuation.resume(throwing: A4BleError.link("link closed"))
                link.pending = nil
                guard let central = self.central, link.peripheral.state != .disconnected else {
                    continuation.resume()
                    return
                }
                self.disconnecting[id, default: []].append { continuation.resume() }
                central.cancelPeripheralConnection(link.peripheral)
                self.queue.asyncAfter(deadline: .now() + Self.disconnectWait) {
                    self.disconnected(id)
                }
            }
        }
    }

    /// On `queue`. The disconnect of a closed link is confirmed (or timed
    /// out): run what waited for it. False when none was outstanding.
    @discardableResult
    private func disconnected(_ id: UUID) -> Bool {
        guard let waiters = disconnecting.removeValue(forKey: id) else { return false }
        waiters.forEach { $0() }
        return true
    }

    fileprivate func maximumWriteLength(_ id: UUID) async -> Int {
        await withCheckedContinuation { (continuation: CheckedContinuation<Int, Never>) in
            queue.async {
                // Without-response length is ATT_MTU - 3. The with-response
                // figure includes CoreBluetooth's prepared (long) writes, which
                // the device does not reassemble.
                let length = self.links[id]?.peripheral.maximumWriteValueLength(for: .withoutResponse) ?? 20
                continuation.resume(returning: length)
            }
        }
    }

    /// Starts one GATT request and waits for its delegate callback.
    fileprivate func perform(_ id: UUID, _ action: Action, timeout seconds: Double) async throws -> Data {
        let box = TokenBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                queue.async {
                    let token = self.token()
                    box.value = token
                    self.start(id, action, token: token, continuation: continuation)
                    self.queue.asyncAfter(deadline: .now() + seconds) {
                        self.finish(id, token: token, .failure(A4BleError.link("\(Self.name(action)) timed out")))
                    }
                }
            }
        } onCancel: {
            queue.async {
                guard let token = box.value else { return }
                self.finish(id, token: token, .failure(CancellationError()))
            }
        }
    }

    private final class TokenBox: @unchecked Sendable {
        // Written and read only on `queue`.
        var value: UInt64?
    }

    private static func name(_ action: Action) -> String {
        switch action {
        case .connect: "connect"
        case .discoverServices: "service discovery"
        case .discoverCharacteristics: "characteristic discovery"
        case .read(.info): "Info read"
        case .read(.command): "result read"
        case .write: "command write"
        }
    }

    /// On `queue`.
    private func start(_ id: UUID, _ action: Action, token: UInt64, continuation: CheckedContinuation<Data, Error>) {
        guard let central = central else {
            continuation.resume(throwing: A4BleError.bluetoothUnavailable("Bluetooth is not ready."))
            return
        }
        if case .connect = action {
            if disconnecting[id] != nil {
                // The previous link to this unit is still going down: connect
                // once that is confirmed, so its callback cannot hit this one.
                disconnecting[id]?.append { [weak self] in
                    self?.start(id, action, token: token, continuation: continuation)
                }
                return
            }
            guard links[id] == nil else {
                continuation.resume(throwing: A4BleError.link("already connected"))
                return
            }
            guard let peripheral = peripherals[id] ?? central.retrievePeripherals(withIdentifiers: [id]).first else {
                continuation.resume(throwing: A4BleError.notFound)
                return
            }
            let link = LinkState(peripheral: peripheral)
            link.pending = (token, continuation)
            links[id] = link
            peripheral.delegate = self
            central.connect(peripheral)
            return
        }
        guard let link = links[id] else {
            continuation.resume(throwing: A4BleError.link("not connected"))
            return
        }
        guard link.pending == nil else {
            continuation.resume(throwing: A4BleError.link("another request is in flight"))
            return
        }
        let peripheral = link.peripheral
        switch action {
        case .connect:
            return
        case .discoverServices:
            link.pending = (token, continuation)
            peripheral.discoverServices([Self.service])
        case .discoverCharacteristics:
            guard let service = peripheral.services?.first(where: { $0.uuid == Self.service }) else {
                continuation.resume(throwing: A4BleError.link("the A4 service is missing"))
                return
            }
            link.pending = (token, continuation)
            peripheral.discoverCharacteristics([Self.info, Self.command], for: service)
        case .read(let which):
            guard let characteristic = which == .info ? link.info : link.command else {
                continuation.resume(throwing: A4BleError.link("characteristic missing"))
                return
            }
            link.pending = (token, continuation)
            peripheral.readValue(for: characteristic)
        case .write(let which, let value):
            guard let characteristic = which == .info ? link.info : link.command else {
                continuation.resume(throwing: A4BleError.link("characteristic missing"))
                return
            }
            link.pending = (token, continuation)
            peripheral.writeValue(value, for: characteristic, type: .withResponse)
        }
    }

    /// On `queue`. Resumes the pending request (only `token`'s, when given).
    private func finish(_ id: UUID, token: UInt64? = nil, _ result: Result<Data, Error>) {
        guard let link = links[id], let pending = link.pending else { return }
        if let token, pending.token != token { return }
        link.pending = nil
        pending.continuation.resume(with: result)
    }

    /// One open link, handed to `A4BleExchange`.
    private struct Link: A4BleLink {
        let transport: CoreBluetoothTransport
        let id: UUID

        func read(_ characteristic: A4BleCharacteristic) async throws -> Data {
            try await transport.perform(id, .read(characteristic), timeout: 8)
        }

        func write(_ characteristic: A4BleCharacteristic, _ value: Data) async throws {
            _ = try await transport.perform(id, .write(characteristic, value), timeout: 8)
        }

        func maximumWriteLength() async -> Int {
            await transport.maximumWriteLength(id)
        }

        func close() async {
            await transport.disconnect(id)
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension CoreBluetoothTransport: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            let waiters = stateWaiters
            stateWaiters.removeAll()
            waiters.values.forEach { $0.resume() }
            updateScanOnQueue()
            return
        }
        guard let reason = Self.unavailableReason(central.state) else { return }
        let error = A4BleError.bluetoothUnavailable(reason)
        let waiters = stateWaiters
        stateWaiters.removeAll()
        waiters.values.forEach { $0.resume(throwing: error) }
        let streams = scanners
        scanners.removeAll()
        streams.values.forEach { $0.finish(throwing: error) }
        for (id, link) in links {
            link.pending?.continuation.resume(throwing: error)
            link.pending = nil
            links.removeValue(forKey: id)
        }
        // Nothing will confirm those disconnects now.
        for id in Array(disconnecting.keys) { disconnected(id) }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name
        guard let sighting = A4Sighting(
            peripheralID: peripheral.identifier,
            manufacturerData: advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
            localName: name,
            rssi: RSSI.intValue
        ) else { return }
        peripherals[peripheral.identifier] = peripheral
        // A unit repeats its advert several times a second: pass on a change
        // at once, the same advert about once a second.
        let now = DispatchTime.now().uptimeNanoseconds
        if let last = lastYield[sighting.id8], last.advert == sighting.advert, now &- last.at < 1_000_000_000 {
            return
        }
        lastYield[sighting.id8] = (sighting.advert, now)
        scanners.values.forEach { $0.yield(sighting) }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        let id = peripheral.identifier
        guard let link = links[id] else {
            // No link wants this connection (closed while connecting): drop
            // it, or the A4 stays connected and invisible until it reaps us.
            central.cancelPeripheralConnection(peripheral)
            return
        }
        link.connected = true
        finish(id, .success(Data()))
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let id = peripheral.identifier
        // The cancelled connect of a closed link: confirms that close only.
        if disconnected(id) { return }
        guard let link = links[id], !link.connected else { return }
        finish(id, .failure(A4BleError.link("connect failed: \(error?.localizedDescription ?? "unknown")")))
        links.removeValue(forKey: id)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let id = peripheral.identifier
        // The confirmation `close()` waits for: the old link, not the current.
        if disconnected(id) { return }
        // A late callback for an earlier link while a new one is still
        // connecting: not this link's.
        guard let link = links[id], link.connected else { return }
        finish(id, .failure(A4BleError.link("the A4 dropped the link: \(error?.localizedDescription ?? "disconnected")")))
        links.removeValue(forKey: id)
    }
}

// MARK: - CBPeripheralDelegate

extension CoreBluetoothTransport: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            finish(peripheral.identifier, .failure(A4BleError.link("service discovery: \(error.localizedDescription)")))
        } else {
            finish(peripheral.identifier, .success(Data()))
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let id = peripheral.identifier
        if let error {
            finish(id, .failure(A4BleError.link("characteristic discovery: \(error.localizedDescription)")))
            return
        }
        guard let link = links[id] else { return }
        link.info = service.characteristics?.first { $0.uuid == Self.info }
        link.command = service.characteristics?.first { $0.uuid == Self.command }
        if link.info == nil || link.command == nil {
            finish(id, .failure(A4BleError.link("the A4 characteristics are missing")))
        } else {
            finish(id, .success(Data()))
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            finish(peripheral.identifier, .failure(A4BleError.link("read: \(error.localizedDescription)")))
        } else {
            finish(peripheral.identifier, .success(characteristic.value ?? Data()))
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            finish(peripheral.identifier, .failure(A4BleError.link("write: \(error.localizedDescription)")))
        } else {
            finish(peripheral.identifier, .success(Data()))
        }
    }
}
#endif
