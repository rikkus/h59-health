import CoreBluetooth
import Foundation
import BandCore

struct BandPeer: Identifiable, Codable, Equatable {
    let id: UUID
    let name: String
}

struct BandInfo: Codable, Equatable {
    let hardware: String
    let firmware: String
    let systemID: Data?
}

enum LinkIssue: String, Error {
    case bluetoothUnavailable, disconnected, timeout, missingService, wrongBand, busy, flowControl
}

@MainActor
protocol BandTransport {
    func connect(_ peer: BandPeer) async throws -> BandInfo
    func uart(_ opcode: UInt8, _ body: [UInt8]) async throws -> [UInt8]
    func indexed(_ opcode: UInt8, _ body: [UInt8]) async throws -> IndexedHistory
    func detail(_ opcode: UInt8, _ body: [UInt8], response: UInt8) async throws -> [DetailFrame]
    func measure(_ subtype: UInt8) async throws -> [UInt8]
    func abort()
}

@MainActor
final class BluetoothBand: NSObject, ObservableObject, BandTransport, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    private static let commandService = CBUUID(string: "6E40FFF0-B5A3-F393-E0A9-E50E24DCCA9E")
    private static let detailService = CBUUID(string: "DE5BF728-D711-4E47-AF26-65E3012A5DC7")
    private static let uartWrite = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
    private static let uartNotify = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")
    private static let detailWrite = CBUUID(string: "DE5BF72A-D711-4E47-AF26-65E3012A5DC7")
    private static let detailNotify = CBUUID(string: "DE5BF729-D711-4E47-AF26-65E3012A5DC7")
    private static let infoService = CBUUID(string: "180A")
    private static let hardware = CBUUID(string: "2A27")
    private static let firmware = CBUUID(string: "2A26")
    private static let system = CBUUID(string: "2A23")

    @Published private(set) var discovered: [BandPeer] = []
    @Published private(set) var state = "Starting Bluetooth"
    var restored: (() -> Void)?
    private var central: CBCentralManager!
    private var accessories: [UUID: CBPeripheral] = [:]
    private var peripheral: CBPeripheral?
    private var characteristics: [CBUUID: CBCharacteristic] = [:]
    private var deviceValues: [CBUUID: Data] = [:]
    private var ready = false
    private var scanRequested = false
    private var registeredConnection: UUID?
    private var generation = 0
    private var setupError: LinkIssue?
    private var setupServices: Set<CBUUID> = []
    private var infoPending: Set<CBUUID> = []
    private var receive: (([UInt8], Bool) -> Void)?

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main,
                                   options: [CBCentralManagerOptionRestoreIdentifierKey: "local.h59health.ios.central"])
    }

    func scan() {
        scanRequested = true
        if central.state == .poweredOn {
            central.scanForPeripherals(withServices: nil)
            state = "Looking for H59 Max"
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            state = "Bluetooth available"
            if scanRequested { scan() }
        case .unauthorized: state = "Bluetooth permission required"
        case .poweredOff: state = "Turn on Bluetooth"
        default: state = "Bluetooth unavailable"
        }
        if central.state != .poweredOn { clearConnection() }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        for p in dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? [] {
            accessories[p.identifier] = p
            p.delegate = self
        }
        restored?()
    }

    func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? p.name,
              name.uppercased().hasPrefix("H59MAX") else { return }
        accessories[p.identifier] = p
        if !discovered.contains(where: { $0.id == p.identifier }) { discovered.append(.init(id: p.identifier, name: name)) }
    }

    func connect(_ peer: BandPeer) async throws -> BandInfo {
        try await wait(seconds: 4) {
            if [.unauthorized, .unsupported, .poweredOff].contains(self.central.state) { throw LinkIssue.bluetoothUnavailable }
            return self.central.state == .poweredOn
        }
        if peripheral?.identifier == peer.id, ready { return try identity() }
        let p = accessories[peer.id] ?? central.retrievePeripherals(withIdentifiers: [peer.id]).first
        guard let p else { throw LinkIssue.disconnected }
        if let old = peripheral, old !== p { abort() }
        try await wait(seconds: 4) { p.state != .disconnecting }
        peripheral = p
        central.stopScan()
        scanRequested = false
        if p.state == .connected { discover(p) }
        else if p.state != .connecting { central.connect(p) }
        state = "Connecting"
        do {
            try await wait(seconds: 9) {
                if let error = self.setupError { throw error }
                guard self.peripheral === p else { throw LinkIssue.disconnected }
                return self.ready
            }
            return try identity()
        } catch {
            if error as? LinkIssue == .timeout, p.state == .connecting {
                registeredConnection = p.identifier
                state = "Waiting for band"
            } else { abort() }
            throw error
        }
    }

    private func identity() throws -> BandInfo {
        func string(_ uuid: CBUUID) -> String {
            String(decoding: deviceValues[uuid] ?? Data(), as: UTF8.self).trimmingCharacters(in: .controlCharacters)
        }
        let hardware = string(Self.hardware)
        let firmware = string(Self.firmware)
        guard !hardware.isEmpty, !firmware.isEmpty else { throw LinkIssue.wrongBand }
        return BandInfo(hardware: hardware, firmware: firmware, systemID: deviceValues[Self.system])
    }

    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        guard peripheral === p else { return }
        discover(p)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        guard peripheral === p else { return }
        clearConnection()
        state = "Band disconnected"
        if central.state == .poweredOn {
            peripheral = p
            registeredConnection = p.identifier
            central.connect(p)
        }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        guard peripheral === p else { return }
        clearConnection()
        state = "Connection failed"
    }

    private func discover(_ p: CBPeripheral) {
        characteristics = [:]
        deviceValues = [:]
        ready = false
        setupError = nil
        setupServices = []
        infoPending = []
        p.delegate = self
        p.discoverServices([Self.commandService, Self.detailService, Self.infoService])
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === p else { return }
        let services = p.services ?? []
        setupServices = Set(services.map(\.uuid))
        guard error == nil, setupServices.contains(Self.commandService), setupServices.contains(Self.infoService) else {
            setupError = .missingService
            return
        }
        for service in services {
            let ids: [CBUUID]
            switch service.uuid {
            case Self.commandService: ids = [Self.uartWrite, Self.uartNotify]
            case Self.detailService: ids = [Self.detailWrite, Self.detailNotify]
            case Self.infoService: ids = [Self.hardware, Self.firmware, Self.system]
            default: setupServices.remove(service.uuid); continue
            }
            p.discoverCharacteristics(ids, for: service)
        }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral === p else { return }
        let values = service.characteristics ?? []
        setupServices.remove(service.uuid)
        if error != nil && service.uuid != Self.detailService { setupError = .missingService }
        for c in values { characteristics[c.uuid] = c }
        for c in values {
            switch c.uuid {
            case Self.uartNotify, Self.detailNotify: p.setNotifyValue(true, for: c)
            case Self.hardware, Self.firmware, Self.system:
                infoPending.insert(c.uuid)
                p.readValue(for: c)
            default: break
            }
        }
        checkReady()
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        guard peripheral === p else { return }
        if error != nil || !c.isNotifying {
            if c.uuid == Self.uartNotify { setupError = .missingService }
            characteristics.removeValue(forKey: c.uuid)
        }
        checkReady()
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        guard peripheral === p else { return }
        if infoPending.remove(c.uuid) != nil {
            if error == nil { deviceValues[c.uuid] = c.value }
            checkReady()
        } else if error == nil, let data = c.value, c.uuid == Self.uartNotify || c.uuid == Self.detailNotify {
            receive?(Array(data), c.uuid == Self.detailNotify)
        }
    }

    private func checkReady() {
        guard setupServices.isEmpty, infoPending.isEmpty else { return }
        guard characteristics[Self.uartWrite] != nil, let uart = characteristics[Self.uartNotify] else {
            setupError = .missingService
            return
        }
        guard uart.isNotifying, characteristics[Self.detailNotify]?.isNotifying != false else { return }
        ready = true
        state = "Band connected"
        if registeredConnection != nil {
            registeredConnection = nil
            restored?()
        }
    }

    func abort() {
        if let peripheral { central.cancelPeripheralConnection(peripheral) }
        clearConnection()
    }

    private func clearConnection() {
        ready = false
        peripheral = nil
        setupError = nil
        registeredConnection = nil
        generation += 1
        receive = nil
    }

    private func wait(seconds: Double, until condition: () throws -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        while true {
            try Task.checkCancellation()
            if try condition() { return }
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw LinkIssue.timeout }
            try await Task.sleep(for: .milliseconds(40))
        }
    }

    private func send(_ bytes: [UInt8], detail: Bool) async throws {
        guard ready, let p = peripheral,
              let c = characteristics[detail ? Self.detailWrite : Self.uartWrite],
              c.properties.contains(.writeWithoutResponse) else { throw BandError.unsupported }
        guard p.maximumWriteValueLength(for: .withoutResponse) >= bytes.count else { throw LinkIssue.flowControl }
        try await wait(seconds: 2) {
            guard self.peripheral === p else { throw LinkIssue.disconnected }
            return p.canSendWriteWithoutResponse
        }
        p.writeValue(Data(bytes), for: c, type: .withoutResponse)
    }

    private func request<T>(_ bytes: [UInt8], detail: Bool = false, seconds: Double = 5,
                            stop: [UInt8]? = nil, decode: @escaping ([UInt8]) throws -> T?) async throws -> T {
        guard receive == nil else { throw LinkIssue.busy }
        let session = generation
        var result: Result<T, Error>?
        receive = { frame, isDetail in
            guard detail == isDetail, result == nil else { return }
            do {
                if let value = try decode(frame) { result = .success(value) }
            } catch { result = .failure(error) }
        }
        defer { if generation == session { receive = nil } }
        func stopMeasurement() {
            if let stop, let p = peripheral, let c = characteristics[Self.uartWrite],
               generation == session, p.canSendWriteWithoutResponse {
                p.writeValue(Data(stop), for: c, type: .withoutResponse)
            }
        }
        do {
            try await send(bytes, detail: detail)
            try await wait(seconds: seconds) {
                guard self.generation == session else { throw LinkIssue.disconnected }
                return result != nil
            }
            stopMeasurement()
            return try result!.get()
        } catch {
            stopMeasurement()
            if generation == session && (error as? BandError) != .unsupported { abort() }
            throw error
        }
    }

    func uart(_ opcode: UInt8, _ body: [UInt8]) async throws -> [UInt8] {
        try await request(Wire.uart(opcode, body)) { frame in
            guard frame.first == opcode else { return nil }
            try Wire.validate(frame, opcode)
            return frame
        }
    }

    func indexed(_ opcode: UInt8, _ body: [UInt8]) async throws -> IndexedHistory {
        var history = IndexedHistory(opcode)
        return try await request(Wire.uart(opcode, body), seconds: 7) { frame in
            guard frame.first == opcode else { return nil }
            return try history.push(frame) ? history : nil
        }
    }

    func detail(_ opcode: UInt8, _ body: [UInt8], response: UInt8) async throws -> [DetailFrame] {
        var framer = DetailFramer()
        var frames: [DetailFrame] = []
        var completedAt: Double?
        if opcode != 0x27 {
            return try await request(Wire.detail(opcode, body), detail: true) { bytes in
                let frame = framer.append(bytes).first(where: { $0.type == response })
                guard framer.corruptFrames == 0 else { throw BandError.corrupt }
                return frame.map { [$0] }
            }
        }
        // Naps may arrive in their own notification just after the main sleep reply.
        guard receive == nil else { throw LinkIssue.busy }
        let session = generation
        receive = { bytes, detail in
            guard detail else { return }
            let incoming = framer.append(bytes).filter { $0.type == response || $0.type == 0x3E }
            frames += incoming
            if frames.contains(where: { $0.type == response }), !incoming.isEmpty {
                completedAt = ProcessInfo.processInfo.systemUptime
            }
        }
        defer { if session == generation { receive = nil } }
        do {
            try await send(Wire.detail(opcode, body), detail: true)
            try await wait(seconds: 7) {
                guard self.generation == session else { throw LinkIssue.disconnected }
                guard framer.corruptFrames == 0 else { throw BandError.corrupt }
                return completedAt.map { ProcessInfo.processInfo.systemUptime - $0 > 0.6 } ?? false
            }
            return frames
        } catch {
            if session == generation && (error as? BandError) != .unsupported { abort() }
            throw error
        }
    }

    func measure(_ subtype: UInt8) async throws -> [UInt8] {
        try await request(Wire.uart(0x69, [subtype, 1]), seconds: 35,
                          stop: Wire.uart(0x6A, [subtype, 0, 0])) { frame in
            guard frame.count > 1, frame[0] == 0x69, frame[1] == subtype else { return nil }
            try Wire.validate(frame, 0x69)
            guard frame[2] == 0 else { throw BandError.deviceRejected }
            if subtype == 2 {
                return frame[4] > frame[5] && frame[5] > 0 && frame[4] < 255 ? frame : nil
            }
            return (1...100).contains(frame[3]) ? frame : nil
        }
    }
}
