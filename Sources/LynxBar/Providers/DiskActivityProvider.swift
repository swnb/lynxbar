import Foundation
import IOKit
import IOKit.storage
import os

/// 磁盘活动采集可用性状态。
enum DiskActivityAvailability: Sendable, Equatable {
    /// 正在等待建立首次差值基线。
    case collecting
    /// 已产出真实物理磁盘读写速率与 IOPS。
    case ready
    /// 无法从 IOKit 读取任何物理块设备统计信息。
    case unavailable
}

/// 单块物理磁盘在最近一个采样区间内的读写活动读数。
struct PhysicalDiskActivity: Sendable, Equatable, Identifiable {
    /// BSD 整盘设备名，如 `disk0`、`disk4`。
    let bsdName: String
    /// 面向展示的磁盘名称，如 `APPLE SSD AP0512Z`。
    let name: String
    /// 是否为内置物理磁盘（`false` 表示外接 USB/Thunderbolt 等可移除或外部设备）。
    let isInternal: Bool
    let readBytesPerSecond: Double
    let writeBytesPerSecond: Double
    let readOpsPerSecond: Double
    let writeOpsPerSecond: Double

    var id: String { bsdName }

    /// 当前单盘的读写合并吞吐速率（bytes/s）。
    var totalBytesPerSecond: Double {
        readBytesPerSecond + writeBytesPerSecond
    }
}

/// 系统全部物理磁盘汇总后的实时活动快照。
struct DiskActivitySnapshot: Sendable, Equatable {
    var availability: DiskActivityAvailability = .collecting
    var readBytesPerSecond: Double = 0
    var writeBytesPerSecond: Double = 0
    var readOpsPerSecond: Double = 0
    var writeOpsPerSecond: Double = 0
    var disks: [PhysicalDiskActivity] = []
}

/// 连续两次物理磁盘采样之间的真实字节差，用于区间累计读写统计。
///
/// 读写方向独立判断：若某一方向发生计数器回退则仅该方向置为 `nil`，
/// 不把未知增量伪装成 0；合法的 0 字节增量继续保留以记录有效覆盖时长。
struct DiskTransferDelta: Sendable, Equatable {
    let start: Date
    let end: Date
    let readBytes: UInt64?
    let writeBytes: UInt64?

    var duration: TimeInterval {
        end.timeIntervalSince(start)
    }
}

/// 物理磁盘 I/O 采集（IOKit `IOBlockStorageDriver`）。无状态，线程安全。
///
/// 仅读取公开内核 `Statistics` 字典中的 64 位累计字节与操作计数，无需 root、无需子进程 fork。
/// 挂载的 `.dmg` 磁盘镜像与虚拟盘通过 `IOMedia` 介质属性和父驱动类型过滤，只保留真实物理块设备。
enum DiskActivityProvider {
    /// 单块物理磁盘在某一时刻的原始累计计数器快照。
    struct RawDiskCounter: Sendable, Equatable {
        let bsdName: String
        let name: String
        let isInternal: Bool
        let readBytes: UInt64
        let writeBytes: UInt64
        let readOperations: UInt64
        let writeOperations: UInt64
    }

    /// 单次 IOKit 原始采样结果。
    enum RawSnapshot: Sendable, Equatable {
        case success([RawDiskCounter])
        case unavailable
    }

    /// 两次原始计数对比后产出的实时活动快照与累计字节增量。
    struct Evaluation: Sendable, Equatable {
        let snapshot: DiskActivitySnapshot
        let transferDelta: DiskTransferDelta?
    }

    /// 读取当前系统所有物理块设备的累计读写字节数与 IOPS 计数器。
    static func readCounters() -> RawSnapshot {
        guard let matching = IOServiceMatching("IOBlockStorageDriver") else {
            return .unavailable
        }

        var iterator: io_iterator_t = 0
        let status = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator)
        guard status == KERN_SUCCESS else {
            Log.sampling.debug("IOBlockStorageDriver lookup failed with status \(status, privacy: .public)")
            return .unavailable
        }
        defer { IOObjectRelease(iterator) }

        var countersByBSDName: [String: RawDiskCounter] = [:]
        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer {
                IOObjectRelease(service)
                service = IOIteratorNext(iterator)
            }

            guard let driverProperties = registryProperties(of: service),
                  let mediaInfo = inspectWholeMediaChild(of: service) else {
                continue
            }

            let ancestorContext = inspectAncestors(of: service)
            guard let counter = parseDriverSample(
                driverProperties: driverProperties,
                mediaProperties: mediaInfo.properties,
                mediaNodeName: mediaInfo.nodeName,
                ancestorClassNames: ancestorContext.classNames,
                ancestorInterconnect: ancestorContext.interconnect,
                ancestorInterconnectLocation: ancestorContext.interconnectLocation,
                ancestorProductName: ancestorContext.productName
            ) else {
                continue
            }

            countersByBSDName[counter.bsdName] = counter
        }

        guard !countersByBSDName.isEmpty else {
            return .unavailable
        }
        let sorted = countersByBSDName.values.sorted { lhs, rhs in
            if lhs.isInternal != rhs.isInternal { return lhs.isInternal }
            return lhs.bsdName.localizedStandardCompare(rhs.bsdName) == .orderedAscending
        }
        return .success(sorted)
    }

    /// 纯函数：从单个 `IOBlockStorageDriver` 及其子 `IOMedia` 属性字典解析物理磁盘原始计数。
    ///
    /// 返回 `nil` 表示该驱动缺少有效统计字典、无整盘 `BSD Name`，或属于虚拟镜像（如 `.dmg` / RAM disk）。
    static func parseDriverSample(
        driverProperties: [String: Any],
        mediaProperties: [String: Any],
        mediaNodeName: String? = nil,
        ancestorClassNames: [String] = [],
        ancestorInterconnect: String? = nil,
        ancestorInterconnectLocation: String? = nil,
        ancestorProductName: String? = nil
    ) -> RawDiskCounter? {
        guard let statistics = driverProperties["Statistics"] as? [String: Any] else {
            return nil
        }

        let isWhole = (mediaProperties["Whole"] as? Bool) ?? true
        guard isWhole,
              let bsdName = (mediaProperties["BSD Name"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !bsdName.isEmpty else {
            return nil
        }

        let candidateName = normalizedDiskName(
            ancestorProductName: ancestorProductName,
            mediaNodeName: mediaNodeName,
            fallbackBSDName: bsdName
        )
        if isVirtualStorage(
            diskName: candidateName,
            mediaNodeName: mediaNodeName,
            ancestorClassNames: ancestorClassNames,
            interconnect: ancestorInterconnect
        ) {
            return nil
        }

        guard let readBytes = unsignedInt64(statistics["Bytes (Read)"]),
              let writeBytes = unsignedInt64(statistics["Bytes (Write)"]),
              let readOperations = unsignedInt64(statistics["Operations (Read)"]),
              let writeOperations = unsignedInt64(statistics["Operations (Write)"]) else {
            return nil
        }

        let isRemovable = (mediaProperties["Removable"] as? Bool) ?? false
        let isEjectable = (mediaProperties["Ejectable"] as? Bool) ?? false
        let isInternal = resolveIsInternal(
            interconnectLocation: ancestorInterconnectLocation,
            interconnect: ancestorInterconnect,
            isRemovable: isRemovable,
            isEjectable: isEjectable
        )

        return RawDiskCounter(
            bsdName: bsdName,
            name: candidateName,
            isInternal: isInternal,
            readBytes: readBytes,
            writeBytes: writeBytes,
            readOperations: readOperations,
            writeOperations: writeOperations
        )
    }

    /// 纯函数：根据相邻两次物理磁盘累计计数与真实采样时间间隔，计算总速率、单盘明细及区间字节增量。
    ///
    /// - 首次调用或 `previousAt` 无效时返回 `.collecting`，不输出虚假 0 速率或开机累计尖峰。
    /// - 热插拔新增磁盘仅参与下一次差值；单盘计数器回退时忽略该方向增量而不污染总计。
    static func evaluate(
        current: [RawDiskCounter],
        currentAt: Date,
        previous: [String: RawDiskCounter],
        previousAt: Date?
    ) -> Evaluation {
        guard !current.isEmpty else {
            return Evaluation(
                snapshot: DiskActivitySnapshot(availability: .unavailable),
                transferDelta: nil
            )
        }
        guard let previousAt,
              !previous.isEmpty else {
            return Evaluation(
                snapshot: DiskActivitySnapshot(
                    availability: .collecting,
                    disks: current.map {
                        PhysicalDiskActivity(
                            bsdName: $0.bsdName,
                            name: $0.name,
                            isInternal: $0.isInternal,
                            readBytesPerSecond: 0,
                            writeBytesPerSecond: 0,
                            readOpsPerSecond: 0,
                            writeOpsPerSecond: 0
                        )
                    }
                ),
                transferDelta: nil
            )
        }

        let elapsed = currentAt.timeIntervalSince(previousAt)
        guard elapsed.isFinite, elapsed > 0 else {
            return Evaluation(
                snapshot: DiskActivitySnapshot(availability: .collecting),
                transferDelta: nil
            )
        }

        var totalReadBytes: UInt64 = 0
        var totalWriteBytes: UInt64 = 0
        var totalReadOps: UInt64 = 0
        var totalWriteOps: UInt64 = 0
        var hasValidReadDelta = false
        var hasValidWriteDelta = false
        var matchedAnyDisk = false
        var perDisk: [PhysicalDiskActivity] = []

        for counter in current {
            guard let prior = previous[counter.bsdName] else {
                // 新接入的物理盘本轮先建基线，先展示 0 速率占位而不伪造突刺。
                perDisk.append(PhysicalDiskActivity(
                    bsdName: counter.bsdName,
                    name: counter.name,
                    isInternal: counter.isInternal,
                    readBytesPerSecond: 0,
                    writeBytesPerSecond: 0,
                    readOpsPerSecond: 0,
                    writeOpsPerSecond: 0
                ))
                continue
            }

            matchedAnyDisk = true
            let readByteDelta = counter.readBytes >= prior.readBytes
                ? counter.readBytes - prior.readBytes
                : nil
            let writeByteDelta = counter.writeBytes >= prior.writeBytes
                ? counter.writeBytes - prior.writeBytes
                : nil
            let readOpDelta = counter.readOperations >= prior.readOperations
                ? counter.readOperations - prior.readOperations
                : nil
            let writeOpDelta = counter.writeOperations >= prior.writeOperations
                ? counter.writeOperations - prior.writeOperations
                : nil

            if let readByteDelta {
                let sum = totalReadBytes.addingReportingOverflow(readByteDelta)
                if !sum.overflow {
                    totalReadBytes = sum.partialValue
                    hasValidReadDelta = true
                }
            }
            if let writeByteDelta {
                let sum = totalWriteBytes.addingReportingOverflow(writeByteDelta)
                if !sum.overflow {
                    totalWriteBytes = sum.partialValue
                    hasValidWriteDelta = true
                }
            }
            if let readOpDelta {
                let sum = totalReadOps.addingReportingOverflow(readOpDelta)
                if !sum.overflow {
                    totalReadOps = sum.partialValue
                }
            }
            if let writeOpDelta {
                let sum = totalWriteOps.addingReportingOverflow(writeOpDelta)
                if !sum.overflow {
                    totalWriteOps = sum.partialValue
                }
            }

            perDisk.append(PhysicalDiskActivity(
                bsdName: counter.bsdName,
                name: counter.name,
                isInternal: counter.isInternal,
                readBytesPerSecond: readByteDelta.map { Double($0) / elapsed } ?? 0,
                writeBytesPerSecond: writeByteDelta.map { Double($0) / elapsed } ?? 0,
                readOpsPerSecond: readOpDelta.map { Double($0) / elapsed } ?? 0,
                writeOpsPerSecond: writeOpDelta.map { Double($0) / elapsed } ?? 0
            ))
        }

        guard matchedAnyDisk else {
            return Evaluation(
                snapshot: DiskActivitySnapshot(availability: .collecting, disks: perDisk),
                transferDelta: nil
            )
        }

        let transferDelta: DiskTransferDelta?
        if hasValidReadDelta || hasValidWriteDelta {
            transferDelta = DiskTransferDelta(
                start: previousAt,
                end: currentAt,
                readBytes: hasValidReadDelta ? totalReadBytes : nil,
                writeBytes: hasValidWriteDelta ? totalWriteBytes : nil
            )
        } else {
            transferDelta = nil
        }

        let snapshot = DiskActivitySnapshot(
            availability: .ready,
            readBytesPerSecond: hasValidReadDelta ? Double(totalReadBytes) / elapsed : 0,
            writeBytesPerSecond: hasValidWriteDelta ? Double(totalWriteBytes) / elapsed : 0,
            readOpsPerSecond: Double(totalReadOps) / elapsed,
            writeOpsPerSecond: Double(totalWriteOps) / elapsed,
            disks: perDisk
        )
        return Evaluation(snapshot: snapshot, transferDelta: transferDelta)
    }

    // MARK: - Private IOKit Traversal Helpers

    private struct MediaChildInfo {
        let properties: [String: Any]
        let nodeName: String?
    }

    private struct AncestorContext {
        let classNames: [String]
        let interconnect: String?
        let interconnectLocation: String?
        let productName: String?
    }

    /// 查找 `IOBlockStorageDriver` 下属的整盘 `IOMedia` 子节点，读取其属性字典与节点名。
    private static func inspectWholeMediaChild(of service: io_registry_entry_t) -> MediaChildInfo? {
        var childIterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(service, kIOServicePlane, &childIterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(childIterator) }

        var child = IOIteratorNext(childIterator)
        while child != 0 {
            defer {
                IOObjectRelease(child)
                child = IOIteratorNext(childIterator)
            }
            guard IOObjectConformsTo(child, "IOMedia") != 0,
                  let properties = registryProperties(of: child) else {
                continue
            }
            if (properties["Whole"] as? Bool) == true {
                return MediaChildInfo(
                    properties: properties,
                    nodeName: registryNodeName(of: child)
                )
            }
        }
        return nil
    }

    /// 向上遍历有限深度祖先节点，收集驱动类名与 `Protocol/Device Characteristics`，用于识别虚拟磁盘与内外置属性。
    private static func inspectAncestors(of service: io_registry_entry_t) -> AncestorContext {
        var classNames: [String] = []
        var interconnect: String?
        var interconnectLocation: String?
        var productName: String?

        var current = service
        IOObjectRetain(current)
        defer { IOObjectRelease(current) }

        for _ in 0..<6 {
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
                if let protocolInfo = props["Protocol Characteristics"] as? [String: Any] {
                    if interconnect == nil {
                        interconnect = protocolInfo["Physical Interconnect"] as? String
                    }
                    if interconnectLocation == nil {
                        interconnectLocation = protocolInfo["Physical Interconnect Location"] as? String
                    }
                }
                if productName == nil,
                   let deviceInfo = props["Device Characteristics"] as? [String: Any] {
                    productName = (deviceInfo["Product Name"] as? String)?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }

        return AncestorContext(
            classNames: classNames,
            interconnect: interconnect,
            interconnectLocation: interconnectLocation,
            productName: productName
        )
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

    /// 读取 IOKit 注册表项节点名称（如 `APPLE SSD AP0512Z Media`）。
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

    /// 识别并排除挂载的 `.dmg` 磁盘镜像、RAM Disk 与虚拟块设备。
    private static func isVirtualStorage(
        diskName: String,
        mediaNodeName: String?,
        ancestorClassNames: [String],
        interconnect: String?
    ) -> Bool {
        if let interconnect,
           interconnect.localizedCaseInsensitiveContains("Virtual") {
            return true
        }
        let virtualClassKeywords = ["DiskImage", "IOHDIX", "RAMDisk", "VirtualBlockStorage"]
        if ancestorClassNames.contains(where: { className in
            virtualClassKeywords.contains { className.localizedCaseInsensitiveContains($0) }
        }) {
            return true
        }
        let namesToCheck = [diskName, mediaNodeName].compactMap { $0 }
        let virtualNameKeywords = ["Disk Image", "Apple UDIF", "RAM Disk"]
        return namesToCheck.contains(where: { name in
            virtualNameKeywords.contains { name.localizedCaseInsensitiveContains($0) }
        })
    }

    /// 判断物理盘是内置还是外接。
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

    /// 清洗物理磁盘展示名称（去掉常见末尾 ` Media` 冗余词）。
    private static func normalizedDiskName(
        ancestorProductName: String?,
        mediaNodeName: String?,
        fallbackBSDName: String
    ) -> String {
        if let product = ancestorProductName, !product.isEmpty {
            return product
        }
        if let node = mediaNodeName, !node.isEmpty {
            if node.hasSuffix(" Media"), node.count > 6 {
                return String(node.dropLast(6))
            }
            return node
        }
        return fallbackBSDName
    }

    /// 安全解析 IOKit 统计字典中的非负 64 位整数。
    private static func unsignedInt64(_ raw: Any?) -> UInt64? {
        if let number = raw as? UInt64 { return number }
        if let number = raw as? Int64, number >= 0 { return UInt64(number) }
        if let number = raw as? Int, number >= 0 { return UInt64(number) }
        if let number = raw as? NSNumber {
            let value = number.int64Value
            if value >= 0 { return UInt64(value) }
            return number.uint64Value
        }
        return nil
    }
}
