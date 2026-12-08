import CoreGraphics
import Foundation

struct DisplayEntry: Codable {
    let id: UInt32
    let builtin: Bool
    let main: Bool
    let sidecar: Bool
    /// 在 --ignore-display 列表里，不计入其他显示器
    let ignored: Bool
    /// 虚拟屏：本程序创建的虚拟屏，或无显示器时系统自建的占位屏（'unkn'/'virt'）
    let virtual: Bool
    let vendor: UInt32
    let model: UInt32
    let width: Int
    let height: Int
}

/// 显示器快照。physical 指除随航以外的显示器数量（外接屏、内建屏、其他虚拟屏）。
struct DisplaySnapshot: Codable {
    let online: Int
    /// SidecarDisplayManager.connectedDevices 报告的连接数
    let sidecarConnected: Int
    /// 按 vendor/model 识别出的随航屏数量
    let sidecarDisplays: Int
    let physical: Int
    let displays: [DisplayEntry]
}

enum Displays {
    /// 随航屏在 CoreGraphics 中的 vendor/model 是 FourCC 'aapl' / 'iPad'（macOS 26 实测）。
    static let sidecarVendor: UInt32 = 0x6161_706C // 'aapl'
    static let sidecarModel: UInt32 = 0x6950_6164  // 'iPad'
    /// 没有任何显示器时 macOS 自建的占位屏 'unkn' / 'virt'（macOS 26 实测）
    static let placeholderVendor: UInt32 = 0x756E_6B6E
    static let placeholderModel: UInt32 = 0x7669_7274

    /// 不计入其他显示器的 vendor:model，例如无头 Mac 在屏幕共享时出现的虚拟屏。
    /// 由 --ignore-display 在启动时设置。
    nonisolated(unsafe) static var ignored: Set<UInt64> = []

    static func key(_ vendor: UInt32, _ model: UInt32) -> UInt64 { UInt64(vendor) << 32 | UInt64(model) }

    /// 解析 "vendor:model"，两部分都可以写十进制或 0x 开头的十六进制。
    static func parseKey(_ s: String) -> UInt64? {
        let parts = s.split(separator: ":").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        guard parts.count == 2 else { return nil }
        func num(_ p: String) -> UInt32? {
            p.hasPrefix("0x") ? UInt32(p.dropFirst(2), radix: 16) : UInt32(p)
        }
        guard let v = num(parts[0]), let m = num(parts[1]) else { return nil }
        return key(v, m)
    }

    static func describe(_ e: DisplayEntry) -> String {
        var tags: [String] = []
        if e.builtin { tags.append("内建") }
        if e.sidecar { tags.append("随航") }
        if e.ignored { tags.append("已忽略") }
        if e.virtual { tags.append("虚拟") }
        if e.main { tags.append("主屏") }
        let t = tags.isEmpty ? "" : " " + tags.joined(separator: " ")
        return "\(e.width)x\(e.height)\(t) 标识=" + String(format: "0x%x:0x%x", e.vendor, e.model)
    }

    static func onlineIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    static func snapshot(sidecarConnected: Int, ignoreBuiltin: Bool = false) -> DisplaySnapshot {
        let entries = onlineIDs().map { id in
            let vendor = CGDisplayVendorNumber(id)
            let model = CGDisplayModelNumber(id)
            return DisplayEntry(
                id: id,
                builtin: CGDisplayIsBuiltin(id) != 0,
                main: CGDisplayIsMain(id) != 0,
                sidecar: vendor == sidecarVendor && model == sidecarModel,
                ignored: ignored.contains(key(vendor, model)),
                virtual: (vendor == VirtualDisplay.vendorID && model == VirtualDisplay.productID)
                    || (vendor == placeholderVendor && model == placeholderModel),
                vendor: vendor,
                model: model,
                width: CGDisplayPixelsWide(id),
                height: CGDisplayPixelsHigh(id)
            )
        }
        let sidecarDisplays = entries.filter(\.sidecar).count
        var others = entries.filter { !$0.sidecar && !$0.ignored && !$0.virtual && !(ignoreBuiltin && $0.builtin) }.count
        // 识别不到随航屏但随航报告已连接时（例如新系统改了标识），退回按数量扣除。
        if sidecarDisplays == 0 && sidecarConnected > 0 {
            others = max(0, others - sidecarConnected)
        }
        return DisplaySnapshot(
            online: entries.count,
            sidecarConnected: sidecarConnected,
            sidecarDisplays: sidecarDisplays,
            physical: others,
            displays: entries
        )
    }
}
