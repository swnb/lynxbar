import CoreFoundation
import Foundation
import IOKit
import IOKit.storage.ata
import os

/// 物理磁盘 SMART 通信协议类型。
enum DiskSMARTProtocol: String, Codable, Sendable, Equatable {
    case nvme
    case ata
}

/// 物理磁盘 SMART 健康状态级别，按严重度单调递增。
enum DiskSMARTHealthStatus: Int, Codable, Sendable, Equatable, Comparable {
    case healthy = 0
    case warning = 1
    case critical = 2

    /// 比较两种磁盘 SMART 健康状态的严重度。
    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// 单块物理磁盘的 SMART 寿命与硬件健康快照（绝不采集或存储硬件序列号）。
struct PhysicalDiskSMART: Sendable, Equatable, Identifiable {
    /// BSD 整盘设备名，如 `disk0`。
    let bsdName: String
    /// 面向展示的磁盘型号名，如 `APPLE SSD AP0512Z`。
    let modelName: String
    /// 磁盘固件版本（如 `591.40.3`）；缺失时为 `nil`。
    let firmwareRevision: String?
    /// 是否为内置物理磁盘。
    let isInternal: Bool
    /// SMART 采集协议（NVMe 或 ATA）。
    let protocolKind: DiskSMARTProtocol
    /// 综合评估后的健康级别。
    let status: DiskSMARTHealthStatus
    /// NVMe `CRITICAL_WARNING` 原始位掩码；ATA 设备固定为 `0`。
    let criticalWarningMask: UInt8
    /// 已消耗标称寿命百分比（NVMe 规范允许 `0...255`；ATA 派生自剩余寿命属性）。
    let percentageUsed: Int?
    /// 可用备用闪存块百分比（`0...100`）。
    let availableSparePercent: Int?
    /// 备用闪存块厂商告警阈值（`0...100`）。
    let availableSpareThresholdPercent: Int?
    /// 累计主机写入字节数（TBW）。
    let totalBytesWritten: UInt64?
    /// 累计主机读取字节数。
    let totalBytesRead: UInt64?
    /// 累计通电小时数。
    let powerOnHours: UInt64?
    /// 累计通电循环次数。
    let powerCycles: UInt64?
    /// 非正常断电次数。
    let unsafeShutdowns: UInt64?
    /// 介质与数据完整性错误次数（仅 NVMe 标准字段填充）。
    let mediaErrors: UInt64?
    /// 磁盘温度（摄氏度，仅保留 `1...125 °C` 物理有效区间）。
    let temperatureCelsius: Double?

    var id: String { bsdName }

    /// 估算剩余标称寿命百分比（`0...100`）；当 `percentageUsed >= 100` 时钳位为 `0`。
    var remainingLifePercent: Int? {
        percentageUsed.map { max(0, min(100, 100 - $0)) }
    }

    /// 估算剩余标称寿命比例（`0.0...1.0`）。
    var remainingLifeRatio: Double? {
        remainingLifePercent.map { Double($0) / 100.0 }
    }
}

/// 镜像 `<IOKit/storage/nvme/NVMeSMARTLibExternal.h>` 中 `IONVMeSMARTInterface` 的 COM 虚表布局。
private struct NVMeSMARTInterfaceVTable {
    var _reserved: UnsafeMutableRawPointer?
    var QueryInterface: (@convention(c) (
        UnsafeMutableRawPointer?,
        CFUUIDBytes,
        UnsafeMutablePointer<UnsafeMutableRawPointer?>?
    ) -> HRESULT)?
    var AddRef: (@convention(c) (UnsafeMutableRawPointer?) -> ULONG)?
    var Release: (@convention(c) (UnsafeMutableRawPointer?) -> ULONG)?
    var version: UInt16
    var revision: UInt16
    var SMARTReadData: (@convention(c) (
        UnsafeMutableRawPointer?,
        UnsafeMutableRawPointer?
    ) -> IOReturn)?
}

/// 基于 macOS 公开 IOKit 插件（`NVMeSMARTLib` 与 `ATASMARTLib`）的无特权物理磁盘 SMART 采集器。
///
/// 零 root 权限、零子进程 fork、零第三方依赖；在边界一次性完成字节解码与物理区间校验，且绝不读取硬件序列号。
enum DiskSMARTProvider {
    /// 剩余标称寿命达到或低于该百分比（10%）时进入预警状态。
    static let lowRemainingLifeThresholdPercent = 10

    private static let nvmeUserClientUUIDString = "AA0FA6F9-C2D6-457F-B10B-59A13253292F"
    private static let nvmeInterfaceUUIDString = "CCD1DB19-FD9A-4DAF-BF95-12454B230AB6"
    private static let ataUserClientUUIDString = "24514B7A-2804-11D6-8A02-003065704866"
    private static let ataInterfaceUUIDString = "08ABE21C-20D4-11D6-8DF6-0003935A76B2"
    private static let cfPlugInInterfaceUUIDString = "C244E858-109C-11D4-91D4-0050E4C6426F"

    private static let nvmeDataUnitBytes: UInt64 = 512_000
    private static let maxReasonablePowerOnHours: UInt64 = 1_000_000
    private static let maxReasonableCounter: UInt64 = 10_000_000
    private static let validCelsiusRange: ClosedRange<Double> = 1.0...125.0

    /// 枚举当前系统支持 NVMe 或 ATA SMART 的真实物理块设备并采集寿命与健康快照。
    static func sample() -> [PhysicalDiskSMART] {
        guard let matching = IOServiceMatching("IOBlockStorageDevice") else {
            return []
        }

        var iterator: io_iterator_t = 0
        let status = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator)
        guard status == KERN_SUCCESS else {
            Log.sampling.debug("IOBlockStorageDevice SMART lookup failed with status \(status, privacy: .public)")
            return []
        }
        defer { IOObjectRelease(iterator) }

        var byBSDName: [String: PhysicalDiskSMART] = [:]
        var service = IOIteratorNext(iterator)
        while service != 0 {
            let current = service
            defer {
                IOObjectRelease(current)
                service = IOIteratorNext(iterator)
            }

            guard let deviceProperties = registryProperties(of: current),
                  let mediaInfo = inspectWholeMediaDescendant(of: current, maxDepth: 3),
                  let bsdName = (mediaInfo.properties["BSD Name"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !bsdName.isEmpty else {
                continue
            }

            let context = inspectDeviceAndAncestors(of: current, deviceProperties: deviceProperties)
            let modelName = normalizedModelName(
                productName: context.productName,
                mediaNodeName: mediaInfo.nodeName,
                fallbackBSDName: bsdName
            )
            if isVirtualStorage(
                modelName: modelName,
                mediaNodeName: mediaInfo.nodeName,
                classNames: context.classNames,
                interconnect: context.interconnect
            ) {
                continue
            }

            let isRemovable = (mediaInfo.properties["Removable"] as? Bool) ?? false
            let isEjectable = (mediaInfo.properties["Ejectable"] as? Bool) ?? false
            let isInternal = resolveIsInternal(
                interconnectLocation: context.interconnectLocation,
                interconnect: context.interconnect,
                isRemovable: isRemovable,
                isEjectable: isEjectable
            )

            let plugInTypes = deviceProperties["IOCFPlugInTypes"] as? [String: Any]
            let isNVMeCapable = (deviceProperties["NVMe SMART Capable"] as? Bool) == true
                || plugInTypes?[nvmeUserClientUUIDString] != nil
            let isATACapable = (deviceProperties["SMART Capable"] as? Bool) == true
                || plugInTypes?[ataUserClientUUIDString] != nil

            let parsed: PhysicalDiskSMART?
            if isNVMeCapable, let bytes = readNVMeSMARTBytes(for: current) {
                parsed = parseNVMeSMART(
                    bytes: bytes,
                    bsdName: bsdName,
                    modelName: modelName,
                    firmwareRevision: context.firmwareRevision,
                    isInternal: isInternal
                )
            } else if isATACapable, let ata = readATASMART(for: current) {
                parsed = parseATASMART(
                    exceededCondition: ata.exceededCondition,
                    attributeTableBytes: ata.attributeTableBytes,
                    logicalBlockSize: context.logicalBlockSize,
                    bsdName: bsdName,
                    modelName: modelName,
                    firmwareRevision: context.firmwareRevision,
                    isInternal: isInternal
                )
            } else {
                parsed = nil
            }

            if let parsed {
                byBSDName[parsed.bsdName] = parsed
            }
        }

        return byBSDName.values.sorted { lhs, rhs in
            if lhs.isInternal != rhs.isInternal { return lhs.isInternal }
            return lhs.bsdName.localizedStandardCompare(rhs.bsdName) == .orderedAscending
        }
    }

    /// 纯函数：根据硬件告警位、备用块阈值、已消耗寿命与介质错误评估物理磁盘 SMART 健康级别。
    static func evaluateStatus(
        criticalWarningMask: UInt8,
        availableSparePercent: Int?,
        availableSpareThresholdPercent: Int?,
        percentageUsed: Int?,
        mediaErrors: UInt64?,
        ataThresholdExceeded: Bool = false
    ) -> DiskSMARTHealthStatus {
        if ataThresholdExceeded || criticalWarningMask != 0 {
            return .critical
        }
        if let spare = availableSparePercent,
           let threshold = availableSpareThresholdPercent,
           threshold > 0,
           spare < threshold {
            return .critical
        }
        if let used = percentageUsed,
           max(0, 100 - used) <= lowRemainingLifeThresholdPercent {
            return .warning
        }
        if let errors = mediaErrors, errors > 0 {
            return .warning
        }
        return .healthy
    }

    /// 纯函数：将标准 512 字节 NVMe SMART / Health Log Page (`02h`) 解码为强类型物理盘健康快照。
    static func parseNVMeSMART(
        bytes: Data,
        bsdName: String,
        modelName: String,
        firmwareRevision: String?,
        isInternal: Bool
    ) -> PhysicalDiskSMART? {
        let trimmedBSD = bsdName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBSD.isEmpty, bytes.count >= 512 else { return nil }
        let base = bytes.startIndex
        let prefix512 = bytes[base ..< bytes.index(base, offsetBy: 512)]
        guard !prefix512.allSatisfy({ $0 == 0 }) else { return nil }

        let criticalWarningMask = bytes[base]
        let tempKelvin = UInt16(bytes[base + 1]) | (UInt16(bytes[base + 2]) << 8)
        let temperatureCelsius: Double?
        if tempKelvin > 0 {
            let celsius = Double(tempKelvin) - 273.15
            temperatureCelsius = celsius.isFinite && validCelsiusRange.contains(celsius) ? celsius : nil
        } else {
            temperatureCelsius = nil
        }

        let rawSpare = Int(bytes[base + 3])
        let availableSparePercent = (0...100).contains(rawSpare) ? rawSpare : nil

        let rawThreshold = Int(bytes[base + 4])
        let availableSpareThresholdPercent = (0...100).contains(rawThreshold) ? rawThreshold : nil

        let percentageUsed = Int(bytes[base + 5])

        let readUnits = readUInt128LE(bytes, offset: 32)
        let writeUnits = readUInt128LE(bytes, offset: 48)
        let powerCyclesRaw = readUInt128LE(bytes, offset: 112)
        let powerOnHoursRaw = readUInt128LE(bytes, offset: 128)
        let unsafeShutdownsRaw = readUInt128LE(bytes, offset: 144)
        let mediaErrorsRaw = readUInt128LE(bytes, offset: 160)

        let totalBytesRead = dataUnitsToBytes(lo: readUnits.lo, hi: readUnits.hi)
        let totalBytesWritten = dataUnitsToBytes(lo: writeUnits.lo, hi: writeUnits.hi)
        let powerCycles = boundedCounter(lo: powerCyclesRaw.lo, hi: powerCyclesRaw.hi, max: maxReasonableCounter)
        let powerOnHours = boundedCounter(lo: powerOnHoursRaw.lo, hi: powerOnHoursRaw.hi, max: maxReasonablePowerOnHours)
        let unsafeShutdowns = boundedCounter(lo: unsafeShutdownsRaw.lo, hi: unsafeShutdownsRaw.hi, max: maxReasonableCounter)
        let mediaErrors = boundedCounter(lo: mediaErrorsRaw.lo, hi: mediaErrorsRaw.hi, max: maxReasonableCounter)

        let status = evaluateStatus(
            criticalWarningMask: criticalWarningMask,
            availableSparePercent: availableSparePercent,
            availableSpareThresholdPercent: availableSpareThresholdPercent,
            percentageUsed: percentageUsed,
            mediaErrors: mediaErrors
        )

        let cleanModel = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanFirmware = firmwareRevision?.trimmingCharacters(in: .whitespacesAndNewlines)
        return PhysicalDiskSMART(
            bsdName: trimmedBSD,
            modelName: cleanModel.isEmpty ? trimmedBSD : cleanModel,
            firmwareRevision: cleanFirmware?.isEmpty == true ? nil : cleanFirmware,
            isInternal: isInternal,
            protocolKind: .nvme,
            status: status,
            criticalWarningMask: criticalWarningMask,
            percentageUsed: percentageUsed,
            availableSparePercent: availableSparePercent,
            availableSpareThresholdPercent: availableSpareThresholdPercent,
            totalBytesWritten: totalBytesWritten,
            totalBytesRead: totalBytesRead,
            powerOnHours: powerOnHours,
            powerCycles: powerCycles,
            unsafeShutdowns: unsafeShutdowns,
            mediaErrors: mediaErrors,
            temperatureCelsius: temperatureCelsius
        )
    }

    /// 纯函数：解析 ATA SMART 阈值状态与可选 512 字节属性表，校验和失败时安全降级保留阈值状态。
    static func parseATASMART(
        exceededCondition: Bool,
        attributeTableBytes: Data?,
        logicalBlockSize: UInt64 = 512,
        bsdName: String,
        modelName: String,
        firmwareRevision: String?,
        isInternal: Bool
    ) -> PhysicalDiskSMART? {
        let trimmedBSD = bsdName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBSD.isEmpty else { return nil }

        var lifeCandidate231: Int?
        var lifeCandidate233: Int?
        var lifeCandidate177: Int?
        var powerOnHours: UInt64?
        var powerCycles: UInt64?
        var temperatureCelsius: Double?
        var totalBytesWritten: UInt64?

        if let table = attributeTableBytes,
           table.count >= 512 {
            let base = table.startIndex
            let prefix512 = table[base ..< table.index(base, offsetBy: 512)]
            let checksum = prefix512.reduce(UInt8(0), &+)
            if !prefix512.allSatisfy({ $0 == 0 }), checksum == 0 {
                for slot in 0..<30 {
                    let offset = 2 + slot * 12
                    let attrID = table[base + offset]
                    guard attrID != 0, attrID != 0xFF else { continue }
                    let currentNormalized = Int(table[base + offset + 3])
                    let raw48 = readUInt48LE(table, offset: offset + 5)

                    switch attrID {
                    case 231:
                        if (1...100).contains(currentNormalized) {
                            lifeCandidate231 = currentNormalized
                        }
                    case 233:
                        if (1...100).contains(currentNormalized) {
                            lifeCandidate233 = currentNormalized
                        }
                    case 177:
                        if (1...100).contains(currentNormalized) {
                            lifeCandidate177 = currentNormalized
                        }
                    case 9:
                        let hours = raw48 <= maxReasonablePowerOnHours ? raw48 : (raw48 & 0xFFFF)
                        if hours <= maxReasonablePowerOnHours {
                            powerOnHours = hours
                        }
                    case 12:
                        if raw48 <= maxReasonableCounter {
                            powerCycles = raw48
                        }
                    case 194, 190:
                        if temperatureCelsius == nil || attrID == 194 {
                            let rawTemp = Int(Int8(bitPattern: UInt8(raw48 & 0xFF)))
                            if validCelsiusRange.contains(Double(rawTemp)) {
                                temperatureCelsius = Double(rawTemp)
                            }
                        }
                    case 241:
                        if logicalBlockSize > 0, raw48 > 0 {
                            let product = raw48.multipliedReportingOverflow(by: logicalBlockSize)
                            if !product.overflow {
                                totalBytesWritten = product.partialValue
                            }
                        }
                    default:
                        break
                    }
                }
            }
        }

        let remainingLife = lifeCandidate231 ?? lifeCandidate233 ?? lifeCandidate177
        let percentageUsed = remainingLife.map { max(0, min(100, 100 - $0)) }
        let status = evaluateStatus(
            criticalWarningMask: 0,
            availableSparePercent: nil,
            availableSpareThresholdPercent: nil,
            percentageUsed: percentageUsed,
            mediaErrors: nil,
            ataThresholdExceeded: exceededCondition
        )

        let cleanModel = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanFirmware = firmwareRevision?.trimmingCharacters(in: .whitespacesAndNewlines)
        return PhysicalDiskSMART(
            bsdName: trimmedBSD,
            modelName: cleanModel.isEmpty ? trimmedBSD : cleanModel,
            firmwareRevision: cleanFirmware?.isEmpty == true ? nil : cleanFirmware,
            isInternal: isInternal,
            protocolKind: .ata,
            status: status,
            criticalWarningMask: 0,
            percentageUsed: percentageUsed,
            availableSparePercent: nil,
            availableSpareThresholdPercent: nil,
            totalBytesWritten: totalBytesWritten,
            totalBytesRead: nil,
            powerOnHours: powerOnHours,
            powerCycles: powerCycles,
            unsafeShutdowns: nil,
            mediaErrors: nil,
            temperatureCelsius: temperatureCelsius
        )
    }

    // MARK: - Private IOKit PlugIn Calls

    /// 通过 `NVMeSMARTLib.plugin` 读取指定 `IOBlockStorageDevice` 的 512 字节 NVMe SMART 原始数据。
    private static func readNVMeSMARTBytes(for service: io_service_t) -> Data? {
        guard let userClientUUID = CFUUIDCreateFromString(nil, nvmeUserClientUUIDString as CFString),
              let cfPlugInUUID = CFUUIDCreateFromString(nil, cfPlugInInterfaceUUIDString as CFString),
              let interfaceUUID = CFUUIDCreateFromString(nil, nvmeInterfaceUUIDString as CFString) else {
            return nil
        }

        var plugInPtr: UnsafeMutablePointer<UnsafeMutablePointer<IOCFPlugInInterface>?>?
        var score: Int32 = 0
        let kr = IOCreatePlugInInterfaceForService(service, userClientUUID, cfPlugInUUID, &plugInPtr, &score)
        guard kr == KERN_SUCCESS, let plugInPtr, let plugInVTable = plugInPtr.pointee?.pointee else {
            return nil
        }
        defer { _ = IODestroyPlugInInterface(plugInPtr) }

        var smartRaw: UnsafeMutableRawPointer?
        let hr = withUnsafeMutablePointer(to: &smartRaw) { outPtr in
            plugInVTable.QueryInterface(plugInPtr, CFUUIDGetUUIDBytes(interfaceUUID), outPtr)
        }
        guard hr == S_OK, let smartRaw else { return nil }
        let smartPtr = smartRaw.assumingMemoryBound(to: UnsafeMutablePointer<NVMeSMARTInterfaceVTable>.self)
        defer { _ = smartPtr.pointee.pointee.Release?(smartRaw) }

        guard let readFn = smartPtr.pointee.pointee.SMARTReadData else { return nil }
        var buffer = Data(count: 512)
        let readStatus = buffer.withUnsafeMutableBytes { rawBuf -> IOReturn in
            readFn(smartRaw, rawBuf.baseAddress)
        }
        return readStatus == kIOReturnSuccess ? buffer : nil
    }

    /// 通过 `ATASMARTLib.plugin` 读取指定 `IOBlockStorageDevice` 的 ATA SMART 阈值状态与可选属性表。
    private static func readATASMART(for service: io_service_t) -> (exceededCondition: Bool, attributeTableBytes: Data?)? {
        guard let userClientUUID = CFUUIDCreateFromString(nil, ataUserClientUUIDString as CFString),
              let cfPlugInUUID = CFUUIDCreateFromString(nil, cfPlugInInterfaceUUIDString as CFString),
              let interfaceUUID = CFUUIDCreateFromString(nil, ataInterfaceUUIDString as CFString) else {
            return nil
        }

        var plugInPtr: UnsafeMutablePointer<UnsafeMutablePointer<IOCFPlugInInterface>?>?
        var score: Int32 = 0
        let kr = IOCreatePlugInInterfaceForService(service, userClientUUID, cfPlugInUUID, &plugInPtr, &score)
        guard kr == KERN_SUCCESS, let plugInPtr, let plugInVTable = plugInPtr.pointee?.pointee else {
            return nil
        }
        defer { _ = IODestroyPlugInInterface(plugInPtr) }

        var smartRaw: UnsafeMutableRawPointer?
        let hr = withUnsafeMutablePointer(to: &smartRaw) { outPtr in
            plugInVTable.QueryInterface(plugInPtr, CFUUIDGetUUIDBytes(interfaceUUID), outPtr)
        }
        guard hr == S_OK, let smartRaw else { return nil }
        let ataPtr = smartRaw.assumingMemoryBound(to: UnsafeMutablePointer<IOATASMARTInterface>.self)
        defer { _ = ataPtr.pointee.pointee.Release(smartRaw) }

        var exceeded: DarwinBoolean = false
        guard ataPtr.pointee.pointee.SMARTReturnStatus(smartRaw, &exceeded) == kIOReturnSuccess else {
            return nil
        }
        var ataData = ATASMARTData()
        let readResult = withUnsafeMutablePointer(to: &ataData) { ptr in
            ataPtr.pointee.pointee.SMARTReadData(smartRaw, ptr)
        }
        let tableBytes: Data? = readResult == kIOReturnSuccess
            ? withUnsafeBytes(of: &ataData) { Data($0) }
            : nil
        return (exceeded.boolValue, tableBytes)
    }

    // MARK: - Private IOKit Traversal & Parsing Helpers

    private struct MediaDescendantInfo {
        let properties: [String: Any]
        let nodeName: String?
    }

    private struct DeviceContext {
        let classNames: [String]
        let interconnect: String?
        let interconnectLocation: String?
        let productName: String?
        let firmwareRevision: String?
        let logicalBlockSize: UInt64
    }

    /// 向下有限深度遍历寻找整盘 `IOMedia`（`Whole == true`），自动排除空读卡器槽位。
    private static func inspectWholeMediaDescendant(
        of entry: io_registry_entry_t,
        maxDepth: Int
    ) -> MediaDescendantInfo? {
        guard maxDepth > 0 else { return nil }
        var childIterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(entry, kIOServicePlane, &childIterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(childIterator) }

        var child = IOIteratorNext(childIterator)
        while child != 0 {
            let current = child
            defer {
                IOObjectRelease(current)
                child = IOIteratorNext(childIterator)
            }

            if IOObjectConformsTo(current, "IOMedia") != 0,
               let properties = registryProperties(of: current),
               (properties["Whole"] as? Bool) == true {
                return MediaDescendantInfo(
                    properties: properties,
                    nodeName: registryNodeName(of: current)
                )
            }

            if maxDepth > 1,
               let found = inspectWholeMediaDescendant(of: current, maxDepth: maxDepth - 1) {
                return found
            }
        }
        return nil
    }

    /// 收集当前块设备及其有限深度祖先的类名、总线协议与设备型号/固件元数据（绝不读取序列号）。
    private static func inspectDeviceAndAncestors(
        of service: io_registry_entry_t,
        deviceProperties: [String: Any]
    ) -> DeviceContext {
        var classNames: [String] = []
        var interconnect: String?
        var interconnectLocation: String?
        var productName: String?
        var firmwareRevision: String?
        var logicalBlockSize: UInt64 = 512

        if let selfClass = objectClassName(of: service) {
            classNames.append(selfClass)
        }
        extractMetadata(
            from: deviceProperties,
            interconnect: &interconnect,
            interconnectLocation: &interconnectLocation,
            productName: &productName,
            firmwareRevision: &firmwareRevision,
            logicalBlockSize: &logicalBlockSize
        )

        var current = service
        IOObjectRetain(current)
        defer { IOObjectRelease(current) }

        for _ in 0..<4 {
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent) == KERN_SUCCESS,
                  parent != 0 else {
                break
            }
            IOObjectRelease(current)
            current = parent

            if let className = objectClassName(of: current) {
                classNames.append(className)
            }
            if let props = registryProperties(of: current) {
                extractMetadata(
                    from: props,
                    interconnect: &interconnect,
                    interconnectLocation: &interconnectLocation,
                    productName: &productName,
                    firmwareRevision: &firmwareRevision,
                    logicalBlockSize: &logicalBlockSize
                )
            }
        }

        return DeviceContext(
            classNames: classNames,
            interconnect: interconnect,
            interconnectLocation: interconnectLocation,
            productName: productName,
            firmwareRevision: firmwareRevision,
            logicalBlockSize: logicalBlockSize
        )
    }

    /// 从属性字典安全提取总线协议、产品名、固件版本与逻辑扇区大小，严格跳过任何硬件序列号字段。
    private static func extractMetadata(
        from properties: [String: Any],
        interconnect: inout String?,
        interconnectLocation: inout String?,
        productName: inout String?,
        firmwareRevision: inout String?,
        logicalBlockSize: inout UInt64
    ) {
        if let protocolInfo = properties["Protocol Characteristics"] as? [String: Any] {
            if interconnect == nil {
                interconnect = protocolInfo["Physical Interconnect"] as? String
            }
            if interconnectLocation == nil {
                interconnectLocation = protocolInfo["Physical Interconnect Location"] as? String
            }
        }
        if let deviceInfo = properties["Device Characteristics"] as? [String: Any] {
            if productName == nil,
               let name = (deviceInfo["Product Name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !name.isEmpty {
                productName = name
            }
            if firmwareRevision == nil,
               let rev = (deviceInfo["Product Revision Level"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rev.isEmpty {
                firmwareRevision = rev
            }
            if logicalBlockSize == 512,
               let blockSize = (deviceInfo["Logical Block Size"] as? NSNumber)?.uint64Value,
               blockSize >= 512, blockSize <= 65_536 {
                logicalBlockSize = blockSize
            }
        }
        if logicalBlockSize == 512,
           let blockSize = (properties["Logical Block Size"] as? NSNumber)?.uint64Value,
           blockSize >= 512, blockSize <= 65_536 {
            logicalBlockSize = blockSize
        }
    }

    /// 读取 IOKit 注册表项的属性字典。
    private static func registryProperties(of entry: io_registry_entry_t) -> [String: Any]? {
        var unmanaged: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(entry, &unmanaged, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let properties = unmanaged?.takeRetainedValue() as? [String: Any] else {
            return nil
        }
        return properties
    }

    /// 读取 IOKit 注册表项节点名称。
    private static func registryNodeName(of entry: io_registry_entry_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 128)
        guard IORegistryEntryGetName(entry, &buffer) == KERN_SUCCESS else {
            return nil
        }
        let name = String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// 读取 IOKit 对象类名。
    private static func objectClassName(of object: io_object_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 128)
        guard IOObjectGetClass(object, &buffer) == KERN_SUCCESS else {
            return nil
        }
        let name = String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init), as: UTF8.self)
        return name.isEmpty ? nil : name
    }

    /// 识别并排除 `.dmg` 镜像、RAM Disk 与虚拟块设备。
    private static func isVirtualStorage(
        modelName: String,
        mediaNodeName: String?,
        classNames: [String],
        interconnect: String?
    ) -> Bool {
        if let interconnect, interconnect.localizedCaseInsensitiveContains("Virtual") {
            return true
        }
        let virtualClassKeywords = ["DiskImage", "IOHDIX", "RAMDisk", "VirtualBlockStorage"]
        if classNames.contains(where: { className in
            virtualClassKeywords.contains { className.localizedCaseInsensitiveContains($0) }
        }) {
            return true
        }
        let names = [modelName, mediaNodeName].compactMap { $0 }
        let virtualNameKeywords = ["Disk Image", "Apple UDIF", "RAM Disk"]
        return names.contains(where: { name in
            virtualNameKeywords.contains { name.localizedCaseInsensitiveContains($0) }
        })
    }

    /// 根据互联位置、总线类型及可移除属性判定物理盘为内置或外接。
    private static func resolveIsInternal(
        interconnectLocation: String?,
        interconnect: String?,
        isRemovable: Bool,
        isEjectable: Bool
    ) -> Bool {
        if let location = interconnectLocation {
            if location.localizedCaseInsensitiveContains("Internal") { return true }
            if location.localizedCaseInsensitiveContains("External") { return false }
        }
        if let interconnect {
            let externalBuses = ["USB", "Thunderbolt", "FireWire", "Secure Digital"]
            if externalBuses.contains(where: { interconnect.localizedCaseInsensitiveContains($0) }) {
                return false
            }
        }
        return !isRemovable && !isEjectable
    }

    /// 清洗物理磁盘型号展示名，去除末尾冗余的 ` Media` 后缀。
    private static func normalizedModelName(
        productName: String?,
        mediaNodeName: String?,
        fallbackBSDName: String
    ) -> String {
        if let productName, !productName.isEmpty {
            return productName
        }
        if let node = mediaNodeName, !node.isEmpty {
            if node.hasSuffix(" Media"), node.count > 6 {
                return String(node.dropLast(6))
            }
            return node
        }
        return fallbackBSDName
    }

    /// 从 `Data` 按小端字节序安全解码 128 位无符号整数（拆分为低 64 位与高 64 位）。
    private static func readUInt128LE(_ data: Data, offset: Int) -> (lo: UInt64, hi: UInt64) {
        let lo = readUInt64LE(data, offset: offset)
        let hi = readUInt64LE(data, offset: offset + 8)
        return (lo, hi)
    }

    /// 从 `Data` 按小端字节序逐字节安全解码 64 位无符号整数，避免未对齐内存加载。
    private static func readUInt64LE(_ data: Data, offset: Int) -> UInt64 {
        let base = data.startIndex + offset
        var value: UInt64 = 0
        for byteIndex in 0..<8 {
            value |= UInt64(data[base + byteIndex]) << (byteIndex * 8)
        }
        return value
    }

    /// 从 `Data` 按小端字节序解码 ATA 属性的 48 位原始值。
    private static func readUInt48LE(_ data: Data, offset: Int) -> UInt64 {
        let base = data.startIndex + offset
        var value: UInt64 = 0
        for byteIndex in 0..<6 {
            value |= UInt64(data[base + byteIndex]) << (byteIndex * 8)
        }
        return value
    }

    /// 将 NVMe 128 位数据单元计数（每单元 512,000 字节）转换为精确字节数；高位非零或溢出时返回 `nil`。
    private static func dataUnitsToBytes(lo: UInt64, hi: UInt64) -> UInt64? {
        guard hi == 0 else { return nil }
        let product = lo.multipliedReportingOverflow(by: nvmeDataUnitBytes)
        return product.overflow ? nil : product.partialValue
    }

    /// 校验 128 位计数器的高位与物理合理上限，过滤固件未实现或异常寄存器值。
    private static func boundedCounter(lo: UInt64, hi: UInt64, max: UInt64) -> UInt64? {
        guard hi == 0, lo <= max else { return nil }
        return lo
    }
}
