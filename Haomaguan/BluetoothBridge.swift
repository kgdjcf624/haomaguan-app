import CoreBluetooth
import UIKit
import WebKit

/// CoreBluetooth 桥：把网页的 Web Bluetooth 子集调用转成原生蓝牙操作。
/// JS 侧见 Resources/polyfill.js，协议为 message id 配对 Promise。
final class BluetoothBridge: NSObject {
    /// 由 WebViewController 注入，用于弹窗选设备和回传 JS 结果。
    var presenterProvider: (() -> UIViewController?)?
    weak var webView: WKWebView?

    private var central: CBCentralManager!
    private var knownPeripherals: [UUID: CBPeripheral] = [:]
    private var discovered: [UUID: DiscoveredDevice] = [:]

    private struct DiscoveredDevice {
        var peripheral: CBPeripheral
        var name: String
        var rssi: Int
        var advertisedServices: [String]
    }

    private struct PickerRequest {
        var acceptAllDevices: Bool
        var filters: [[String: Any]]
        var completion: (Result<[String: Any], Error>) -> Void
    }

    private var pickerRequest: PickerRequest?
    private var picker: DevicePickerViewController?
    private var stateWaiters: [(Result<Void, Error>) -> Void] = []

    private var connectCompletion: ((Result<[String: Any], Error>) -> Void)?
    private var connectingPeripheral: CBPeripheral?
    private var servicesPendingDiscovery = 0
    private var connectTimeout: DispatchWorkItem?

    private struct PendingWrite {
        var peripheral: CBPeripheral
        var characteristic: CBCharacteristic
        var data: Data
        var withoutResponse: Bool
        var completion: (Result<Void, Error>) -> Void
    }
    private var writeQueue: [PendingWrite] = []
    private var writeInFlight: PendingWrite?

    private var notifyCompletions: [String: (Result<Void, Error>) -> Void] = [:]

    private static let savedDeviceIdsKey = "haomaguan.savedBluetoothDeviceIds"

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    // MARK: - JS 消息入口

    func handle(message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let id = body["id"] as? String,
              let method = body["method"] as? String else { return }
        let params = body["params"] as? [String: Any] ?? [:]

        func succeed(_ value: Any?) {
            var payload: [String: Any] = ["ok": true]
            payload["value"] = value ?? NSNull()
            self.evaluate(function: "__haomaguanBluetoothResolve", arguments: [id, self.jsonString(payload)])
        }
        func fail(_ error: Error) {
            let payload: [String: Any] = ["ok": false, "error": error.localizedDescription]
            self.evaluate(function: "__haomaguanBluetoothResolve", arguments: [id, self.jsonString(payload)])
        }

        switch method {
        case "requestDevice":
            requestDevice(params: params) { result in
                switch result {
                case .success(let value): succeed(value)
                case .failure(let error): fail(error)
                }
            }
        case "getDevices":
            succeed(savedDevices())
        case "connect":
            guard let deviceId = params["deviceId"] as? String else {
                fail(BridgeError.message("缺少 deviceId")); return
            }
            connect(deviceId: deviceId) { result in
                switch result {
                case .success(let value): succeed(value)
                case .failure(let error): fail(error)
                }
            }
        case "disconnect":
            guard let deviceId = params["deviceId"] as? String else {
                fail(BridgeError.message("缺少 deviceId")); return
            }
            disconnect(deviceId: deviceId)
            succeed(nil)
        case "write":
            guard let deviceId = params["deviceId"] as? String,
                  let serviceUuid = params["serviceUuid"] as? String,
                  let characteristicUuid = params["characteristicUuid"] as? String,
                  let base64 = params["valueBase64"] as? String,
                  let data = Data(base64Encoded: base64) else {
                fail(BridgeError.message("写入参数不完整")); return
            }
            let withoutResponse = params["withoutResponse"] as? Bool ?? false
            write(deviceId: deviceId, serviceUuid: serviceUuid,
                  characteristicUuid: characteristicUuid, data: data,
                  withoutResponse: withoutResponse) { result in
                switch result {
                case .success: succeed(nil)
                case .failure(let error): fail(error)
                }
            }
        case "startNotifications", "stopNotifications":
            guard let deviceId = params["deviceId"] as? String,
                  let serviceUuid = params["serviceUuid"] as? String,
                  let characteristicUuid = params["characteristicUuid"] as? String else {
                fail(BridgeError.message("通知参数不完整")); return
            }
            setNotify(deviceId: deviceId, serviceUuid: serviceUuid,
                      characteristicUuid: characteristicUuid,
                      enabled: method == "startNotifications") { result in
                switch result {
                case .success: succeed(nil)
                case .failure(let error): fail(error)
                }
            }
        default:
            fail(BridgeError.message("不支持的蓝牙方法：\(method)"))
        }
    }

    // MARK: - 选设备

    private func requestDevice(params: [String: Any],
                               completion: @escaping (Result<[String: Any], Error>) -> Void) {
        guard pickerRequest == nil else {
            completion(.failure(BridgeError.message("正在选择蓝牙设备，请先完成或取消")))
            return
        }
        let acceptAll = params["acceptAllDevices"] as? Bool ?? false
        let filters = params["filters"] as? [[String: Any]] ?? []
        waitForPoweredOn { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success:
                self.pickerRequest = PickerRequest(acceptAllDevices: acceptAll,
                                                   filters: filters,
                                                   completion: completion)
                self.discovered.removeAll()
                let picker = DevicePickerViewController()
                picker.onSelect = { [weak self] deviceId in self?.pickerSelected(deviceId: deviceId) }
                picker.onCancel = { [weak self] in self?.pickerCancelled() }
                self.picker = picker
                let nav = UINavigationController(rootViewController: picker)
                nav.modalPresentationStyle = .pageSheet
                if let sheet = nav.sheetPresentationController {
                    sheet.detents = [.medium(), .large()]
                }
                guard let presenter = self.presenterProvider?() else {
                    self.pickerRequest = nil
                    self.picker = nil
                    completion(.failure(BridgeError.message("无法打开设备选择窗口")))
                    return
                }
                nav.presentationController?.delegate = self
                presenter.present(nav, animated: true)
                // 不按服务过滤扫描（否则拿不到设备名），在代码里按 filters 过滤。
                self.central.scanForPeripherals(withServices: nil,
                                                options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
            }
        }
    }

    private func pickerSelected(deviceId: UUID) {
        guard let request = pickerRequest,
              let found = discovered[deviceId] else { return }
        central.stopScan()
        pickerRequest = nil
        picker?.dismiss(animated: true)
        picker = nil
        knownPeripherals[deviceId] = found.peripheral
        found.peripheral.delegate = self
        saveDeviceId(deviceId)
        request.completion(.success(["id": deviceId.uuidString, "name": found.name]))
    }

    private func pickerCancelled() {
        guard let request = pickerRequest else { return }
        central.stopScan()
        pickerRequest = nil
        picker = nil
        request.completion(.failure(BridgeError.message("用户取消选择蓝牙设备")))
    }

    private func matchesFilters(_ device: DiscoveredDevice) -> Bool {
        guard let request = pickerRequest else { return false }
        if request.acceptAllDevices { return true }
        if request.filters.isEmpty { return true }
        for filter in request.filters {
            if let name = filter["name"] as? String, device.name == name { return true }
            if let prefix = filter["namePrefix"] as? String, device.name.hasPrefix(prefix) { return true }
            if let services = filter["services"] as? [String],
               !Set(services.map { $0.lowercased() }).isDisjoint(with: device.advertisedServices) {
                return true
            }
        }
        return false
    }

    private func refreshPicker() {
        let list = discovered.values
            .filter { matchesFilters($0) }
            .sorted { $0.rssi > $1.rssi }
            .map { DevicePickerViewController.Row(id: $0.peripheral.identifier,
                                                  name: $0.name, rssi: $0.rssi) }
        picker?.update(rows: list)
    }

    // MARK: - 已保存设备（getDevices）

    private func saveDeviceId(_ id: UUID) {
        var ids = UserDefaults.standard.stringArray(forKey: Self.savedDeviceIdsKey) ?? []
        if !ids.contains(id.uuidString) { ids.append(id.uuidString) }
        UserDefaults.standard.set(ids, forKey: Self.savedDeviceIdsKey)
    }

    private func savedDevices() -> [[String: Any]] {
        let ids = (UserDefaults.standard.stringArray(forKey: Self.savedDeviceIdsKey) ?? [])
            .compactMap { UUID(uuidString: $0) }
        guard !ids.isEmpty else { return [] }
        return central.retrievePeripherals(withIdentifiers: ids).map { peripheral in
            knownPeripherals[peripheral.identifier] = peripheral
            peripheral.delegate = self
            return ["id": peripheral.identifier.uuidString,
                    "name": peripheral.name ?? "TP66i"]
        }
    }

    private func peripheral(for deviceId: String) -> CBPeripheral? {
        guard let uuid = UUID(uuidString: deviceId) else { return nil }
        if let known = knownPeripherals[uuid] { return known }
        if let found = discovered[uuid]?.peripheral {
            knownPeripherals[uuid] = found
            return found
        }
        let retrieved = central.retrievePeripherals(withIdentifiers: [uuid]).first
        if let retrieved { knownPeripherals[uuid] = retrieved }
        return retrieved
    }

    // MARK: - 连接 / 断开

    private func connect(deviceId: String,
                         completion: @escaping (Result<[String: Any], Error>) -> Void) {
        guard let peripheral = peripheral(for: deviceId) else {
            completion(.failure(BridgeError.message("找不到该蓝牙设备，请重新选择 TP66i")))
            return
        }
        peripheral.delegate = self
        if peripheral.state == .connected, let services = peripheral.services,
           services.allSatisfy({ $0.characteristics != nil }) {
            completion(.success(serviceTree(of: peripheral)))
            return
        }
        waitForPoweredOn { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success:
                self.connectCompletion = completion
                self.connectingPeripheral = peripheral
                let timeout = DispatchWorkItem { [weak self] in
                    guard let self, self.connectCompletion != nil else { return }
                    self.central.cancelPeripheralConnection(peripheral)
                    self.finishConnect(.failure(BridgeError.message(
                        "蓝牙连接超时，请确认打印机已开机、硕方官方 App 已退出后台")))
                }
                self.connectTimeout = timeout
                DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: timeout)
                if peripheral.state == .connected {
                    peripheral.discoverServices(nil)
                } else {
                    self.central.connect(peripheral, options: nil)
                }
            }
        }
    }

    private func finishConnect(_ result: Result<[String: Any], Error>) {
        connectTimeout?.cancel()
        connectTimeout = nil
        let completion = connectCompletion
        connectCompletion = nil
        connectingPeripheral = nil
        completion?(result)
    }

    private func disconnect(deviceId: String) {
        guard let peripheral = peripheral(for: deviceId) else { return }
        if peripheral.state == .connected || peripheral.state == .connecting {
            central.cancelPeripheralConnection(peripheral)
        }
    }

    private func serviceTree(of peripheral: CBPeripheral) -> [String: Any] {
        let services: [[String: Any]] = (peripheral.services ?? []).map { service in
            let characteristics: [[String: Any]] = (service.characteristics ?? []).map { ch in
                [
                    "uuid": ch.uuid.uuidString.lowercased(),
                    "properties": [
                        "broadcast": ch.properties.contains(.broadcast),
                        "read": ch.properties.contains(.read),
                        "writeWithoutResponse": ch.properties.contains(.writeWithoutResponse),
                        "write": ch.properties.contains(.write),
                        "notify": ch.properties.contains(.notify),
                        "indicate": ch.properties.contains(.indicate),
                        "authenticatedSignedWrites": ch.properties.contains(.authenticatedSignedWrites),
                        "extendedProperties": ch.properties.contains(.extendedProperties)
                    ]
                ]
            }
            return ["uuid": service.uuid.uuidString.lowercased(),
                    "characteristics": characteristics]
        }
        return ["services": services]
    }

    private func findCharacteristic(deviceId: String, serviceUuid: String,
                                    characteristicUuid: String) -> (CBPeripheral, CBCharacteristic)? {
        guard let peripheral = peripheral(for: deviceId),
              peripheral.state == .connected else { return nil }
        for service in peripheral.services ?? []
        where service.uuid.uuidString.lowercased() == serviceUuid.lowercased() {
            for ch in service.characteristics ?? []
            where ch.uuid.uuidString.lowercased() == characteristicUuid.lowercased() {
                return (peripheral, ch)
            }
        }
        return nil
    }

    // MARK: - 写（串行队列，原样写网页传来的分包，不改打印协议）

    private func write(deviceId: String, serviceUuid: String, characteristicUuid: String,
                       data: Data, withoutResponse: Bool,
                       completion: @escaping (Result<Void, Error>) -> Void) {
        guard let (peripheral, characteristic) = findCharacteristic(
            deviceId: deviceId, serviceUuid: serviceUuid, characteristicUuid: characteristicUuid) else {
            completion(.failure(BridgeError.message("蓝牙未连接或特征不存在，写入失败")))
            return
        }
        writeQueue.append(PendingWrite(peripheral: peripheral, characteristic: characteristic,
                                       data: data, withoutResponse: withoutResponse,
                                       completion: completion))
        processWriteQueue()
    }

    private func processWriteQueue() {
        guard writeInFlight == nil, !writeQueue.isEmpty else { return }
        let next = writeQueue.removeFirst()
        if next.withoutResponse {
            if next.peripheral.canSendWriteWithoutResponse {
                next.peripheral.writeValue(next.data, for: next.characteristic, type: .withoutResponse)
                next.completion(.success(()))
                processWriteQueue()
            } else {
                // 等 peripheralIsReady 回调再写
                writeInFlight = next
            }
        } else {
            writeInFlight = next
            next.peripheral.writeValue(next.data, for: next.characteristic, type: .withResponse)
        }
    }

    private func failPendingWrites(for peripheral: CBPeripheral, error: Error) {
        if let inFlight = writeInFlight, inFlight.peripheral === peripheral {
            writeInFlight = nil
            inFlight.completion(.failure(error))
        }
        let queued = writeQueue.filter { $0.peripheral === peripheral }
        writeQueue.removeAll { $0.peripheral === peripheral }
        queued.forEach { $0.completion(.failure(error)) }
    }

    // MARK: - 通知

    private func setNotify(deviceId: String, serviceUuid: String, characteristicUuid: String,
                           enabled: Bool,
                           completion: @escaping (Result<Void, Error>) -> Void) {
        guard let (peripheral, characteristic) = findCharacteristic(
            deviceId: deviceId, serviceUuid: serviceUuid, characteristicUuid: characteristicUuid) else {
            completion(.failure(BridgeError.message("蓝牙未连接或特征不存在")))
            return
        }
        let key = "\(deviceId)|\(characteristicUuid.lowercased())|\(enabled)"
        notifyCompletions[key] = completion
        peripheral.setNotifyValue(enabled, for: characteristic)
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            if let pending = self?.notifyCompletions.removeValue(forKey: key) {
                pending(.failure(BridgeError.message(enabled ? "开启蓝牙通知超时" : "关闭蓝牙通知超时")))
            }
        }
    }

    // MARK: - 蓝牙状态

    private func waitForPoweredOn(_ completion: @escaping (Result<Void, Error>) -> Void) {
        switch central.state {
        case .poweredOn:
            completion(.success(()))
        case .unauthorized:
            completion(.failure(BridgeError.message("没有蓝牙权限，请在系统设置里允许号码管使用蓝牙")))
        case .unsupported:
            completion(.failure(BridgeError.message("这台设备不支持蓝牙")))
        case .poweredOff:
            completion(.failure(BridgeError.message("蓝牙没开，请先打开手机蓝牙")))
        default:
            stateWaiters.append(completion)
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                guard let self, !self.stateWaiters.isEmpty else { return }
                let waiters = self.stateWaiters
                self.stateWaiters.removeAll()
                waiters.forEach {
                    $0(.failure(BridgeError.message("蓝牙状态异常，请确认蓝牙已打开并已授权")))
                }
            }
        }
    }

    // MARK: - JS 回传

    private func jsonString(_ object: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let string = String(data: data, encoding: .utf8) else { return "{}" }
        return string
    }

    private func evaluate(function: String, arguments: [String]) {
        guard let webView else { return }
        let argsJson = jsonString(arguments)
        let script = "window.\(function) && window.\(function).apply(null, \(argsJson));"
        webView.evaluateJavaScript(script, completionHandler: nil)
    }

    private func sendEvent(_ event: [String: Any]) {
        evaluate(function: "__haomaguanBluetoothEvent", arguments: [jsonString(event)])
    }

    enum BridgeError: LocalizedError {
        case message(String)
        var errorDescription: String? {
            switch self { case .message(let text): return text }
        }
    }
}

extension BluetoothBridge: UIAdaptivePresentationControllerDelegate {
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        // 用户下滑关掉选设备弹窗 = 取消（程序主动 dismiss 不走这里）
        if pickerRequest != nil { pickerCancelled() }
    }
}

// MARK: - CBCentralManagerDelegate

extension BluetoothBridge: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central.state == .poweredOn, !stateWaiters.isEmpty else { return }
        let waiters = stateWaiters
        stateWaiters.removeAll()
        waiters.forEach { $0(.success(())) }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        let advertisedName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = advertisedName ?? peripheral.name ?? "未知设备"
        let services = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? [])
            .map { $0.uuidString.lowercased() }
        discovered[peripheral.identifier] = DiscoveredDevice(
            peripheral: peripheral, name: name, rssi: RSSI.intValue,
            advertisedServices: services)
        if pickerRequest != nil { refreshPicker() }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.delegate = self
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral, error: Error?) {
        if connectingPeripheral === peripheral {
            finishConnect(.failure(BridgeError.message(
                "蓝牙连接失败：\(error?.localizedDescription ?? "未知错误")，请确认打印机已开机")))
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        failPendingWrites(for: peripheral,
                          error: BridgeError.message("蓝牙已断开"))
        if connectingPeripheral === peripheral, connectCompletion != nil {
            finishConnect(.failure(BridgeError.message("蓝牙连接中断，请重试")))
        }
        sendEvent(["type": "gattserverdisconnected",
                   "deviceId": peripheral.identifier.uuidString])
    }
}

// MARK: - CBPeripheralDelegate

extension BluetoothBridge: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard connectingPeripheral === peripheral else { return }
        if let error {
            finishConnect(.failure(BridgeError.message("发现蓝牙服务失败：\(error.localizedDescription)")))
            return
        }
        let services = peripheral.services ?? []
        guard !services.isEmpty else {
            finishConnect(.success(serviceTree(of: peripheral)))
            return
        }
        servicesPendingDiscovery = services.count
        for service in services {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard connectingPeripheral === peripheral else { return }
        servicesPendingDiscovery -= 1
        if servicesPendingDiscovery <= 0 {
            finishConnect(.success(serviceTree(of: peripheral)))
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let inFlight = writeInFlight, !inFlight.withoutResponse,
              inFlight.peripheral === peripheral,
              inFlight.characteristic.uuid == characteristic.uuid else { return }
        writeInFlight = nil
        if let error {
            inFlight.completion(.failure(BridgeError.message("蓝牙写入失败：\(error.localizedDescription)")))
        } else {
            inFlight.completion(.success(()))
        }
        processWriteQueue()
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard let inFlight = writeInFlight, inFlight.withoutResponse,
              inFlight.peripheral === peripheral else { return }
        writeInFlight = nil
        peripheral.writeValue(inFlight.data, for: inFlight.characteristic, type: .withoutResponse)
        inFlight.completion(.success(()))
        processWriteQueue()
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        for enabled in [true, false] {
            let key = "\(peripheral.identifier.uuidString)|\(characteristic.uuid.uuidString.lowercased())|\(enabled)"
            if let completion = notifyCompletions.removeValue(forKey: key) {
                if let error {
                    completion(.failure(BridgeError.message(
                        "蓝牙通知设置失败：\(error.localizedDescription)")))
                } else {
                    completion(.success(()))
                }
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let value = characteristic.value,
              let service = characteristic.service else { return }
        sendEvent([
            "type": "characteristicvaluechanged",
            "deviceId": peripheral.identifier.uuidString,
            "serviceUuid": service.uuid.uuidString.lowercased(),
            "characteristicUuid": characteristic.uuid.uuidString.lowercased(),
            "valueBase64": value.base64EncodedString()
        ])
    }
}

// MARK: - 设备选择弹窗

final class DevicePickerViewController: UITableViewController {
    struct Row {
        var id: UUID
        var name: String
        var rssi: Int
    }

    var onSelect: ((UUID) -> Void)?
    var onCancel: (() -> Void)?
    private var rows: [Row] = []
    private let emptyLabel = UILabel()

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "选择蓝牙设备"
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            title: "取消", style: .plain, target: self, action: #selector(cancelTapped))
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "device")
        emptyLabel.text = "正在搜索…\n请确认 TP66i 已开机，硕方官方 App 已退出后台"
        emptyLabel.numberOfLines = 0
        emptyLabel.textAlignment = .center
        emptyLabel.textColor = .secondaryLabel
        emptyLabel.font = .systemFont(ofSize: 15)
        tableView.backgroundView = emptyLabel
    }

    func update(rows: [Row]) {
        self.rows = rows
        tableView.backgroundView = rows.isEmpty ? emptyLabel : nil
        tableView.reloadData()
    }

    @objc private func cancelTapped() {
        dismiss(animated: true)
        onCancel?()
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        rows.count
    }

    override func tableView(_ tableView: UITableView,
                            cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "device", for: indexPath)
        let row = rows[indexPath.row]
        var config = cell.defaultContentConfiguration()
        config.text = row.name
        config.secondaryText = "信号 \(row.rssi) dBm"
        cell.contentConfiguration = config
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        onSelect?(rows[indexPath.row].id)
    }
}
