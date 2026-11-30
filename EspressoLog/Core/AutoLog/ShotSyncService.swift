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
@MainActor
@Observable
final class ShotSyncService: NSObject {
    static let shared = ShotSyncService()

    static let serviceUUID = CBUUID(string: "5F0E0001-8B4C-4E1A-9D2F-3C6A7B1E2D40")
    static let shotsUUID   = CBUUID(string: "5F0E0002-8B4C-4E1A-9D2F-3C6A7B1E2D40")
    static let ackUUID     = CBUUID(string: "5F0E0003-8B4C-4E1A-9D2F-3C6A7B1E2D40")

    enum LinkState: Equatable { case off, searching, connecting, connected }

    private(set) var link: LinkState = .off
    private(set) var lastImportAt: Date?
    private(set) var lastImportCount = 0
    /// Set when shots are waiting on the device but there is no active bag to attach them to.
    private(set) var needsActiveBean = false

    @ObservationIgnored private var central: CBCentralManager?
    @ObservationIgnored private var peripheral: CBPeripheral?
    @ObservationIgnored private var shotsChar: CBCharacteristic?
    @ObservationIgnored private var ackChar: CBCharacteristic?
    @ObservationIgnored private var container: ModelContainer?
    @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    private static let restoreID = "com.example.EspressoLog.strumento"
    private static let knownDeviceKey = "strumento.peripheralID"
    private static let logger = Logger(subsystem: "EspressoLog", category: "ShotSync")

    /// Call once at launch (also on background relaunches, so state restoration can hand back the link).
    func start(container: ModelContainer) {
        guard central == nil else { return }
        self.container = container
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
            peripheral.readValue(for: shotsChar)
        } else {
            connectIfNeeded()
        }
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

    // MARK: Import + acknowledge

    private func handle(payload data: Data, from device: CBPeripheral) {
        guard let payload = try? JSONDecoder().decode(ShotQueuePayload.self, from: data) else {
            // A notification can be cut to the link MTU — fetch the full value instead.
            if let shotsChar { device.readValue(for: shotsChar) }
            return
        }
        guard !payload.shots.isEmpty, let context = container?.mainContext else {
            endBackgroundTask()
            return
        }
        beginBackgroundTask()
        do {
            switch try AutoShotImporter.importShots(payload.shots, into: context) {
            case .noActiveBean:
                needsActiveBean = true
                Self.logger.notice("\(payload.shots.count) shots waiting, but no active bag")
                endBackgroundTask()
            case let .imported(count, ackUpTo):
                needsActiveBean = false
                if count > 0 {
                    lastImportAt = .now
                    lastImportCount = count
                    Self.logger.info("Imported \(count) auto-logged shots")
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
        endBackgroundTask()
        connect(peripheral)          // pending: completes when the display is back
    }
}

// MARK: - CBPeripheralDelegate

extension ShotSyncService: @preconcurrency CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else { return }
        peripheral.discoverCharacteristics([Self.shotsUUID, Self.ackUUID], for: service)
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        for characteristic in service.characteristics ?? [] {
            switch characteristic.uuid {
            case Self.shotsUUID: shotsChar = characteristic
            case Self.ackUUID:   ackChar = characteristic
            default: break
            }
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
        guard characteristic.uuid == Self.shotsUUID, error == nil, let data = characteristic.value else { return }
        handle(payload: data, from: peripheral)
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        // Acknowledged: read again — more may be queued than fit in one read.
        if characteristic.uuid == Self.ackUUID, let shotsChar {
            peripheral.readValue(for: shotsChar)
        }
    }
}
