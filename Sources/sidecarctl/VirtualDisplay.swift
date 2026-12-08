import CoreGraphics
import Foundation

/// 软件“显示器假负载”。随航不能作为 Mac 唯一的在线显示器（成为最后一块屏时会话立即被关闭），
/// 没有其他显示器时先创建这块虚拟屏，连上随航后再把随航设为主屏、虚拟屏镜像随航。
/// 虚拟屏随创建它的进程存在，守护进程退出即消失。
final class VirtualDisplay {
    static let vendorID: UInt32 = 0x5343  // 'SC'
    static let productID: UInt32 = 0x4144 // 'AD'

    private let display: CGVirtualDisplay
    var id: CGDirectDisplayID { display.displayID }

    init?(width: Int = 1920, height: Int = 1080) {
        let desc = CGVirtualDisplayDescriptor()
        desc.queue = DispatchQueue(label: "sidecar-auto.virtual-display")
        desc.name = "sidecar-auto"
        desc.maxPixelsWide = UInt32(width)
        desc.maxPixelsHigh = UInt32(height)
        desc.sizeInMillimeters = CGSize(width: 527, height: 296)
        desc.vendorID = Self.vendorID
        desc.productID = Self.productID
        desc.serialNum = 1
        let disp = CGVirtualDisplay(descriptor: desc)
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = 0
        settings.modes = [CGVirtualDisplayMode(width: UInt(width), height: UInt(height), refreshRate: 60)]
        guard disp.apply(settings), disp.displayID != 0 else { return nil }
        display = disp
    }

    /// 让随航屏成为主屏，虚拟屏镜像随航屏，画面全部显示在 iPad 上。
    /// mirror 为 false 时改为扩展排列：随航屏放在原点（主屏），虚拟屏放在右侧。
    func makeMain(sidecar: CGDirectDisplayID, mirror: Bool) -> Bool {
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success else { return false }
        if mirror {
            CGConfigureDisplayMirrorOfDisplay(cfg, id, sidecar)
        } else {
            CGConfigureDisplayMirrorOfDisplay(cfg, id, kCGNullDirectDisplay)
            CGConfigureDisplayOrigin(cfg, sidecar, 0, 0)
            CGConfigureDisplayOrigin(cfg, id, Int32(CGDisplayPixelsWide(sidecar)), 0)
        }
        return CGCompleteDisplayConfiguration(cfg, .forSession) == .success
    }
}
