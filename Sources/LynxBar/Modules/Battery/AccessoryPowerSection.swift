import SwiftUI

/// Battery 详情的独立只读外设区域。采样生命周期由外部 demand 协调器拥有，View
/// 重建不会创建扫描。来源与观察时间可见；过期/断连/无值只显示状态而非旧百分比。
struct AccessoryPowerSection: View {
    @ObservedObject var viewModel: AccessoryPowerViewModel
    var onOpenSettings: (() -> Void)? = nil

    var body: some View {
        V2Card {
            VStack(spacing: Theme.Spacing.small) {
                HStack(spacing: Theme.Spacing.small) {
                    Image(systemName: "bolt.batteryblock")
                        .foregroundStyle(Theme.battery)
                        .accessibilityHidden(true)
                    Text("Accessory batteries")
                        .font(Theme.Font.caption.weight(.semibold))
                    Spacer()
                    Text(statusLabel)
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.secondaryInk)
                    CompactRefreshButton(
                        isRefreshing: false,
                        hasError: false,
                        tint: Theme.battery,
                        accessibilityLabel: NSLocalizedString("Refresh accessory batteries", comment: ""),
                        helpText: NSLocalizedString("Refresh accessory batteries now", comment: ""),
                        action: { viewModel.refreshNow() }
                    )
                }

                if viewModel.snapshot.records.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(emptyDetail)
                            .font(Theme.Font.caption)
                            .foregroundStyle(Theme.secondaryInk)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                        if let onOpenSettings {
                            LynxActionPillButton(
                                title: "Configure in Settings",
                                tint: Theme.selection,
                                action: onOpenSettings
                            )
                        }
                    }
                } else {
                    VStack(spacing: Theme.Spacing.small) {
                        ForEach(Array(viewModel.snapshot.records.enumerated()), id: \.element.id) { index, record in
                            if index > 0 {
                                Divider().overlay(Theme.divider)
                            }
                            AccessoryPowerRow(record: record)
                        }
                    }
                }

                if let pairedHint = pairedAppleDeviceHint {
                    Divider().overlay(Theme.divider)
                    Text(pairedHint)
                        .font(Theme.Font.micro)
                        .foregroundStyle(Theme.mutedInk)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(Theme.Spacing.medium)
        }
    }

    /// 计算区块右上角摘要：有已发现设备时优先展示数量，空列表时展示蓝牙或扫描状态。
    private var statusLabel: String {
        let count = viewModel.snapshot.records.count
        if count == 1 {
            return NSLocalizedString("1 device", comment: "")
        }
        if count > 1 {
            return String(format: NSLocalizedString("%lld devices", comment: ""), count)
        }
        if viewModel.snapshot.sourceAvailability[.systemBluetooth] == .bluetoothPoweredOff {
            return NSLocalizedString("Bluetooth off", comment: "")
        }
        switch viewModel.snapshot.sourceAvailability[.standardBLE] {
        case .permissionDenied: return NSLocalizedString("Bluetooth denied", comment: "")
        case .bluetoothPoweredOff: return NSLocalizedString("Bluetooth off", comment: "")
        case .scanning: return NSLocalizedString("Scanning", comment: "")
        default:
            return String(format: NSLocalizedString("%lld devices", comment: ""), count)
        }
    }

    /// 空列表时按来源状态给出准确提示文案。
    private var emptyDetail: String {
        if viewModel.snapshot.sourceAvailability[.systemBluetooth] == .bluetoothPoweredOff {
            return NSLocalizedString("Bluetooth is off.", comment: "")
        }
        switch viewModel.snapshot.sourceAvailability[.standardBLE] {
        case .permissionNotDetermined:
            return NSLocalizedString("Waiting for Bluetooth permission.", comment: "")
        case .permissionDenied:
            return NSLocalizedString("Bluetooth permission denied; system accessories remain separate.", comment: "")
        case .bluetoothPoweredOff:
            return NSLocalizedString("Bluetooth is off.", comment: "")
        case .scanning:
            return NSLocalizedString("Looking for connected accessories and Battery Service devices…", comment: "")
        case .discoveryFailed:
            return NSLocalizedString("Discovery failed", comment: "")
        default:
            return NSLocalizedString("No connected Bluetooth, HID, or controller battery was detected.", comment: "")
        }
    }

    /// 当用户开启了 iPhone/iPad 发现但当前未检测到可达设备时，给出清晰前提提示。
    private var pairedAppleDeviceHint: String? {
        guard let availability = viewModel.snapshot.sourceAvailability[.pairedAppleDevice],
              availability != .optedOut else {
            return nil
        }
        let hasPairedRecord = viewModel.snapshot.records.contains {
            $0.identity.source == .pairedAppleDevice && $0.availability == .available
        }
        guard !hasPairedRecord else { return nil }
        if availability == .unsupported {
            return NSLocalizedString("iPhone/iPad discovery is unavailable on this macOS build.", comment: "")
        }
        return NSLocalizedString("iPhone/iPad: connect via USB & Trust, or enable \"Show this iPhone when on Wi-Fi\" in Finder.", comment: "")
    }
}

/// 独立行的格式化属性也供聚焦回归检查，确保可见与 AX 的分部状态保持一致。
struct AccessoryPowerRow: View {
    let record: AccessoryPowerRecord

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xSmall) {
            HStack(spacing: 6) {
                Image(systemName: record.category.symbolName)
                    .font(Theme.Font.caption.weight(.semibold))
                    .foregroundStyle(record.availability == .available ? Theme.battery : Theme.secondaryInk)
                    .frame(width: 16)
                    .accessibilityHidden(true)
                Text(record.displayName)
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                Spacer(minLength: Theme.Spacing.small)
                if record.availability == .available,
                   record.parts.count == 1,
                   let single = record.parts.first {
                    singlePartBadge(single)
                }
            }
            .font(Theme.Font.caption.weight(.medium))

            if record.availability == .available, record.parts.count > 1 {
                HStack(spacing: 8) {
                    ForEach(record.parts) { part in
                        multiPartPill(part)
                    }
                    Spacer(minLength: 0)
                }
            } else if record.availability != .available || record.parts.isEmpty {
                Text(availabilityLabel)
                    .foregroundStyle(Theme.secondaryInk)
                    .font(Theme.Font.caption)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack {
                Text(sourceLabel)
                Spacer(minLength: Theme.Spacing.small)
                if let observedAt = record.observedAt {
                    Text(observedAt, style: .time)
                } else {
                    Text("Not yet observed")
                }
            }
            .font(Theme.Font.micro)
            .foregroundStyle(Theme.secondaryInk)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
        .help(accessibilityLabel)
    }

    /// 渲染单主体设备的紧凑百分比与充电徽标。
    private func singlePartBadge(_ part: AccessoryBatteryPart) -> some View {
        HStack(spacing: 3) {
            if part.chargeState == .charging {
                Image(systemName: "bolt.fill")
                    .font(Theme.Font.micro.weight(.semibold))
                    .foregroundStyle(Theme.health)
                    .accessibilityHidden(true)
            }
            Text(Formatters.percent(part.level))
                .monospacedDigit()
                .font(Theme.Font.caption.weight(.semibold))
                .foregroundStyle(partColor(for: part))
        }
    }

    /// 渲染 AirPods 等多分部设备的单项徽章（左侧 / 右侧 / 充电盒）。
    private func multiPartPill(_ part: AccessoryBatteryPart) -> some View {
        HStack(spacing: 4) {
            Text(partLabel(part.kind))
                .foregroundStyle(Theme.secondaryInk)
            if part.chargeState == .charging {
                Image(systemName: "bolt.fill")
                    .font(Theme.Font.micro.weight(.semibold))
                    .foregroundStyle(Theme.health)
                    .accessibilityHidden(true)
            }
            Text(Formatters.percent(part.level))
                .monospacedDigit()
                .fontWeight(.semibold)
                .foregroundStyle(partColor(for: part))
        }
        .font(Theme.Font.micro)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Theme.raisedStrong)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
    }

    /// 根据电量和充电状态选择语义颜色（低电 ≤ 20% 警示，充电中健康绿，其余电池主题色）。
    private func partColor(for part: AccessoryBatteryPart) -> Color {
        if part.chargeState == .charging { return Theme.health }
        if part.level <= 0.20 { return Theme.warning }
        return Theme.battery
    }

    var partsLabel: String {
        guard record.availability == .available, !record.parts.isEmpty else {
            return availabilityLabel
        }
        return record.parts.map {
            "\(partLabel($0.kind)) \(Formatters.percent($0.level)) · \(chargeLabel($0.chargeState))"
        }.joined(separator: " · ")
    }

    var accessibilityLabel: String {
        let detail = record.availability == .available
            ? record.parts.map {
                "\(partLabel($0.kind)), \(Formatters.percent($0.level)), \(chargeLabel($0.chargeState))"
            }.joined(separator: ", ")
            : availabilityLabel
        let time = record.observedAt?.formatted(date: .numeric, time: .standard)
            ?? NSLocalizedString("Not yet observed", comment: "")
        return "\(record.displayName), \(sourceLabel), \(detail), \(time)"
    }

    private func chargeLabel(_ state: AccessoryChargeState) -> String {
        switch state {
        case .charging: return NSLocalizedString("Charging", comment: "")
        case .full: return NSLocalizedString("Full", comment: "")
        case .discharging: return NSLocalizedString("Discharging", comment: "")
        case .unknown: return NSLocalizedString("Charge state unknown", comment: "")
        }
    }

    private var sourceLabel: String {
        switch record.identity.source {
        case .systemBluetooth: return NSLocalizedString("macOS Bluetooth", comment: "")
        case .hid: return NSLocalizedString("macOS HID", comment: "")
        case .gameController: return NSLocalizedString("Game Controller", comment: "")
        case .standardBLE: return NSLocalizedString("Standard BLE Battery Service", comment: "")
        case .pairedAppleDevice: return NSLocalizedString("iPhone / iPad (USB / Wi-Fi)", comment: "")
        }
    }

    private var availabilityLabel: String {
        switch record.availability {
        case .available, .batteryUnavailable:
            return NSLocalizedString("Battery unavailable", comment: "")
        case .stale: return NSLocalizedString("Stale", comment: "")
        case .disconnected: return NSLocalizedString("Disconnected", comment: "")
        case .permissionNotDetermined:
            return NSLocalizedString("Permission not determined", comment: "")
        case .permissionDenied: return NSLocalizedString("Permission denied", comment: "")
        case .bluetoothPoweredOff: return NSLocalizedString("Bluetooth off", comment: "")
        case .unsupported: return NSLocalizedString("Unsupported", comment: "")
        case .discoveryFailed: return NSLocalizedString("Discovery failed", comment: "")
        case .optedOut: return NSLocalizedString("Off", comment: "")
        case .scanning: return NSLocalizedString("Scanning", comment: "")
        }
    }

    private func partLabel(_ part: AccessoryBatteryPartKind) -> String {
        switch part {
        case .main: return NSLocalizedString("Main", comment: "")
        case .left: return NSLocalizedString("Left", comment: "")
        case .right: return NSLocalizedString("Right", comment: "")
        case .case: return NSLocalizedString("Case", comment: "")
        }
    }
}
