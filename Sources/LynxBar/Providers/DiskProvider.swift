import AppKit
import Darwin
import Foundation

/// 单个挂载卷的容量与硬件属性元数据。
struct DiskVolume: Sendable, Identifiable {
    /// 物理设备路径，如 `/dev/disk3s1s1`。
    let device: String
    /// 系统本地化卷名；根卷通常为 “Macintosh HD”。
    let name: String
    /// 挂载点，如 `/`。
    let mountPoint: String
    /// 文件系统类型，如 `apfs`。
    let fileSystem: String
    let totalBytes: UInt64
    let freeBytes: UInt64
    /// 是否内置卷（来自 `URLResourceKey.volumeIsInternalKey`）；未知时为 `nil`。
    let isInternal: Bool?
    /// 是否为允许用户安全弹出的外接/可移除卷（根卷 `/` 与 `/System/Volumes/*` 强制为 `false`）。
    let isEjectable: Bool
    /// 是否为用户可浏览卷（排除内核 `MNT_DONTBROWSE` 固件/系统分区，根卷 `/` 始终为 `true`）。
    let isBrowsable: Bool
    /// macOS 面向重要用途的可用容量（含 APFS 可清除空间，与 Finder 显示口径一致）。
    let importantUsageAvailableBytes: UInt64?

    /// 构造挂载卷元数据；新增硬件与 APFS 扩展字段均带安全默认值以兼容存量调用。
    init(
        device: String,
        name: String,
        mountPoint: String,
        fileSystem: String,
        totalBytes: UInt64,
        freeBytes: UInt64,
        isInternal: Bool? = nil,
        isEjectable: Bool = false,
        isBrowsable: Bool = true,
        importantUsageAvailableBytes: UInt64? = nil
    ) {
        self.device = device
        self.name = name
        self.mountPoint = mountPoint
        self.fileSystem = fileSystem
        self.totalBytes = totalBytes
        self.freeBytes = freeBytes
        self.isInternal = isInternal
        self.isEjectable = DiskVolumeActions.canEject(
            mountPoint: mountPoint,
            isEjectable: isEjectable
        )
        self.isBrowsable = isBrowsable
        self.importantUsageAvailableBytes = importantUsageAvailableBytes
    }

    var usedBytes: UInt64 { totalBytes > freeBytes ? totalBytes - freeBytes : 0 }
    var usage: Double { totalBytes > 0 ? Double(usedBytes) / Double(totalBytes) : 0 }
    var id: String { mountPoint }

    /// 相比 `statfs.f_bavail`，macOS APFS 可清除空间（Purgeable）带来的额外可用余量；仅当差值 >= 1 GiB 时返回。
    var purgeableHintBytes: UInt64? {
        guard let importantUsageAvailableBytes,
              importantUsageAvailableBytes > freeBytes else {
            return nil
        }
        let delta = importantUsageAvailableBytes - freeBytes
        return delta >= 1_073_741_824 ? delta : nil
    }
}

struct DiskSnapshot: Sendable {
    var volumes: [DiskVolume] = []
    /// 用户可行动的主存储口径始终来自根挂载卷，避免 APFS 共享容器重复相加。
    var primaryVolume: DiskVolume?
    var totalUsed: UInt64 = 0
    var totalCapacity: UInt64 = 0
    /// 支持 SMART 的真实物理磁盘寿命与硬件健康快照，随低频磁盘容量采样一并更新。
    var smartDisks: [PhysicalDiskSMART] = []
    var usage: Double { totalCapacity > 0 ? Double(totalUsed) / Double(totalCapacity) : 0 }

    /// 优先返回内置主物理盘的 SMART 快照，无内置盘时回退首块支持 SMART 的物理盘。
    var primarySMARTDisk: PhysicalDiskSMART? {
        smartDisks.first(where: \.isInternal) ?? smartDisks.first
    }
}

/// 卷安全弹出动作失败原因。
enum DiskVolumeActionError: Error, Equatable, Sendable {
    /// 目标卷属于系统根卷或不可弹出卷，被安全边界拒绝。
    case notEjectable
    /// 系统弹出失败（例如卷上仍有文件被占用）。
    case ejectFailed(String)
}

/// 磁盘卷与废纸篓的轻量系统动作边界（零目录遍历、零 TCC 权限弹窗、严格防护系统卷与符号链接绕过）。
enum DiskVolumeActions {
    /// 校验挂载点路径是否允许安全弹出：强制绝对路径，大小写不敏感拒绝根目录 `/`、`/System` 及 `/System/Volumes/*`。
    static func canEject(mountPoint: String, isEjectable: Bool) -> Bool {
        guard isEjectable else { return false }
        let trimmed = mountPoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.hasPrefix("/") else { return false }
        let normalized = (trimmed as NSString).standardizingPath
        guard normalized.hasPrefix("/"), normalized != "/" else { return false }
        let lowered = normalized.lowercased()
        if lowered == "/system"
            || lowered == "/system/volumes"
            || lowered.hasPrefix("/system/volumes/") {
            return false
        }
        return true
    }

    /// 在 Finder 中直接打开指定挂载卷根目录。
    @MainActor
    static func revealInFinder(mountPoint: String) {
        let trimmed = mountPoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: trimmed))
    }

    /// 通过 Finder 打开当前用户废纸篓窗口，不遍历 `~/.Trash` 内容，避免触发 macOS TCC 权限弹窗。
    @MainActor
    static func openTrash() {
        guard let trashURL = FileManager.default.urls(
            for: .trashDirectory,
            in: .userDomainMask
        ).first else {
            return
        }
        NSWorkspace.shared.open(trashURL)
    }

    /// 在后台线程安全卸载并弹出外接可移除卷：先规范化并解析符号链接，二次校验系统卷边界与实时 `URLResourceValues` 后再执行弹出。
    static func eject(
        mountPoint: String,
        isEjectable: Bool
    ) async -> Result<Void, DiskVolumeActionError> {
        guard canEject(mountPoint: mountPoint, isEjectable: isEjectable) else {
            return .failure(.notEjectable)
        }
        let trimmed = mountPoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = (trimmed as NSString).standardizingPath
        let resolvedURL = URL(fileURLWithPath: normalized).resolvingSymlinksInPath()
        guard canEject(mountPoint: resolvedURL.path, isEjectable: isEjectable) else {
            return .failure(.notEjectable)
        }

        return await Task.detached(priority: .userInitiated) {
            let values = try? resolvedURL.resourceValues(forKeys: [
                .volumeIsRootFileSystemKey,
                .volumeIsEjectableKey,
                .volumeIsRemovableKey,
            ])
            let isRootFS = values?.volumeIsRootFileSystem ?? true
            let liveEjectable = (values?.volumeIsEjectable ?? false)
                || (values?.volumeIsRemovable ?? false)
            guard !isRootFS, liveEjectable else {
                return .failure(.notEjectable)
            }
            do {
                try NSWorkspace.shared.unmountAndEjectDevice(at: resolvedURL)
                return .success(())
            } catch {
                return .failure(.ejectFailed(error.localizedDescription))
            }
        }.value
    }
}

/// 磁盘容量采集（getmntinfo + URL 卷属性）。无状态，线程安全。
enum DiskProvider {
    /// 真实文件系统白名单；排除 devfs / autofs / 虚拟挂载等。
    private static let realFileSystems: Set<String> = [
        "apfs", "hfs", "msdos", "exfat", "ntfs", "ufsd_NTFS", "apfs_mutex",
    ]

    /// 采集当前挂载的真实磁盘卷容量、内置/可弹出属性及 APFS 重要用途可用空间。
    static func sample() -> DiskSnapshot {
        var snapshot = DiskSnapshot()
        var buffer: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&buffer, MNT_WAIT)
        guard count > 0, let buffer else { return snapshot }

        // 明细只按设备路径去重；摘要在循环后固定选择根卷，避免 APFS 共享容量相加。
        var seenDevices = Set<String>()
        for index in 0..<Int(count) {
            let info = buffer[index]
            let fileSystem = cString(from: info.f_fstypename, capacity: 16)
            guard realFileSystems.contains(fileSystem) else { continue }

            let device = cString(from: info.f_mntfromname, capacity: 1024)
            guard !device.isEmpty, !seenDevices.contains(device) else { continue }
            seenDevices.insert(device)

            let mountPoint = cString(from: info.f_mntonname, capacity: 1024)
            let blockSize = UInt64(info.f_bsize)
            let total = UInt64(info.f_blocks) * blockSize
            let free = UInt64(info.f_bavail) * blockSize

            let mountURL = URL(fileURLWithPath: mountPoint)
            let resourceValues = try? mountURL.resourceValues(forKeys: [
                .volumeIsInternalKey,
                .volumeIsEjectableKey,
                .volumeIsRemovableKey,
                .volumeAvailableCapacityForImportantUsageKey,
            ])
            let isInternal = resourceValues?.volumeIsInternal
            let rawEjectable = (resourceValues?.volumeIsEjectable ?? false)
                || (resourceValues?.volumeIsRemovable ?? false)
            let importantAvailable = resourceValues?.volumeAvailableCapacityForImportantUsage
                .flatMap { $0 >= 0 ? UInt64($0) : nil }

            let isBrowsable = mountPoint == "/" || (info.f_flags & UInt32(MNT_DONTBROWSE)) == 0
            let volume = DiskVolume(
                device: device,
                name: FileManager.default.displayName(atPath: mountPoint),
                mountPoint: mountPoint,
                fileSystem: fileSystem,
                totalBytes: total,
                freeBytes: free,
                isInternal: isInternal,
                isEjectable: rawEjectable,
                isBrowsable: isBrowsable,
                importantUsageAvailableBytes: importantAvailable
            )
            snapshot.volumes.append(volume)
        }
        snapshot.volumes.sort { $0.mountPoint < $1.mountPoint }
        snapshot.primaryVolume = snapshot.volumes.first { $0.mountPoint == "/" }
            ?? snapshot.volumes.first
        snapshot.totalCapacity = snapshot.primaryVolume?.totalBytes ?? 0
        snapshot.totalUsed = snapshot.primaryVolume?.usedBytes ?? 0
        snapshot.smartDisks = DiskSMARTProvider.sample()
        return snapshot
    }

    /// 读取 statfs 固定长度字符数组字段为 String。字段是 let，用传值 + 指针重绑定。
    private static func cString<T>(from field: T, capacity: Int) -> String {
        withUnsafePointer(to: field) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: capacity) {
                String(cString: $0)
            }
        }
    }
}
