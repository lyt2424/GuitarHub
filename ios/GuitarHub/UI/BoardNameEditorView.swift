import SwiftUI
import Combine
import CoreBluetooth

private let boardNameServiceUUID = CBUUID(string: "7A6F0001-6F4D-4E56-9A3D-2C5B8E1F4A60")
private let boardNameCharacteristicUUID = CBUUID(string: "7A6F0002-6F4D-4E56-9A3D-2C5B8E1F4A60")

private let korgDefaultNames = [
    "音乐会钢琴", "电钢琴", "爵士风琴", "弦乐铺底",
    "合成电钢", "击弦古钢琴", "铜管组", "合唱",
    "合成主奏", "管弦乐齐奏", "氛围铺底",
]

private let pulzeDefaultNames = ["大失真", "木吉他", "空预设", "solo", "清音"]

private func defaultKorgName(_ pc: Int) -> String {
    if pc >= 0 && pc < korgDefaultNames.count {
        return korgDefaultNames[pc]
    }
    return "音色 \(pc + 1)"
}

private func defaultPulzeName(_ index: Int) -> String {
    if index >= 0 && index < pulzeDefaultNames.count {
        return pulzeDefaultNames[index]
    }
    return "音色 \(index + 1)"
}

private struct BoardNameWrite {
    let kind: String
    let index: Int
    let text: String
}

/// Central side of the board's name editor service.
final class BoardNameClient: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published private(set) var status = "正在准备蓝牙…"
    @Published private(set) var connected = false
    @Published private(set) var hasLoaded = false
    @Published private(set) var loadingSnapshot = false
    @Published private(set) var busy = false
    @Published private(set) var showList: [Int] = []
    @Published private(set) var pulzeCount = 5

    @Published var draftK = (0..<128).map { defaultKorgName($0) }
    @Published var draftP = (0..<128).map { defaultPulzeName($0) }

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var nameCharacteristic: CBCharacteristic?
    private var wantScan = false
    private var scanTimeoutWork: DispatchWorkItem?
    private var byteBuffer = Data()
    private var overridesK: [Int: String] = [:]
    private var overridesP: [Int: String] = [:]
    private var incomingShowList: [Int] = []
    private var incomingPulzeCount = 5
    private var originalK = (0..<128).map { defaultKorgName($0) }
    private var originalP = (0..<128).map { defaultPulzeName($0) }
    private var pendingWrites: [BoardNameWrite] = []
    private var totalWrites = 0

    func start() {
        wantScan = true
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main)
        } else if central?.state == .poweredOn && !connected && peripheral == nil {
            startScan()
        }
    }

    func retryScan() {
        wantScan = true
        scanTimeoutWork?.cancel()
        central?.stopScan()
        if let current = peripheral {
            central?.cancelPeripheralConnection(current)
        }
        peripheral = nil
        nameCharacteristic = nil
        connected = false
        hasLoaded = false
        loadingSnapshot = false
        busy = false
        pendingWrites.removeAll()
        byteBuffer.removeAll()
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main)
        } else if central?.state == .poweredOn {
            startScan()
        }
    }

    func stop() {
        wantScan = false
        scanTimeoutWork?.cancel()
        central?.stopScan()
        if let current = peripheral {
            central?.cancelPeripheralConnection(current)
        }
        peripheral = nil
        nameCharacteristic = nil
        connected = false
        hasLoaded = false
        loadingSnapshot = false
        busy = false
        pendingWrites.removeAll()
    }

    private func startScan() {
        guard let central, central.state == .poweredOn, !connected, peripheral == nil else {
            return
        }
        central.stopScan()
        status = "正在搜索「我的舞台」… 请先在板子上点「编辑名称」"
        central.scanForPeripherals(withServices: nil,
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        scanTimeoutWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.wantScan, self.peripheral == nil, !self.connected else {
                return
            }
            self.status = "没有找到「我的舞台」。请确认板子正在“编辑名称”页面，再点“重新搜索”。"
        }
        scanTimeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: work)
    }

    // MARK: - CoreBluetooth

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if wantScan && !connected && peripheral == nil {
                startScan()
            }
        case .poweredOff:
            status = "蓝牙已关闭，请打开 iPhone 的蓝牙"
        case .unauthorized:
            status = "没有蓝牙权限，请在系统设置里允许 GuitarHub 使用蓝牙"
        default:
            if wantScan {
                status = "蓝牙暂不可用，请稍候"
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard wantScan, !connected, self.peripheral == nil else {
            return
        }
        let advertisedName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = peripheral.name ?? advertisedName ?? ""
        guard name.contains("我的舞台") else {
            return
        }
        scanTimeoutWork?.cancel()
        central.stopScan()
        self.peripheral = peripheral
        peripheral.delegate = self
        status = "正在连接「我的舞台」…"
        central.connect(peripheral, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        connected = true
        status = "已连接，正在查找名称编辑服务…"
        peripheral.discoverServices([boardNameServiceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        self.peripheral = nil
        nameCharacteristic = nil
        connected = false
        status = "连接失败，请靠近板子后重试"
        if wantScan {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.startScan()
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        self.peripheral = nil
        nameCharacteristic = nil
        connected = false
        hasLoaded = false
        loadingSnapshot = false
        busy = false
        pendingWrites.removeAll()
        byteBuffer.removeAll()
        if wantScan {
            status = "连接已断开，正在重试…"
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.startScan()
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            status = "查找服务失败：\(error.localizedDescription)"
            return
        }
        guard let service = peripheral.services?.first(where: { $0.uuid == boardNameServiceUUID }) else {
            status = "板子没有名称编辑服务，可能固件还是旧版本"
            return
        }
        peripheral.discoverCharacteristics([boardNameCharacteristicUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error {
            status = "查找名称服务失败：\(error.localizedDescription)"
            return
        }
        guard let chr = service.characteristics?.first(where: {
            $0.uuid == boardNameCharacteristicUUID
        }) else {
            status = "没有找到名称编辑特征"
            return
        }
        nameCharacteristic = chr
        status = "已连接，正在启用名称通知…"
        peripheral.setNotifyValue(true, for: chr)
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == boardNameCharacteristicUUID else {
            return
        }
        if let error {
            status = "启用名称通知失败：\(error.localizedDescription)"
            return
        }
        if characteristic.isNotifying {
            requestSnapshot()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard characteristic.uuid == boardNameCharacteristicUUID,
              let value = characteristic.value else {
            return
        }
        byteBuffer.append(value)
        while let newline = byteBuffer.firstIndex(of: 0x0A) {
            let lineData = byteBuffer.subdata(in: byteBuffer.startIndex..<newline)
            byteBuffer.removeSubrange(byteBuffer.startIndex...newline)
            if let line = String(data: lineData, encoding: .utf8) {
                handleLine(line)
            }
        }
    }

    // MARK: - Protocol

    private func requestSnapshot() {
        guard let peripheral, let chr = nameCharacteristic else {
            return
        }
        status = "正在读取现有名称…"
        loadingSnapshot = true
        peripheral.writeValue(Data([0x3F]), for: chr, type: .withResponse)
    }

    private func handleLine(_ rawLine: String) {
        let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
        if line == "BEGIN" {
            loadingSnapshot = true
            overridesK.removeAll()
            overridesP.removeAll()
            incomingShowList.removeAll()
            incomingPulzeCount = pulzeCount
            return
        }
        if line == "END" {
            applySnapshot()
            return
        }
        if line == "OK" {
            handleAck(success: true)
            return
        }
        if line == "ERR" {
            handleAck(success: false)
            return
        }
        if line.hasPrefix("C "), let count = Int(line.dropFirst(2)) {
            incomingPulzeCount = max(1, min(128, count))
            return
        }
        if line.hasPrefix("L "), let pc = Int(line.dropFirst(2)), pc >= 0, pc < 128 {
            if !incomingShowList.contains(pc) {
                incomingShowList.append(pc)
            }
            return
        }
        if line.hasPrefix("K ") || line.hasPrefix("P ") {
            let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, let idx = Int(parts[1]), idx >= 0, idx < 128 else {
                return
            }
            let name = String(parts[2])
            if parts[0] == "K" {
                overridesK[idx] = name
            } else {
                overridesP[idx] = name
            }
        }
    }

    private func applySnapshot() {
        let newK = (0..<128).map { overridesK[$0] ?? defaultKorgName($0) }
        let newP = (0..<128).map { overridesP[$0] ?? defaultPulzeName($0) }
        draftK = newK
        draftP = newP
        originalK = newK
        originalP = newP
        showList = incomingShowList
        pulzeCount = incomingPulzeCount
        hasLoaded = true
        loadingSnapshot = false
        status = "已读取名称。修改后点右上角「保存」。"
    }

    private func handleAck(success: Bool) {
        guard busy else {
            return
        }
        if !success {
            pendingWrites.removeAll()
            busy = false
            status = "保存失败：板子没有接受这个名称，请重试"
            return
        }
        if !pendingWrites.isEmpty {
            pendingWrites.removeFirst()
        }
        if pendingWrites.isEmpty {
            busy = false
            status = "已保存，正在刷新…"
            requestSnapshot()
        } else {
            sendNextWrite()
        }
    }

    func saveChanges() {
        guard connected, hasLoaded, !busy, !loadingSnapshot, nameCharacteristic != nil else {
            return
        }
        var writes: [BoardNameWrite] = []
        var pcs = Set(0..<8)
        for pc in showList where pc >= 0 && pc < 128 {
            pcs.insert(pc)
        }
        for pc in pcs.sorted() {
            let newName = draftK[pc].trimmingCharacters(in: .whitespacesAndNewlines)
            if newName != originalK[pc] {
                writes.append(BoardNameWrite(kind: "K", index: pc, text: newName))
            }
        }
        let count = max(1, min(128, pulzeCount))
        for i in 0..<count {
            let newName = draftP[i].trimmingCharacters(in: .whitespacesAndNewlines)
            if newName != originalP[i] {
                writes.append(BoardNameWrite(kind: "P", index: i, text: newName))
            }
        }
        guard !writes.isEmpty else {
            status = "没有修改"
            return
        }
        for write in writes {
            if write.text.utf8.count > 32 {
                status = "名称太长：最多 32 个 UTF-8 字节，请缩短后再保存"
                return
            }
            if write.text.contains("\n") || write.text.contains("\r") {
                status = "名称不能包含换行"
                return
            }
        }
        pendingWrites = writes
        totalWrites = writes.count
        busy = true
        sendNextWrite()
    }

    private func sendNextWrite() {
        guard let peripheral, let chr = nameCharacteristic else {
            busy = false
            status = "连接已断开"
            return
        }
        guard !pendingWrites.isEmpty else {
            busy = false
            status = "已保存，正在刷新…"
            requestSnapshot()
            return
        }
        let write = pendingWrites[0]
        let sentCount = totalWrites - pendingWrites.count
        var data = Data(write.kind.utf8)
        data.append(UInt8(write.index & 0x7F))
        data.append(contentsOf: write.text.utf8)
        status = "正在保存 \(sentCount + 1) / \(totalWrites)…"
        peripheral.writeValue(data, for: chr, type: .withResponse)
    }
}

struct BoardNameEditorView: View {
    @StateObject private var client = BoardNameClient()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if client.connected && client.hasLoaded {
                    editorList
                } else {
                    connectionView
                }
            }
            .navigationTitle("编辑我的舞台名称")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        client.stop()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        client.saveChanges()
                    }
                    .disabled(!client.connected || !client.hasLoaded || client.busy || client.loadingSnapshot)
                }
            }
            .onAppear { client.start() }
            .onDisappear { client.stop() }
        }
    }

    private var connectionView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("先在板子首页点右上角「编辑名称」，让板子屏幕显示编辑名称页。")
                    .font(.headline)
                Text("然后点下面的按钮。App 会搜索并连接「我的舞台」。只修改名称，其他设置不变。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    ProgressView()
                    Text(client.status)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Button {
                    client.retryScan()
                } label: {
                    Label("搜索并连接", systemImage: "dot.radiowaves.left.and.right")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                Text("名称支持常用中文、英文和数字，最多 32 个 UTF-8 字节。")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(20)
        }
    }

    private var editorList: some View {
        List {
            Section {
                ForEach(0..<8, id: \.self) { pc in
                    nameRow(label: String(format: "%02d", pc + 1),
                            text: bindingK(pc))
                }
            } header: {
                Text("KORG · 常用")
            } footer: {
                Text("清空一个输入框再保存，会恢复该音色的默认名称。")
            }

            Section {
                if client.showList.isEmpty {
                    Text("板子上的“其他”列表目前是空的。")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(client.showList, id: \.self) { pc in
                        nameRow(label: String(format: "%02d", pc + 1),
                                text: bindingK(pc))
                    }
                }
            } header: {
                Text("KORG · 其他")
            }

            Section {
                ForEach(0..<client.pulzeCount, id: \.self) { index in
                    nameRow(label: String(format: "%02d", index + 1),
                            text: bindingP(index))
                }
            } header: {
                Text("Pulze Mini · 预设名称")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("修改后点右上角「保存」。只保存名称，不会切换音色。")
                    Text(client.status)
                }
                .font(.caption)
            }
        }
        .disabled(client.busy || client.loadingSnapshot)
        .refreshable {
            client.retryScan()
        }
    }

    private func nameRow(label: String, text: Binding<String>) -> some View {
        HStack(spacing: 10) {
            Text(label)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 30, alignment: .leading)
            TextField("名称", text: text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
                .submitLabel(.done)
        }
    }

    private func bindingK(_ pc: Int) -> Binding<String> {
        Binding(
            get: { pc < client.draftK.count ? client.draftK[pc] : "" },
            set: { newValue in
                if pc < client.draftK.count {
                    client.draftK[pc] = newValue
                }
            }
        )
    }

    private func bindingP(_ index: Int) -> Binding<String> {
        Binding(
            get: { index < client.draftP.count ? client.draftP[index] : "" },
            set: { newValue in
                if index < client.draftP.count {
                    client.draftP[index] = newValue
                }
            }
        )
    }
}
