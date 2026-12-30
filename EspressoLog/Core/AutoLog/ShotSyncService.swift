@preconcurrency import CoreBluetooth
import Foundation
import Observation
import OSLog
import SwiftData
import UIKit

/// Keeps a Bluetooth link to the Strumento display (M5Stack Core2 next to the machine) and imports
/// every finished shot it reports as an auto-logged `ShotLog`.
///
/// Background behaviour: a pending `connect` never times out, so iOS reconnects as soon as the
/// display is on and in range — even while Dial-In is suspended — and the device's notify wakes
/// the app to import. With the `bluetooth-central` background mode and state restoration, iOS may
/// also relaunch the app in the background for this. (It won't after the user swipes it away in
/// the app switcher; the next launch picks the queue up instead — shots wait on the device.)
///
/// Per batch: read the queue → fetch the curve of each new shot that has one → import → acknowledge
/// (which lets the device delete the shots and their curves) → read again.
/// The target yield set while tasting is written to the device whenever it connects. So is the grind
/// the next shot would copy (and again after every save), which the display offers quick picks around,
/// and the open bags. A bag picked on the display becomes the active bag here.
@MainActor
@Observable
final class ShotSyncService: NSObject {
    static let shared = ShotSyncService()

    static let serviceUUID = CBUUID(string: "5F0E0001-8B4C-4E1A-9D2F-3C6A7B1E2D40")
    static let shotsUUID   = CBUUID(string: "5F0E0002-8B4C-4E1A-9D2F-3C6A7B1E2D40")
    static let ackUUID     = CBUUID(string: "5F0E0003-8B4C-4E1A-9D2F-3C6A7B1E2D40")
    static let targetUUID  = CBUUID(string: "5F0E0004-8B4C-4E1A-9D2F-3C6A7B1E2D40")
    static let curveUUID   = CBUUID(string: "5F0E0005-8B4C-4E1A-9D2F-3C6A7B1E2D40")
    static let grindUUID   = CBUUID(string: "5F0E0006-8B4C-4E1A-9D2F-3C6A7B1E2D40")
    static let bagsUUID    = CBUUID(string: "5F0E0007-8B4C-4E1A-9D2F-3C6A7B1E2D40")
    /// The device's curve read size; a shorter read is the last chunk.
    static let curveChunk  = 480

    enum LinkState: Equatable { case off, searching, connecting, connected }

    private(set) var link: LinkState = .off
    private(set) var lastImportAt: Date?
    private(set) var lastImportCount = 0
    /// Set when shots are waiting on the device but there is no active bag to attach them to.
    private(set) var needsActiveBean = false
    /// Target yield (g) for the next espresso, set while tasting. The Strumento buzzes just before
    /// the cup reaches it. `nil` = never set.
    private(set) var target: Double? = UserDefaults.standard.object(forKey: ShotSyncService.targetKey) as? Double

    @ObservationIgnored private var central: CBCentralManager?
    @ObservationIgnored private var peripheral: CBPeripheral?
    @ObservationIgnored private var shotsChar: CBCharacteristic?
    @ObservationIgnored private var ackChar: CBCharacteristic?
    @ObservationIgnored private var targetChar: CBCharacteristic?
    @ObservationIgnored private var curveChar: CBCharacteristic?
    @ObservationIgnored private var grindChar: CBCharacteristic?
    @ObservationIgnored private var bagsChar: CBCharacteristic?
    /// Last grind base written on this connection, so saves that don't change it send nothing.
    @ObservationIgnored private var sentGrind: Double?
    /// Likewise for the open bags.
    @ObservationIgnored private var sentBags: String?
    /// Bag picked on the display, waiting for the shots queued before the pick to be imported:
    /// those belong to the bag that is still active.
    @ObservationIgnored private var pickedBag: UInt32?
    @ObservationIgnored private var queueDrained = false
    @ObservationIgnored private var saveObserver: NSObjectProtocol?
    @ObservationIgnored private var container: ModelContainer?
    @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var fetch: CurveFetch?

    /// Curves being read for one batch of shots, one chunk at a time.
    private struct CurveFetch {
        var shots: [IncomingShot]
        var queue: [UInt32]
        var offset = 0
        var buffer = Data()
        var curves: [UInt32: Data] = [:]
    }

    private static let restoreID = "com.example.EspressoLog.strumento"
    private static let knownDeviceKey = "strumento.peripheralID"
    private static let targetKey = "strumento.targetYield"
    private static let logger = Logger(subsystem: "EspressoLog", category: "ShotSync")

    /// Call once at launch (also on background relaunches, so state restoration can hand back the link).
    func start(container: ModelContainer) {
        guard central == nil else { return }
        self.container = container
        // Any save can change the grind the next shot would copy (a new shot, an edit, another
        // active bag, brews moved): keep the display's quick picks centred on it.
        saveObserver = NotificationCenter.default.addObserver(
            forName: ModelContext.didSave, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.sendBags()
                self?.sendGrindBase()
            }
        }
        central = CBCentralManager(
            delegate: self,
            queue: .main,
            options: [CBCentralManagerOptionRestoreIdentifierKey: Self.restoreID]
        )
    }

    /// App came to the foreground: make sure we're linked and pick up anything queued.
    func refresh() {
        guard let central, central.state == .poweredOn else { return }
        if let peripheral, peripheral.state == .connected, let shotsChar {
            if fetch == nil { peripheral.readValue(for: shotsChar) }
        } else {
            connectIfNeeded()
        }
    }

    /// Next espresso's target yield. Saved here and sent to the display now if it's connected,
    /// otherwise the next time it is.
    func setTarget(_ grams: Double) {
        let value = (grams * 10).rounded() / 10
        target = value
        UserDefaults.standard.set(value, forKey: Self.targetKey)
        sendTarget()
    }

    private func sendTarget() {
        guard let target, let peripheral, peripheral.state == .connected, let targetChar else { return }
        let text = String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), target)
        peripheral.writeValue(Data(text.utf8), for: targetChar, type: .withResponse)
    }

    private func sendGrindBase() {
        guard let peripheral, peripheral.state == .connected, let grindChar,
              let context = container?.mainContext,
              let grind = AutoShotImporter.nextGrindBase(in: context) else { return }
        let value = (grind * 10).rounded() / 10
        guard value != sentGrind else { return }
        sentGrind = value
        let text = String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), value)
        peripheral.writeValue(Data(text.utf8), for: grindChar, type: .withResponse)
    }

    private func sendBags() {
        guard let peripheral, peripheral.state == .connected, let bagsChar,
              let context = container?.mainContext else { return }
        let text = DisplayBags.payload(in: context)
        guard text != sentBags else { return }
        sentBags = text
        peripheral.writeValue(Data(text.utf8), for: bagsChar, type: .withResponse)
    }

    /// Makes the bag picked on the display active, then sends the bags back: that confirms the pick.
    /// Returns whether there was one.
    @discardableResult
    private func applyPickedBag() -> Bool {
        guard let key = pickedBag, let context = container?.mainContext else { return false }
        pickedBag = nil
        sentBags = nil               // send both again even if unchanged
        sentGrind = nil
        do {
            try DisplayBags.activate(key: key, in: context)
        } catch {
            Self.logger.error("Switching bag failed: \(error.localizedDescription, privacy: .public)")
        }
        sendBags()
        sendGrindBase()
        return true
    }

    // MARK: Link management

    private func connectIfNeeded() {
        guard let central, central.state == .poweredOn else { return }
        if let peripheral, peripheral.state == .connected || peripheral.state == .connecting { return }

        if let peripheral {
            connect(peripheral)
        } else if let known = UserDefaults.standard.string(forKey: Self.knownDeviceKey)
                    .flatMap(UUID.init(uuidString:)),
                  let device = central.retrievePeripherals(withIdentifiers: [known]).first {
            connect(device)
        } else if let device = central.retrieveConnectedPeripherals(withServices: [Self.serviceUUID]).first {
            connect(device)
        } else if !central.isScanning {
            link = .searching
            central.scanForPeripherals(withServices: [Self.serviceUUID])
        }
    }

    private func connect(_ device: CBPeripheral) {
        peripheral = device
        device.delegate = self
        link = .connecting
        // No timeout: iOS keeps this pending and completes it whenever the display shows up.
        central?.connect(device)
    }

    // MARK: Queue → curves → import → acknowledge

    private func handle(payload data: Data, from device: CBPeripheral) {
        guard fetch == nil else { return }   // mid-batch; the read after the ack catches up
        guard let payload = try? JSONDecoder().decode(ShotQueuePayload.self, from: data) else {
            // A notification can be cut to the link MTU — fetch the full value instead.
            if let shotsChar { device.readValue(for: shotsChar) }
            return
        }
        queueDrained = payload.shots.isEmpty
        guard !payload.shots.isEmpty, let context = container?.mainContext else {
            applyPickedBag()
            endBackgroundTask()
            return
        }
        beginBackgroundTask()
        let wanted = curveChar == nil ? [] : payload.shots
            .filter { $0.hasCurve && !((try? AutoShotImporter.isImported($0, in: context)) ?? true) }
            .map(\.id)
        if wanted.isEmpty {
            importBatch(payload.shots, curves: [:], from: device)
        } else {
            fetch = CurveFetch(shots: payload.shots, queue: wanted)
            requestCurveChunk(from: device)
        }
    }

    private func requestCurveChunk(from device: CBPeripheral) {
        guard let fetch, let id = fetch.queue.first, let curveChar else { return finishCurves(device) }
        device.writeValue(Data("\(id):\(fetch.offset)".utf8), for: curveChar, type: .withResponse)
    }

    private func receivedCurveChunk(_ chunk: Data?, from device: CBPeripheral) {
        guard var current = fetch, let id = current.queue.first else { return }
        if let chunk {
            current.buffer.append(chunk)
            if chunk.count >= Self.curveChunk {
                current.offset += chunk.count
                fetch = current
                return requestCurveChunk(from: device)
            }
            if !current.buffer.isEmpty { current.curves[id] = current.buffer }
        }
        // done with this shot (or it failed): next one
        current.queue.removeFirst()
        current.offset = 0
        current.buffer = Data()
        fetch = current
        requestCurveChunk(from: device)
    }

    private func finishCurves(_ device: CBPeripheral) {
        guard let done = fetch else { return }
        fetch = nil
        importBatch(done.shots, curves: done.curves, from: device)
    }

    private func importBatch(_ shots: [IncomingShot], curves: [UInt32: Data], from device: CBPeripheral) {
        guard let context = container?.mainContext else { return endBackgroundTask() }
        do {
            switch try AutoShotImporter.importShots(shots, curves: curves, into: context) {
            case .noActiveBean:
                if applyPickedBag(), let shotsChar, AutoShotImporter.activeBean(in: context) != nil {
                    device.readValue(for: shotsChar)     // the pick gave us an active bag: try again
                    return
                }
                needsActiveBean = true
                Self.logger.notice("\(shots.count) shots waiting, but no active bag")
                endBackgroundTask()
            case let .imported(count, ackUpTo):
                needsActiveBean = false
                if count > 0 {
                    lastImportAt = .now
                    lastImportCount = count
                    Self.logger.info("Imported \(count) auto-logged shots (\(curves.count) curves)")
                }
                if let ackUpTo, let ackChar {
                    device.writeValue(Data(String(ackUpTo).utf8), for: ackChar, type: .withResponse)
                } else {
                    endBackgroundTask()
                }
            }
        } catch {
            Self.logger.error("Auto-log import failed: \(error.localizedDescription, privacy: .public)")
            endBackgroundTask()
        }
    }

    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Import shots") { [weak self] in
            self?.endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}

// MARK: - CBCentralManagerDelegate (callbacks arrive on the main queue)

extension ShotSyncService: @preconcurrency CBCentralManagerDelegate {
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        if let restored = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?.first {
            peripheral = restored
            restored.delegate = self
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            if let peripheral, peripheral.state == .connected {
                link = .connected
                peripheral.discoverServices([Self.serviceUUID])   // re-attach after restoration
            } else {
                connectIfNeeded()
            }
        } else {
            link = .off
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        central.stopScan()
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: Self.knownDeviceKey)
        connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        link = .connected
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: Self.knownDeviceKey)
        peripheral.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        connect(peripheral)
    }

    func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        shotsChar = nil
        ackChar = nil
        targetChar = nil
        curveChar = nil
        grindChar = nil
        bagsChar = nil
        sentGrind = nil
        sentBags = nil
        pickedBag = nil              // still on the device: read again on the next connect
        queueDrained = false
        fetch = nil                  // nothing was acknowledged: the batch is read again later
        endBackgroundTask()
        connect(peripheral)          // pending: completes when the display is back
    }
}

// MARK: - CBPeripheralDelegate

extension ShotSyncService: @preconcurrency CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else { return }
        peripheral.discoverCharacteristics(
            [Self.shotsUUID, Self.ackUUID, Self.targetUUID, Self.curveUUID, Self.grindUUID, Self.bagsUUID],
            for: service)
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        for characteristic in service.characteristics ?? [] {
            switch characteristic.uuid {
            case Self.shotsUUID:  shotsChar = characteristic
            case Self.ackUUID:    ackChar = characteristic
            case Self.targetUUID: targetChar = characteristic   // newer firmware only
            case Self.curveUUID:  curveChar = characteristic    // newer firmware only
            case Self.grindUUID:  grindChar = characteristic    // newer firmware only
            case Self.bagsUUID:   bagsChar = characteristic     // newer firmware only
            default: break
            }
        }
        sendTarget()
        sendBags()
        sendGrindBase()
        if let bagsChar {
            peripheral.setNotifyValue(true, for: bagsChar)    // a bag picked on the display
            peripheral.readValue(for: bagsChar)               // … or while we were away
        }
        guard let shotsChar else { return }
        peripheral.setNotifyValue(true, for: shotsChar)   // wakes us for each new shot
        peripheral.readValue(for: shotsChar)              // anything queued while we were away
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        switch characteristic.uuid {
        case Self.shotsUUID:
            guard error == nil, let data = characteristic.value else { return }
            handle(payload: data, from: peripheral)
        case Self.bagsUUID:
            guard error == nil, let data = characteristic.value,
                  let key = UInt32(String(decoding: data, as: UTF8.self)), key != 0 else { return }
            pickedBag = key
            if queueDrained { applyPickedBag() }
        case Self.curveUUID:
            receivedCurveChunk(error == nil ? (characteristic.value ?? Data()) : nil, from: peripheral)
        default:
            break
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        switch characteristic.uuid {
        case Self.ackUUID:
            // Acknowledged: read again — more may be queued than fit in one read.
            if let shotsChar { peripheral.readValue(for: shotsChar) }
        case Self.curveUUID:
            if error == nil, let curveChar {
                peripheral.readValue(for: curveChar)
            } else {
                receivedCurveChunk(nil, from: peripheral)
            }
        default:
            break
        }
    }
}
