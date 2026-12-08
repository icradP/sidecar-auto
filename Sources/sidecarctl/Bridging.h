// CoreGraphics 私有类 CGVirtualDisplay 的接口声明（macOS 11+，DeskPad、BetterDisplay 等工具使用同一组接口），
// 以及用于检测随航实时传输网卡（USB NCM / AWDL / Wi-Fi）的 libproc + IOKit 辅助函数。
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <IOKit/IOKitLib.h>
#import <arpa/inet.h>
#import <ifaddrs.h>
#import <libproc.h>
#import <net/if.h>
#import <netinet/in.h>
#import <stdlib.h>
#import <string.h>
#import <sys/socket.h>

NS_ASSUME_NONNULL_BEGIN

@interface CGVirtualDisplayMode : NSObject
@property(readonly, nonatomic) CGFloat refreshRate;
@property(readonly, nonatomic) NSUInteger width;
@property(readonly, nonatomic) NSUInteger height;
- (instancetype)initWithWidth:(NSUInteger)width height:(NSUInteger)height refreshRate:(CGFloat)refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property(retain, nonatomic) NSArray<CGVirtualDisplayMode *> *modes;
@property(nonatomic) unsigned int hiDPI;
- (instancetype)init;
@end

@interface CGVirtualDisplayDescriptor : NSObject
@property(retain, nonatomic) dispatch_queue_t queue;
@property(retain, nonatomic) NSString *name;
@property(nonatomic) unsigned int maxPixelsHigh;
@property(nonatomic) unsigned int maxPixelsWide;
@property(nonatomic) CGSize sizeInMillimeters;
@property(nonatomic) unsigned int serialNum;
@property(nonatomic) unsigned int productID;
@property(nonatomic) unsigned int vendorID;
- (instancetype)init;
@end

@interface CGVirtualDisplay : NSObject
@property(readonly, nonatomic) CGDirectDisplayID displayID;
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

/// 判断指定 BSD 网卡（如 en12）是否挂载在 Apple iOS/iPadOS USB 设备（AppleUSBNCMData）下。
static inline BOOL SidecarIsAppleUSBInterface(const char *bsdName) {
    if (!bsdName || !bsdName[0]) return NO;
    CFMutableDictionaryRef match = IOBSDNameMatching(kIOMainPortDefault, 0, bsdName);
    if (!match) return NO;
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, match);
    if (!service) return NO;

    io_registry_entry_t cur = service;
    BOOL isUSB = NO;
    for (int depth = 0; depth < 12; depth++) {
        if (IOObjectConformsTo(cur, "AppleUSBNCMData") ||
            IOObjectConformsTo(cur, "AppleUSBHostiOSDevice")) {
            isUSB = YES;
            break;
        }
        if (IOObjectConformsTo(cur, "IOUSBHostDevice")) {
            CFTypeRef vendorRef = IORegistryEntryCreateCFProperty(cur, CFSTR("idVendor"), kCFAllocatorDefault, 0);
            if (vendorRef) {
                int vendorID = 0;
                if (CFGetTypeID(vendorRef) == CFNumberGetTypeID() &&
                    CFNumberGetValue((CFNumberRef)vendorRef, kCFNumberIntType, &vendorID) &&
                    vendorID == 0x05ac) {
                    isUSB = YES;
                }
                CFRelease(vendorRef);
                if (isUSB) break;
            }
        }
        io_registry_entry_t parent = 0;
        if (IORegistryEntryGetParentEntry(cur, kIOServicePlane, &parent) != KERN_SUCCESS || !parent) {
            break;
        }
        IOObjectRelease(cur);
        cur = parent;
    }
    IOObjectRelease(cur);
    return isUSB;
}

static inline BOOL SidecarMatchIPv4Interface(struct in_addr target, char *outName, size_t outLen) {
    uint32_t hostOrder = ntohl(target.s_addr);
    if (hostOrder == 0 || (hostOrder >> 24) == 127) return NO;
    struct ifaddrs *ifap = NULL;
    if (getifaddrs(&ifap) != 0 || !ifap) return NO;
    BOOL found = NO;
    for (struct ifaddrs *ifa = ifap; ifa; ifa = ifa->ifa_next) {
        if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET) continue;
        struct sockaddr_in *sin = (struct sockaddr_in *)ifa->ifa_addr;
        if (sin->sin_addr.s_addr == target.s_addr) {
            strlcpy(outName, ifa->ifa_name, outLen);
            found = YES;
            break;
        }
    }
    freeifaddrs(ifap);
    return found;
}

static inline BOOL SidecarResolveSocketInterface(const struct socket_fdinfo *si, char *outName, size_t outLen) {
    int kind = si->psi.soi_kind;
    if (kind != SOCKINFO_TCP && kind != SOCKINFO_IN) return NO;
    if (kind == SOCKINFO_TCP && si->psi.soi_proto.pri_tcp.tcpsi_state != TSI_S_ESTABLISHED) return NO;

    const struct in_sockinfo *in = (kind == SOCKINFO_TCP)
        ? &si->psi.soi_proto.pri_tcp.tcpsi_ini
        : &si->psi.soi_proto.pri_in;
    if (in->insi_fport == 0 || in->insi_lport == 0) return NO;

    int family = si->psi.soi_family;
    if (family == AF_INET) {
        return SidecarMatchIPv4Interface(in->insi_laddr.ina_46.i46a_addr4, outName, outLen);
    }
    if (family != AF_INET6) return NO;

    const uint8_t *b = in->insi_laddr.ina_6.s6_addr;
    // IPv4-mapped IPv6 (::ffff:a.b.c.d)
    BOOL v4Mapped = (b[10] == 0xff && b[11] == 0xff);
    for (int i = 0; i < 10 && v4Mapped; i++) {
        if (b[i] != 0) v4Mapped = NO;
    }
    if (v4Mapped) {
        struct in_addr v4;
        memcpy(&v4, b + 12, 4);
        return SidecarMatchIPv4Interface(v4, outName, outLen);
    }

    // 排除 :: 与 ::1
    BOOL allZero = YES;
    for (int i = 0; i < 15; i++) {
        if (b[i] != 0) { allZero = NO; break; }
    }
    if (allZero && (b[15] == 0 || b[15] == 1)) return NO;

    // IPv6 链路本地地址（fe80::）：优先提取内核嵌入的 KAME 网卡索引
    BOOL linkLocal = (b[0] == 0xfe && (b[1] & 0xc0) == 0x80);
    if (linkLocal) {
        unsigned int scope = ((unsigned int)b[2] << 8) | (unsigned int)b[3];
        char tmp[IF_NAMESIZE] = {0};
        if (scope > 0 && if_indextoname(scope, tmp)) {
            strlcpy(outName, tmp, outLen);
            return YES;
        }
    }

    struct ifaddrs *ifap = NULL;
    if (getifaddrs(&ifap) != 0 || !ifap) return NO;
    BOOL found = NO;
    for (struct ifaddrs *ifa = ifap; ifa; ifa = ifa->ifa_next) {
        if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET6) continue;
        const uint8_t *ib = ((struct sockaddr_in6 *)ifa->ifa_addr)->sin6_addr.s6_addr;
        BOOL eq = YES;
        for (int i = 0; i < 16; i++) {
            if (linkLocal && (i == 2 || i == 3)) continue;
            if (b[i] != ib[i]) { eq = NO; break; }
        }
        if (eq) {
            strlcpy(outName, ifa->ifa_name, outLen);
            found = YES;
            break;
        }
    }
    freeifaddrs(ifap);
    return found;
}

/// 查询当前活跃随航推流套接字所绑定的网卡名称，以及该网卡是否属于 Apple USB NCM 有线通道。
static inline BOOL SidecarGetActiveInterface(char *outName, size_t outLen, BOOL *outIsUSB) {
    if (!outName || outLen == 0 || !outIsUSB) return NO;
    outName[0] = '\0';
    *outIsUSB = NO;

    int est = proc_listallpids(NULL, 0);
    if (est <= 0) est = 1024;
    size_t cap = (size_t)(est + 128);
    int *pids = (int *)calloc(cap, sizeof(int));
    if (!pids) return NO;
    int total = proc_listallpids(pids, (int)(cap * sizeof(int)));
    if (total <= 0) {
        free(pids);
        return NO;
    }

    const char *targets[2] = {"/SidecarDisplayAgent", "/SidecarRelay"};
    BOOL resolved = NO;
    for (int pass = 0; pass < 2 && !resolved; pass++) {
        size_t tlen = strlen(targets[pass]);
        for (int i = 0; i < total && !resolved; i++) {
            if (pids[i] <= 0) continue;
            char path[PROC_PIDPATHINFO_MAXSIZE] = {0};
            int plen = proc_pidpath(pids[i], path, sizeof(path));
            if (plen <= (int)tlen || strcmp(path + plen - tlen, targets[pass]) != 0) continue;

            int fdBytes = proc_pidinfo(pids[i], PROC_PIDLISTFDS, 0, NULL, 0);
            if (fdBytes <= 0) continue;
            struct proc_fdinfo *fds = (struct proc_fdinfo *)malloc((size_t)fdBytes);
            if (!fds) continue;
            int gotBytes = proc_pidinfo(pids[i], PROC_PIDLISTFDS, 0, fds, fdBytes);
            int fdCount = gotBytes / (int)sizeof(struct proc_fdinfo);
            for (int j = 0; j < fdCount; j++) {
                if (fds[j].proc_fdtype != PROX_FDTYPE_SOCKET) continue;
                struct socket_fdinfo si;
                int sBytes = proc_pidfdinfo(pids[i], fds[j].proc_fd, PROC_PIDFDSOCKETINFO, &si, sizeof(si));
                if (sBytes == (int)sizeof(si) && SidecarResolveSocketInterface(&si, outName, outLen)) {
                    *outIsUSB = SidecarIsAppleUSBInterface(outName);
                    resolved = YES;
                    break;
                }
            }
            free(fds);
        }
    }
    free(pids);
    return resolved;
}

NS_ASSUME_NONNULL_END
