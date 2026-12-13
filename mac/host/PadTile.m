// PadTile — 满分辨率、无损、按块增量的 120Hz 随航（Mac 端）
// 120Hz 虚拟屏（2732×2048 HiDPI）→ CGDisplayStream 原生像素 BGRA →
// 与"iPad 已有画面"逐块比对，只把变化的 128×128 块 LZ4 无损压缩 → 2 条 USB(usbmux) 连接并行发送
//
// 协议：[u32 len][u8 type][payload]
//   type 8 = 帧分片（每条连接每帧一份）: [u32 frame][u8 nmoves]{[u16 x][u16 w][i16 dy]}[u16 n]
//            {[u16 x][u16 y][u16 w][u16 h][u8 codec 0=raw 1=lz4][u32 len][data]}*n
//            iPad 两份到齐后：先在 GPU 上执行平移（滚动），再贴变化块，下一个 vsync 呈现
#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <IOSurface/IOSurface.h>
#import <compression.h>
#import <VideoToolbox/VideoToolbox.h>
#import <Accelerate/Accelerate.h>
#import <arm_acle.h>
#import <os/lock.h>
#import <pthread.h>
#include <ifaddrs.h>
#include <arpa/inet.h>
#import <CommonCrypto/CommonCrypto.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#include <stdatomic.h>

static void LOG(NSString *fmt, ...);
// ── 声音送 iPad：无线 + Mac 模式时，截取 Mac 全部系统声音（同时让 Mac 喇叭静音），每 10ms 一包 PCM 发给 iPad 播放 ──
#define AR_FRAMES 96000                 // 环形缓冲：最多存 2 秒（48kHz 立体声 int16）
static int16_t gAR[AR_FRAMES * 2];
static _Atomic uint64_t gArW, gArR;     // 写入 / 读出的帧计数（单生产者单消费者，无锁）
static double gArRate = 48000;
static AudioObjectID gTap, gAgg; static AudioDeviceIOProcID gAProc;
static CFStringRef copyStrProp(AudioObjectID o, AudioObjectPropertySelector sel) {
    AudioObjectPropertyAddress a = {sel, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    CFStringRef v = NULL; UInt32 sz = sizeof v; if (AudioObjectGetPropertyData(o, &a, 0, NULL, &sz, &v)) return NULL; return v; }
static void audioStop(void) {
    if (gAgg) { if (gAProc) { AudioDeviceStop(gAgg, gAProc); AudioDeviceDestroyIOProcID(gAgg, gAProc); } AudioHardwareDestroyAggregateDevice(gAgg); }
    if (gTap) AudioHardwareDestroyProcessTap(gTap);
    gAgg = gTap = 0; gAProc = NULL;
}
static BOOL audioStart(void) {
    CATapDescription *d = [[CATapDescription alloc] initStereoGlobalTapButExcludeProcesses:@[]];
    d.name = @"iPadBook"; d.privateTap = YES; d.muteBehavior = CATapMutedWhenTapped;   // 只在我们读取时让 Mac 喇叭静音：一停就自动恢复
    OSStatus e = AudioHardwareCreateProcessTap(d, &gTap);
    if (e || !gTap) { LOG(@"声音截取失败（%d）：可能还没允许 PadHost「录制系统音频」", (int)e); gTap = 0; return NO; }
    AudioObjectPropertyAddress a = {kAudioTapPropertyFormat, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    AudioStreamBasicDescription f = {0}; UInt32 sz = sizeof f; AudioObjectGetPropertyData(gTap, &a, 0, NULL, &sz, &f);
    gArRate = f.mSampleRate > 0 ? f.mSampleRate : 48000;
    CFStringRef tapUID = copyStrProp(gTap, kAudioTapPropertyUID);
    AudioObjectPropertyAddress da = {kAudioHardwarePropertyDefaultSystemOutputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    AudioObjectID out = 0; sz = sizeof out; AudioObjectGetPropertyData(kAudioObjectSystemObject, &da, 0, NULL, &sz, &out);
    CFStringRef outUID = out ? copyStrProp(out, kAudioDevicePropertyDeviceUID) : NULL;
    NSMutableDictionary *agg = [@{ @kAudioAggregateDeviceNameKey: @"iPadBook 声音", @kAudioAggregateDeviceUIDKey: NSUUID.UUID.UUIDString,
        @kAudioAggregateDeviceIsPrivateKey: @YES, @kAudioAggregateDeviceIsStackedKey: @NO, @kAudioAggregateDeviceTapAutoStartKey: @YES,
        @kAudioAggregateDeviceTapListKey: @[@{ @kAudioSubTapUIDKey: (__bridge NSString *)tapUID, @kAudioSubTapDriftCompensationKey: @YES }] } mutableCopy];
    if (outUID) { agg[@kAudioAggregateDeviceMainSubDeviceKey] = (__bridge NSString *)outUID; agg[@kAudioAggregateDeviceSubDeviceListKey] = @[@{ @kAudioSubDeviceUIDKey: (__bridge NSString *)outUID }]; }
    e = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)agg, &gAgg);
    if (tapUID) CFRelease(tapUID); if (outUID) CFRelease(outUID);
    if (e || !gAgg) { LOG(@"声音聚合设备创建失败（%d）", (int)e); gAgg = 0; audioStop(); return NO; }
    BOOL nonInter = (f.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    e = AudioDeviceCreateIOProcIDWithBlock(&gAProc, gAgg, NULL, ^(const AudioTimeStamp *now, const AudioBufferList *in, const AudioTimeStamp *it, AudioBufferList *o, const AudioTimeStamp *ot) {
        if (!in || !in->mNumberBuffers) return;
        const float *L, *R; UInt32 n, st;
        if (nonInter && in->mNumberBuffers >= 2) { L = in->mBuffers[0].mData; R = in->mBuffers[1].mData; n = in->mBuffers[0].mDataByteSize / 4; st = 1; }
        else { UInt32 ch = in->mBuffers[0].mNumberChannels ?: 2; L = in->mBuffers[0].mData; R = ch > 1 ? L + 1 : L; n = in->mBuffers[0].mDataByteSize / 4 / ch; st = ch; }
        if (!L) return;
        uint64_t w = atomic_load(&gArW);
        for (UInt32 i = 0; i < n; i++) { float l = L[i * st], r = R[i * st];
            l = l > 1 ? 1 : l < -1 ? -1 : l; r = r > 1 ? 1 : r < -1 ? -1 : r;
            size_t k = (size_t)((w + i) % AR_FRAMES) * 2; gAR[k] = (int16_t)(l * 32767); gAR[k + 1] = (int16_t)(r * 32767); }
        atomic_store(&gArW, w + n);
    });
    if (e || AudioDeviceStart(gAgg, gAProc)) { LOG(@"声音设备启动失败（%d）", (int)e); audioStop(); return NO; }
    atomic_store(&gArR, atomic_load(&gArW));
    LOG(@"声音截取开始：%.0f Hz，Mac 喇叭静音，声音由 iPad 播放", gArRate);
    return YES;
}
/// Mac 当前的音量（0–1）和静音：iPad 的系统音量跟着它走
static BOOL macVolume(float *vol, int *mute) {
    AudioObjectPropertyAddress da = {kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    AudioObjectID d = 0; UInt32 sz = sizeof d; if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &da, 0, NULL, &sz, &d) || !d) return NO;
    AudioObjectPropertyAddress va = {'vmvc' /* VirtualMainVolume */, kAudioDevicePropertyScopeOutput, kAudioObjectPropertyElementMain};
    Float32 v = 1; sz = sizeof v; if (AudioObjectGetPropertyData(d, &va, 0, NULL, &sz, &v)) { va.mSelector = kAudioDevicePropertyVolumeScalar; va.mElement = 1; sz = sizeof v; if (AudioObjectGetPropertyData(d, &va, 0, NULL, &sz, &v)) v = 1; }
    AudioObjectPropertyAddress ma = {kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput, kAudioObjectPropertyElementMain};
    UInt32 m = 0; sz = sizeof m; AudioObjectGetPropertyData(d, &ma, 0, NULL, &sz, &m);
    *vol = v; *mute = m != 0; return YES;
}
static NSString *audioFlagPath(void) { return [@"~/Documents/Scripts/padlink/host/audio.on" stringByExpandingTildeInPath]; }   // MacKBD 看它决定音量键给谁

// ── 密码键盘（Mac 锁屏时 iPad 用系统键盘输密码）：和 PadView 共用的加密，密钥 padlink/host/keypad.key（32 字节）
static void kpDerive(const uint8_t *psk, const char *label, uint8_t out[32]) { CCHmac(kCCHmacAlgSHA256, psk, 32, label, strlen(label), out); }
static void kpCrypt(const uint8_t *psk, const uint8_t ctr[8], const uint8_t *in, uint8_t *out, size_t n) {
    uint8_t k[32], iv[16] = {0}; kpDerive(psk, "ipadbook-keypad-enc", k); memcpy(iv, ctr, 8);
    CCCryptorRef r; size_t mv;
    if (CCCryptorCreateWithMode(kCCEncrypt, kCCModeCTR, kCCAlgorithmAES, ccNoPadding, iv, k, 32, NULL, 0, 0, kCCModeOptionCTR_BE, &r) == kCCSuccess) { CCCryptorUpdate(r, in, n, out, n, &mv); CCCryptorRelease(r); }
    memset(k, 0, sizeof k); }
static void kpTag(const uint8_t *psk, const uint8_t *msg, size_t n, uint8_t out[32]) { uint8_t k[32]; kpDerive(psk, "ipadbook-keypad-mac", k); CCHmac(kCCHmacAlgSHA256, k, 32, msg, n, out); memset(k, 0, sizeof k); }
static int screenLocked(void) {
    CFDictionaryRef d = CGSessionCopyCurrentDictionary(); if (!d) return 0;
    CFTypeRef v = CFDictionaryGetValue(d, CFSTR("CGSSessionScreenIsLocked")); int r = 0;
    if (v && CFGetTypeID(v) == CFBooleanGetTypeID()) r = CFBooleanGetValue(v); else if (v && CFGetTypeID(v) == CFNumberGetTypeID()) { int x = 0; CFNumberGetValue(v, kCFNumberIntType, &x); r = x != 0; }
    CFRelease(d); return r; }
// 美式键盘（ABC）布局：虚拟键码 0–50 对应的字符；\1 = 不用的键位
static const char kUSPlain[] = "asdfhgzxcv\1bqweryt123465=97-80]ou[ip\1lj'k;\\,/nm.\1 `";
static const char kUSShift[] = "ASDFHGZXCV\1BQWERYT!@#$^%+(&_*)}OU{IP\1LJ\"K:|<?NM>\1 ~";
#import <mach/mach_time.h>
#import <sys/socket.h>
#import <sys/un.h>
#import <sys/uio.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <netdb.h>
#import <net/if.h>
#import <dns_sd.h>
#import "vdisplay.h"

static const char *kUDID = "";   // 指定 iPad 的 UDID：defaults write com.ipadbook.padhost ipadUDID <UDID>；留空 = USB 上第一台设备
static const uint16_t kPort = 7120;
enum { W = 2732, H = 2048, T = 128, COLS = (W + T - 1) / T, ROWS = (H + T - 1) / T, NT = COLS * ROWS, NCONN = 2 };

static BOOL gLocalCursor = YES, gVerify = NO, gNoRowCrop = NO;
static double gFpsWifi = 60, gFpsUsb = 80;
// 无线档位：宁可稳定在低一档，也不在高低之间跳。iPad 每 2 秒回报一次（卡顿/丢帧/断音/抖动），差了降一档、连续 10 秒都好才升一档
static const struct { int fps, mbps; } kWLv[] = {{60, 40}, {45, 28}, {30, 18}, {30, 10}};
static int gWLevel, gWGood; static double gWChanged, gFpsWifiMax = 60; static int gVidMbpsMax = 40; static volatile BOOL gVidBrDirty;
static BOOL gFullVid = YES; static double gVidScale = 1.0; static int gVidMbps = 40, gWifiSndKB = 512;   // 码率小一点、发送缓冲小一点：AWDL 跳信道停顿后，积压的数据更快排空   // 无线：一有运动就整屏走视频（不切小区域，编码器不反复重建）；停下后补回无损   // 帧率上限（经用户同意的折中）：无线 60、有线 80；iPad 仍以 120Hz 刷新，光标不受限
static volatile BOOL gWirelessCodec = NO;   // 当前线路是无线 → 用 LZFSE   // 光标由 iPad 本地绘制：抓屏不带光标，位置/形状单独发
static void LOG(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap]; va_end(ap);
    static NSDateFormatter *f; if (!f) { f = [NSDateFormatter new]; f.dateFormat = @"MM-dd HH:mm:ss.SSS"; }
    fprintf(stderr, "%s %s\n", [f stringFromDate:[NSDate date]].UTF8String, s.UTF8String);
}

#pragma mark - usbmux / TCP
static int usbmuxMsg(int fd, NSDictionary *d, NSDictionary **out) {
    NSData *p = [NSPropertyListSerialization dataWithPropertyList:d format:NSPropertyListXMLFormat_v1_0 options:0 error:nil];
    uint32_t h[4] = {(uint32_t)(16 + p.length), 1, 8, 1};
    if (write(fd, h, 16) != 16 || write(fd, p.bytes, p.length) != (ssize_t)p.length) return -1;
    uint32_t rh[4]; if (recv(fd, rh, 16, MSG_WAITALL) != 16) return -1;
    NSMutableData *b = [NSMutableData dataWithLength:rh[0] - 16];
    if (recv(fd, b.mutableBytes, b.length, MSG_WAITALL) != (ssize_t)b.length) return -1;
    *out = [NSPropertyListSerialization propertyListWithData:b options:0 format:nil error:nil];
    return 0;
}
static int unixSock(void) {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    struct sockaddr_un a = {.sun_family = AF_UNIX}; strcpy(a.sun_path, "/var/run/usbmuxd");
    if (connect(fd, (void *)&a, sizeof a) < 0) { close(fd); return -1; }
    return fd;
}
static int connectUSB(void) {
    NSDictionary *base = @{@"ClientVersionString": @"padtile", @"ProgName": @"padtile"}, *r;
    int fd = unixSock(); if (fd < 0) return -1;
    NSMutableDictionary *m = base.mutableCopy; m[@"MessageType"] = @"ListDevices";
    if (usbmuxMsg(fd, m, &r)) { close(fd); return -1; }
    close(fd);
    NSString *udid = [@(kUDID) stringByReplacingOccurrencesOfString:@"-" withString:@""];
    NSNumber *devID = nil;
    for (NSDictionary *d in r[@"DeviceList"]) {
        NSDictionary *p = d[@"Properties"];
        if ((!udid.length || [[p[@"SerialNumber"] stringByReplacingOccurrencesOfString:@"-" withString:@""] isEqual:udid]) &&
            [p[@"ConnectionType"] isEqual:@"USB"]) devID = d[@"DeviceID"];
    }
    if (!devID) return -1;
    fd = unixSock(); if (fd < 0) return -1;
    m = base.mutableCopy; m[@"MessageType"] = @"Connect"; m[@"DeviceID"] = devID;
    m[@"PortNumber"] = @(((kPort & 0xff) << 8) | (kPort >> 8));
    if (usbmuxMsg(fd, m, &r) || [r[@"Number"] intValue] != 0) { close(fd); return -1; }
    return fd;
}
// iPad 在家里网络上的地址不再写死：后台每 3 秒按名字（iPad.local）查一次，
// 只采用和 Mac 的 Wi‑Fi（en0）同一网段的 IPv4（排除 USB 网卡等其他地址）。查不到时沿用上次的结果。
static char gLanIP[INET_ADDRSTRLEN] = "iPad.local";
static pthread_mutex_t gLanMu = PTHREAD_MUTEX_INITIALIZER;
static void lanIP(char *out) { pthread_mutex_lock(&gLanMu); strcpy(out, gLanIP); pthread_mutex_unlock(&gLanMu); }
static void *lanResolver(void *x) {
    while (1) { @autoreleasepool {
        uint32_t net = 0, mask = 0; struct ifaddrs *ia;
        if (!getifaddrs(&ia)) { for (struct ifaddrs *p = ia; p; p = p->ifa_next)
            if (!strcmp(p->ifa_name, "en0") && p->ifa_addr && p->ifa_addr->sa_family == AF_INET && p->ifa_netmask) {
                mask = ntohl(((struct sockaddr_in *)p->ifa_netmask)->sin_addr.s_addr); net = ntohl(((struct sockaddr_in *)p->ifa_addr)->sin_addr.s_addr) & mask; break; }
            freeifaddrs(ia); }
        struct addrinfo hints = {.ai_family = AF_INET, .ai_socktype = SOCK_STREAM}, *res;
        if (mask && !getaddrinfo("iPad.local", "7120", &hints, &res)) {
            for (struct addrinfo *r = res; r; r = r->ai_next) {
                struct in_addr a = ((struct sockaddr_in *)r->ai_addr)->sin_addr;
                if ((ntohl(a.s_addr) & mask) != net) continue;
                char ip[INET_ADDRSTRLEN]; inet_ntop(AF_INET, &a, ip, sizeof ip);
                pthread_mutex_lock(&gLanMu); BOOL changed = strcmp(gLanIP, ip) != 0; if (changed) strcpy(gLanIP, ip); pthread_mutex_unlock(&gLanMu);
                if (changed) LOG(@"iPad 在家里网络上的地址：%s", ip);
                break; }
            freeaddrinfo(res); }
        usleep(3000000); } }
    return NULL;
}

static int connectTCP(const char *host) {
    struct addrinfo hints = {.ai_family = AF_INET, .ai_socktype = SOCK_STREAM}, *res;
    if (getaddrinfo(host, "7120", &hints, &res)) return -1;
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    int fl = fcntl(fd, F_GETFL); fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    connect(fd, res->ai_addr, res->ai_addrlen); freeaddrinfo(res);
    fd_set w; FD_ZERO(&w); FD_SET(fd, &w); struct timeval tv = {1, 500000};
    int err = 0; socklen_t el = sizeof err;
    if (select(fd + 1, NULL, &w, NULL, &tv) != 1 || getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &el) || err) { close(fd); return -1; }
    fcntl(fd, F_SETFL, fl);
    return fd;
}


#pragma mark - AWDL 直连（Network.framework）
// AWDL 是苹果的"受限网卡"：普通 BSD 套接字走不了（SO_AWDL_UNRESTRICTED 要系统授权，Mac 上拿不到）。
// Network.framework 开启点对点时会合法放行 AWDL，所以 AWDL 上的连接用它建，再经本机 socketpair 中转给现有的 fd 逻辑。
#import <Network/Network.h>
static nw_endpoint_t gAwdlRemote;   // AWDL 上 iPad 的地址（视频 UDP 通道用）
static nw_parameters_t awdlParams(BOOL udp) {
    nw_parameters_t p = udp ? nw_parameters_create_secure_udp(NW_PARAMETERS_DISABLE_PROTOCOL, NW_PARAMETERS_DEFAULT_CONFIGURATION)
        : nw_parameters_create_secure_tcp(NW_PARAMETERS_DISABLE_PROTOCOL, ^(nw_protocol_options_t o) { nw_tcp_options_set_no_delay(o, true); });
    nw_parameters_set_include_peer_to_peer(p, true);
    if (!getenv("AWDL_BE")) nw_parameters_set_service_class(p, nw_service_class_interactive_video);   // 实时视频类：系统给 AWDL 多分时间、少排队
    nw_parameters_prohibit_interface_type(p, nw_interface_type_wired); nw_parameters_prohibit_interface_type(p, nw_interface_type_loopback);
    nw_parameters_prohibit_interface_type(p, nw_interface_type_cellular);
    // 除 awdl0 以外的网卡（家里 Wi‑Fi en0 等）全部禁止，否则系统会挑那条更"正常"的路
    nw_path_monitor_t m = nw_path_monitor_create(); dispatch_semaphore_t sem = dispatch_semaphore_create(0); __block BOOL got = NO;
    nw_path_monitor_set_queue(m, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));
    nw_path_monitor_set_update_handler(m, ^(nw_path_t path) {
        if (got) return; got = YES;
        nw_path_enumerate_interfaces(path, ^bool(nw_interface_t i) { if (strcmp(nw_interface_get_name(i), "awdl0")) nw_parameters_prohibit_interface(p, i); return true; });
        dispatch_semaphore_signal(sem);
    });
    nw_path_monitor_start(m); dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)); nw_path_monitor_cancel(m);
    return p;
}
static BOOL nwStart(nw_connection_t c, double secs) {
    dispatch_semaphore_t sem = dispatch_semaphore_create(0); __block int st = 0;
    nw_connection_set_state_changed_handler(c, ^(nw_connection_state_t s, nw_error_t e) {
        if (s == nw_connection_state_ready && st == 0) { st = 1; dispatch_semaphore_signal(sem); }
        else if ((s == nw_connection_state_failed || s == nw_connection_state_cancelled) && st == 0) { st = -1; dispatch_semaphore_signal(sem); }
    });
    nw_connection_set_queue(c, dispatch_queue_create("awdl", DISPATCH_QUEUE_SERIAL)); nw_connection_start(c);
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(secs * NSEC_PER_SEC)));
    if (st != 1) { nw_connection_cancel(c); return NO; }
    return YES;
}
/// 按服务名在 AWDL 上连 iPad 的 PadView（TCP），返回本机 socketpair 的一端
static int awdlConnectTCP(double secs) {
    nw_endpoint_t ep = nw_endpoint_create_bonjour_service("iPad", "_padview._tcp", "local.");
    nw_connection_t c = nw_connection_create(ep, awdlParams(NO));
    if (!nwStart(c, secs)) return -1;
    nw_path_t path = nw_connection_copy_current_path(c); gAwdlRemote = path ? nw_path_copy_effective_remote_endpoint(path) : NULL;
    int sv[2]; if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv)) { nw_connection_cancel(c); return -1; }
    int big = 4 << 20; setsockopt(sv[0], SOL_SOCKET, SO_SNDBUF, &big, sizeof big); setsockopt(sv[1], SOL_SOCKET, SO_RCVBUF, &big, sizeof big);
    int side = sv[1];
    __block void (^rx)(void);   // iPad → Mac：收到就写进 socketpair
    rx = ^{ nw_connection_receive(c, 1, 1 << 20, ^(dispatch_data_t d, nw_content_context_t ctx, bool done, nw_error_t e) {
        __block BOOL ok = d != nil;
        if (d) dispatch_data_apply(d, ^bool(dispatch_data_t r, size_t off, const void *buf, size_t len) {
            const char *q = buf; while (len) { ssize_t w = write(side, q, len); if (w <= 0) { ok = NO; return false; } q += w; len -= w; } return true; });
        if (!ok || done || e) { shutdown(side, SHUT_RDWR); rx = nil; return; }
        rx(); }); };
    rx();
    [NSThread detachNewThreadWithBlock:^{   // Mac → iPad：从 socketpair 读出来发给 iPad；等上一块交给系统再发下一块，积压不越过系统缓冲
        static const size_t N = 256 << 10; char *buf = malloc(N); dispatch_semaphore_t sem = dispatch_semaphore_create(0); __block BOOL err = NO;
        while (!err) {
            ssize_t n = read(side, buf, N); if (n <= 0) break;
            dispatch_data_t d = dispatch_data_create(buf, n, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
            nw_connection_send(c, d, NW_CONNECTION_DEFAULT_MESSAGE_CONTEXT, false, ^(nw_error_t e) { if (e) err = YES; dispatch_semaphore_signal(sem); });
            dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
        }
        free(buf); nw_connection_cancel(c); close(side);
    }];
    return sv[0];
}
/// AWDL 上的视频 UDP 通道（iPad 7128），返回本机数据报 socketpair 的一端
static int awdlConnectUDP(uint16_t port) {
    if (!gAwdlRemote) return -1;
    const struct sockaddr *sa = nw_endpoint_get_address(gAwdlRemote); if (!sa || sa->sa_family != AF_INET6) return -1;
    struct sockaddr_in6 a6; memcpy(&a6, sa, sizeof a6); a6.sin6_port = htons(port);
    nw_connection_t c = nw_connection_create(nw_endpoint_create_address((struct sockaddr *)&a6), awdlParams(YES));
    if (!nwStart(c, 2)) return -1;
    int sv[2]; if (socketpair(AF_UNIX, SOCK_DGRAM, 0, sv)) { nw_connection_cancel(c); return -1; }
    int big = 4 << 20; setsockopt(sv[0], SOL_SOCKET, SO_SNDBUF, &big, sizeof big); setsockopt(sv[1], SOL_SOCKET, SO_RCVBUF, &big, sizeof big);
    int side = sv[1];
    [NSThread detachNewThreadWithBlock:^{
        char buf[2048];
        while (1) { ssize_t n = recv(side, buf, sizeof buf, 0); if (n <= 0) break;
            nw_connection_send(c, dispatch_data_create(buf, n, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT), NW_CONNECTION_DEFAULT_MESSAGE_CONTEXT, true, ^(nw_error_t e) {}); }
        nw_connection_cancel(c); close(side);
    }];
    return sv[0];
}

#pragma mark - AWDL（苹果点对点 Wi‑Fi，没有路由器也能直连）
typedef struct { char name[256], type[64], domain[256], host[256]; uint16_t port; struct sockaddr_in6 addr; int stage; uint32_t ifi; } AwdlCtx;
static void browseCB(DNSServiceRef r, DNSServiceFlags f, uint32_t ifi, DNSServiceErrorType e, const char *name, const char *type, const char *dom, void *c) {
    AwdlCtx *x = c; if (e || !(f & kDNSServiceFlagsAdd) || x->stage) return;
    char ifn[IF_NAMESIZE] = ""; if (!if_indextoname(ifi, ifn) || strncmp(ifn, "awdl", 4)) return;   // 只要经 AWDL 发现的结果
    x->ifi = ifi;
    strlcpy(x->name, name, sizeof x->name); strlcpy(x->type, type, sizeof x->type); strlcpy(x->domain, dom, sizeof x->domain); x->stage = 1;
}
static void resolveCB(DNSServiceRef r, DNSServiceFlags f, uint32_t ifi, DNSServiceErrorType e, const char *full, const char *host, uint16_t port, uint16_t tl, const unsigned char *txt, void *c) {
    AwdlCtx *x = c; if (e) return; strlcpy(x->host, host, sizeof x->host); x->port = port; x->stage = 2;
}
static void addrCB(DNSServiceRef r, DNSServiceFlags f, uint32_t ifi, DNSServiceErrorType e, const char *host, const struct sockaddr *a, uint32_t ttl, void *c) {
    AwdlCtx *x = c; if (e || !a || a->sa_family != AF_INET6) return;
    memcpy(&x->addr, a, sizeof x->addr); x->addr.sin6_scope_id = ifi; x->stage = 3;
}
static BOOL pump(DNSServiceRef r, AwdlCtx *x, int want, double secs) {
    int fd = DNSServiceRefSockFD(r); CFAbsoluteTime end = CFAbsoluteTimeGetCurrent() + secs;
    while (x->stage < want) {
        double left = end - CFAbsoluteTimeGetCurrent(); if (left <= 0) return NO;
        fd_set s; FD_ZERO(&s); FD_SET(fd, &s); struct timeval tv = {(int)left, (int)((left - (int)left) * 1e6)};
        if (select(fd + 1, &s, NULL, NULL, &tv) > 0) DNSServiceProcessResult(r);
    }
    return YES;
}
/// 在 awdl0 上找 _padview._tcp 并解析出 iPad 的 IPv6 链路本地地址
static BOOL resolveAWDL(struct sockaddr_in6 *out) {
    // 必须用"点对点接口"方式浏览（kDNSServiceInterfaceIndexP2P），系统才会经设备直连插件走 AWDL；直接指定 awdl0 的编号会绕过它
    AwdlCtx x = {0}; DNSServiceRef r = NULL; BOOL ok = NO; uint32_t idx;
    if (!DNSServiceBrowse(&r, kDNSServiceFlagsIncludeP2P | kDNSServiceFlagsIncludeAWDL, kDNSServiceInterfaceIndexP2P, "_padview._tcp", NULL, browseCB, &x) && pump(r, &x, 1, 6)) {
        idx = x.ifi;
        DNSServiceRefDeallocate(r); r = NULL;
        if (!DNSServiceResolve(&r, kDNSServiceFlagsIncludeP2P | kDNSServiceFlagsIncludeAWDL, idx, x.name, x.type, x.domain, resolveCB, &x) && pump(r, &x, 2, 3)) {
            DNSServiceRefDeallocate(r); r = NULL;
            if (!DNSServiceGetAddrInfo(&r, kDNSServiceFlagsIncludeP2P | kDNSServiceFlagsIncludeAWDL, idx, kDNSServiceProtocol_IPv6, x.host, addrCB, &x) && pump(r, &x, 3, 3)) {
                x.addr.sin6_port = x.port; *out = x.addr; ok = YES;
            }
        }
    }
    if (r) DNSServiceRefDeallocate(r);
    return ok;
}
/// 线路等级：0 原生 USB 网卡，1 usbmux，2 局域网，3 AWDL
typedef struct { struct sockaddr_in6 addr; uint32_t ifi; char ifname[IF_NAMESIZE]; } Peer;
typedef struct { char name[256], type[64], domain[256]; uint32_t ifi; } Found;
typedef struct { Found f[16]; int n; } BrowseCtx;
static void browseAllCB(DNSServiceRef r, DNSServiceFlags f, uint32_t ifi, DNSServiceErrorType e, const char *name, const char *type, const char *dom, void *c) {
    BrowseCtx *x = c; if (e || !(f & kDNSServiceFlagsAdd) || x->n >= 16) return;
    Found *F = &x->f[x->n++]; strlcpy(F->name, name, sizeof F->name); strlcpy(F->type, type, sizeof F->type); strlcpy(F->domain, dom, sizeof F->domain); F->ifi = ifi;
}
#include <ifaddrs.h>
#include <net/if_media.h>
#include <sys/ioctl.h>
/// 网卡还在、而且链路是激活的（拔线后 USB 网卡要么消失，要么还在但链路变成"未激活"——只看 UP/RUNNING 标志看不出来）
static BOOL ifUp(const char *name) {
    struct ifaddrs *ia; BOOL found = NO; if (getifaddrs(&ia)) return YES;
    for (struct ifaddrs *p = ia; p; p = p->ifa_next) if (!strcmp(p->ifa_name, name) && (p->ifa_flags & IFF_UP)) { found = YES; break; }
    freeifaddrs(ia); if (!found) return NO;
    int s = socket(AF_INET, SOCK_DGRAM, 0); if (s < 0) return YES;
    struct ifmediareq m; memset(&m, 0, sizeof m); strlcpy(m.ifm_name, name, sizeof m.ifm_name);
    BOOL up = YES; if (ioctl(s, SIOCGIFMEDIA, &m) == 0 && (m.ifm_status & IFM_AVALID) && !(m.ifm_status & IFM_ACTIVE)) up = NO;
    close(s); return up;
}
static BOOL isWirelessIf(const char *n) { return !strcmp(n, "en0") || !strncmp(n, "awdl", 4) || !strncmp(n, "llw", 3); }
/// 找到通过"有线 USB 网卡"可达的 iPad（每张网卡一个地址）
static int findUSBNetPeers(Peer *out, int max) {
    BrowseCtx x = {0}; DNSServiceRef r = NULL; int n = 0;
    if (DNSServiceBrowse(&r, 0, kDNSServiceInterfaceIndexAny, "_padview._tcp", NULL, browseAllCB, &x)) return 0;
    int fd = DNSServiceRefSockFD(r); CFAbsoluteTime end = CFAbsoluteTimeGetCurrent() + 0.6;
    while (CFAbsoluteTimeGetCurrent() < end) {
        fd_set s; FD_ZERO(&s); FD_SET(fd, &s); struct timeval tv = {0, 100000};
        if (select(fd + 1, &s, NULL, NULL, &tv) > 0) DNSServiceProcessResult(r);
    }
    DNSServiceRefDeallocate(r);
    for (int i = 0; i < x.n && n < max; i++) {
        char ifn[IF_NAMESIZE] = ""; if (!if_indextoname(x.f[i].ifi, ifn) || isWirelessIf(ifn) || !strncmp(ifn, "lo", 2) || !strncmp(ifn, "utun", 4) || !ifUp(ifn)) continue;   // 已拔掉的网卡（发现服务还缓存着）不试
        AwdlCtx a = {0}; DNSServiceRef q = NULL;
        strlcpy(a.name, x.f[i].name, sizeof a.name); strlcpy(a.type, x.f[i].type, sizeof a.type); strlcpy(a.domain, x.f[i].domain, sizeof a.domain); a.stage = 1;
        if (!DNSServiceResolve(&q, 0, x.f[i].ifi, a.name, a.type, a.domain, resolveCB, &a) && pump(q, &a, 2, 1)) {
            DNSServiceRefDeallocate(q); q = NULL;
            if (!DNSServiceGetAddrInfo(&q, 0, x.f[i].ifi, kDNSServiceProtocol_IPv6, a.host, addrCB, &a) && pump(q, &a, 3, 1)) {
                a.addr.sin6_port = a.port; out[n].addr = a.addr; out[n].ifi = x.f[i].ifi; strlcpy(out[n].ifname, ifn, IF_NAMESIZE); n++;
            }
        }
        if (q) DNSServiceRefDeallocate(q);
    }
    return n;
}
/// 整帧校验和（无损验证用）：CRC32C 四路，按行累加
static uint64_t frameHash(const uint8_t *buf, size_t bpr, int w, int h) {
    uint64_t acc = 0;
    for (int y = 0; y < h; y++) { const uint64_t *q = (const uint64_t *)(buf + (size_t)y * bpr); uint32_t a = y, b = ~y;
        for (int i = 0; i < w / 2; i += 2) { a = __crc32cd(a, q[i]); b = __crc32cd(b, q[i + 1]); }
        acc = acc * 0x100000001B3ull ^ (((uint64_t)a << 32) | b); }
    return acc;
}
static int routeRank(NSString *r) { return [r hasPrefix:@"USBNET"] ? 0 : [r isEqual:@"USB"] ? 1 : [r isEqual:@"LAN"] ? 2 : 3; }

static int connectAddr6T(const struct sockaddr_in6 *a, int secs);
static int connectAddr6(const struct sockaddr_in6 *a) { return connectAddr6T(a, 1); }   // USB 网卡：对方就在线的另一头，1 秒连不上就是不通
static int connectAddr6T(const struct sockaddr_in6 *a, int secs) {
    int fd = socket(AF_INET6, SOCK_STREAM, 0);
    int fl = fcntl(fd, F_GETFL); fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    connect(fd, (const void *)a, sizeof *a);
    fd_set w; FD_ZERO(&w); FD_SET(fd, &w); struct timeval tv = {secs, 0}; int err = 0; socklen_t el = sizeof err;
    if (select(fd + 1, NULL, &w, NULL, &tv) != 1 || getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &el) || err) { close(fd); return -1; }
    fcntl(fd, F_SETFL, fl);
    return fd;
}

static pthread_mutex_t gWriteMu[NCONN] = {PTHREAD_MUTEX_INITIALIZER, PTHREAD_MUTEX_INITIALIZER};   // 同一连接上帧数据和光标消息不能交错
static BOOL writeAll(int fd, const void *b, size_t n);
static void netSim(size_t n) {   // 测试台弱网：25MB/s 带宽 + 每 3 秒左右一次 150ms 断流
    static double next, outageAt; static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
    if (!getenv("PADTEST")) return;
    pthread_mutex_lock(&mu);
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts); double now = ts.tv_sec + ts.tv_nsec / 1e9;
    if (!outageAt) outageAt = now + 3;
    if (now >= outageAt) { next = MAX(next, now) + 0.150; outageAt = now + 2.5 + (arc4random_uniform(1000) / 1000.0); }
    if (next < now) next = now; double t = next; next += n / 25e6;
    pthread_mutex_unlock(&mu);
    for (;;) { clock_gettime(CLOCK_MONOTONIC, &ts); double d = t - (ts.tv_sec + ts.tv_nsec / 1e9); if (d <= 0) break; usleep((useconds_t)(d * 1e6)); }
}
static BOOL writeAll(int fd, const void *b, size_t n) {
    netSim(n);
    const uint8_t *p = b;
    while (n) { ssize_t r = write(fd, p, n); if (r <= 0) return NO; p += r; n -= r; }
    return YES;
}


static void put16(uint8_t **p, uint16_t v) { (*p)[0] = v >> 8; (*p)[1] = v; *p += 2; }
static void put32(uint8_t **p, uint32_t v) { (*p)[0] = v >> 24; (*p)[1] = v >> 16; (*p)[2] = v >> 8; (*p)[3] = v; *p += 4; }

#pragma mark - 无线 UDP 传输（分片 + XOR 纠错 + ACK 流控 + NACK 选择重传 + 单线程匀速发送）
// 包头 20 字节: [u32 session][u32 seq][u32 msgLen][u16 idx][u16 nfrag][u8 slot][u8 kind 0数据 1校验][u16 0] + 数据（≤1380）
// iPad → Mac: [u32 session][u8 kind 2=ACK 3=NACK][u32 ackSeq][u16 n]{[u32 seq][u16 idx 0xFFFF=整条]}
enum { UC = 1380, UG = 4, URING = 512 };
static int gUdp = -1;
static uint32_t gUdpSess, gUdpSeq;
static volatile uint32_t gUdpAck;
static NSData *gRing[URING]; static uint8_t gRingSlot[URING]; static NSMutableData *gRetxAt[URING];   // 每片上次重传时间
static pthread_mutex_t gUdpMu = PTHREAD_MUTEX_INITIALIZER; static pthread_cond_t gUdpCv = PTHREAD_COND_INITIALIZER;
typedef struct { uint32_t seq; uint16_t idx; uint8_t kind; } PktRef;
static PktRef *gQ, *gRQ; static int gQn, gQh, gQcap, gRQn, gRQh, gRQcap;   // 新数据队列 / 重传队列
static uint64_t gUdpPkts, gUdpRetx, gUdpNacks;
static double gRate = 20e6, gNextSend, gLastUp; static volatile uint64_t gWinPkts, gWinLost;
static double nowSec(void) { static mach_timebase_info_data_t tb; if (!tb.denom) mach_timebase_info(&tb); return (double)mach_absolute_time() * tb.numer / tb.denom / 1e9; }
static void qpush(PktRef **q, int *n, int *h, int *cap, PktRef r) {
    if (*n - *h == 0) *n = *h = 0;
    if (*n >= *cap) { if (*h > 0) { memmove(*q, *q + *h, (*n - *h) * sizeof **q); *n -= *h; *h = 0; } if (*n >= *cap) { *cap = *cap ? *cap * 2 : 4096; *q = realloc(*q, *cap * sizeof **q); } }
    (*q)[(*n)++] = r;
}
static void udpSendPkt(PktRef r) {   // 在发送线程里调用：从环里取消息，现做数据片或校验片
    pthread_mutex_lock(&gUdpMu); NSData *m = gRing[r.seq % URING]; int slot = gRingSlot[r.seq % URING]; pthread_mutex_unlock(&gUdpMu);
    if (!m || (int32_t)(gUdpSeq - r.seq) >= URING) return;
    uint32_t len = (uint32_t)m.length; const uint8_t *mb = m.bytes; int nfrag = (len + UC - 1) / UC;
    uint8_t pk[20 + UC]; uint8_t *p = pk; int dlen;
    put32(&p, gUdpSess); put32(&p, r.seq); put32(&p, len); put16(&p, r.idx); put16(&p, nfrag); *p++ = slot; *p++ = r.kind; put16(&p, 0);
    if (r.kind == 0) { int off = r.idx * UC; dlen = MIN(UC, (int)len - off); memcpy(p, mb + off, dlen); }
    else { memset(p, 0, UC); dlen = UC; for (int k = 0; k < UG && r.idx * UG + k < nfrag; k++) { int off = (r.idx * UG + k) * UC, dl = MIN(UC, (int)len - off); for (int b = 0; b < dl; b++) p[b] ^= mb[off + b]; } }
    // 匀速：每 100ms 按实际丢包率调速（超过 15% 才降，Wi‑Fi 基础丢包约 6–7% 不算拥塞）
    double now = nowSec();
    if (now - gLastUp > 0.1) { double lr = gWinPkts > 50 ? (double)gWinLost / gWinPkts : 0;
        if (lr > 0.15) gRate = MAX(gRate * 0.85, 8e6); else if (lr < 0.10) gRate = MIN(gRate * 1.04, 32e6);
        gWinPkts = gWinLost = 0; gLastUp = now; }
    if (gNextSend < now) gNextSend = now;
    while (nowSec() < gNextSend) { double d = gNextSend - nowSec(); if (d > 0.0003) usleep((useconds_t)(d * 8e5)); }
    gNextSend += (20 + dlen + 28) / gRate;
    send(gUdp, pk, 20 + dlen, 0); gUdpPkts++; gWinPkts++;
}
static void *udpSendLoop(void *x) {
    while (1) {
        pthread_mutex_lock(&gUdpMu);
        while (gRQn == gRQh && gQn == gQh) pthread_cond_wait(&gUdpCv, &gUdpMu);
        PktRef r; BOOL retx = gRQn > gRQh;
        r = retx ? gRQ[gRQh++] : gQ[gQh++];
        pthread_mutex_unlock(&gUdpMu);
        if (gUdp >= 0) { udpSendPkt(r); if (retx) gUdpRetx++; }
    }
    return NULL;
}
/// 一条消息（type 8 负载）入队：数据片 + 每 4 片 1 片校验；立即返回，不阻塞处理线程
static void udpSendMsg(const uint8_t *m, uint32_t len, int slot) {
    pthread_mutex_lock(&gUdpMu);
    uint32_t seq = ++gUdpSeq; int nfrag = (len + UC - 1) / UC;
    gRing[seq % URING] = [NSData dataWithBytes:m length:len]; gRingSlot[seq % URING] = slot; gRetxAt[seq % URING] = [NSMutableData dataWithLength:nfrag * sizeof(double)];
    for (int g = 0; g * UG < nfrag; g++) {
        for (int k = 0; k < UG && g * UG + k < nfrag; k++) qpush(&gQ, &gQn, &gQh, &gQcap, (PktRef){seq, (uint16_t)(g * UG + k), 0});
        qpush(&gQ, &gQn, &gQh, &gQcap, (PktRef){seq, (uint16_t)g, 1});
    }
    pthread_cond_signal(&gUdpCv); pthread_mutex_unlock(&gUdpMu);
}
static void *udpRecvLoop(void *x) {
    uint8_t b[2048];
    while (1) {
        int fd = gUdp; if (fd < 0) { usleep(10000); continue; }
        ssize_t r = recv(fd, b, sizeof b, 0); if (r < 11) { if (r < 0) usleep(1000); continue; }
        uint32_t sess = ((uint32_t)b[0] << 24) | (b[1] << 16) | (b[2] << 8) | b[3]; if (sess != gUdpSess) continue;
        int kind = b[4]; uint32_t ack = ((uint32_t)b[5] << 24) | (b[6] << 16) | (b[7] << 8) | b[8];
        if ((int32_t)(ack - gUdpAck) > 0) gUdpAck = ack;
        if (kind != 3) continue;
        int n = (b[9] << 8) | b[10]; const uint8_t *q = b + 11; gUdpNacks++; double now = nowSec();
        pthread_mutex_lock(&gUdpMu);
        for (int k = 0; k < n && q + 6 <= b + r; k++, q += 6) {   // 只入队，不在这里发；同一片 20ms 内只重传一次
            uint32_t seq = ((uint32_t)q[0] << 24) | (q[1] << 16) | (q[2] << 8) | q[3]; int idx = (q[4] << 8) | q[5];
            NSData *m = gRing[seq % URING]; NSMutableData *ra = gRetxAt[seq % URING];
            if (!m || !ra || (int32_t)(gUdpSeq - seq) >= URING) continue;
            int nfrag = (int)((m.length + UC - 1) / UC); double *at = ra.mutableBytes;
            int lo = idx == 0xFFFF ? 0 : idx, hi = idx == 0xFFFF ? nfrag - 1 : idx;
            for (int i = lo; i <= hi && i < nfrag; i++) { if (now - at[i] < 0.02) continue; at[i] = now; gWinLost++;
                qpush(&gRQ, &gRQn, &gRQh, &gRQcap, (PktRef){seq, (uint16_t)i, 0}); }
        }
        pthread_cond_signal(&gUdpCv); pthread_mutex_unlock(&gUdpMu);
    }
    return NULL;
}
static void udpOpen(int tcpfd, uint32_t sess) {
    struct sockaddr_storage a; socklen_t al = sizeof a;
    if (getpeername(tcpfd, (void *)&a, &al) || (a.ss_family != AF_INET && a.ss_family != AF_INET6)) return;
    if (a.ss_family == AF_INET) ((struct sockaddr_in *)&a)->sin_port = htons(7126); else ((struct sockaddr_in6 *)&a)->sin6_port = htons(7126);
    int fd = socket(a.ss_family, SOCK_DGRAM, 0), sb = 4 << 20;
    setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sb, sizeof sb);
    if (connect(fd, (void *)&a, al)) { close(fd); return; }
    pthread_mutex_lock(&gUdpMu);
    for (int i = 0; i < URING; i++) { gRing[i] = nil; gRetxAt[i] = nil; }
    gQn = gQh = gRQn = gRQh = 0; gUdpSess = sess; gUdpSeq = 0; gUdpAck = 0;
    int old = gUdp; gUdp = fd; if (old >= 0) close(old);
    pthread_mutex_unlock(&gUdpMu);
    static pthread_t tr, ts; if (!tr) { pthread_create(&tr, NULL, udpRecvLoop, NULL); pthread_create(&ts, NULL, udpSendLoop, NULL); }
}
static void udpClose(void) { int old = gUdp; gUdp = -1; if (old >= 0) close(old); }


#pragma mark - 运动层视频通道（UDP 7128，不重传：4 片 + 1 片 XOR 校验，丢了靠关键帧恢复）
// 包头 16 字节: [u32 session][u32 vseq][u16 idx][u16 nfrag][u8 kind 0数据 1校验][u24 编码完成时刻 ms]（iPad 按它排播放时间）
enum { VC = 1384, VG = 4 };
static int gVid = -1; static uint32_t gVidSess, gVidSeq; static double gVidNext, gVidRate = 40e6 / 8 * 5;   // 发包速度 = 码率的 5 倍：一帧摊开发，不一下子涌进 Wi‑Fi 排队
static uint64_t gVidPkts;
static double vnow(void) { static mach_timebase_info_data_t tb; if (!tb.denom) mach_timebase_info(&tb); return (double)mach_absolute_time() * tb.numer / tb.denom / 1e9; }
static void vidPace(int bytes) {
    double now = vnow(); if (gVidNext < now) gVidNext = now;
    while (vnow() < gVidNext) { double d = gVidNext - vnow(); if (d > 0.0003) usleep((useconds_t)(d * 8e5)); }
    gVidNext += bytes / gVidRate;
}
static BOOL vidLose(void) {   // 测试台：基础 1.5% 随机丢包 + 偶发成串丢包（Wi‑Fi 实测特征）
    static int burst; if (!getenv("PADTEST")) return NO;
    if (burst > 0) { burst--; return YES; }
    if (arc4random_uniform(1000) < 2) { burst = 20 + arc4random_uniform(200); return YES; }
    return arc4random_uniform(1000) < 15;
}
static double gVQWait, gVSendT;   // 统计：编码完到开始发的排队时间、发完一帧用的时间（取最大，每次回报清零）
static void vidSendFrame(const uint8_t *m, uint32_t len, uint32_t ts, double tEnc) {   // 在发送队列里调用
    if (gVid < 0) return;
    double t0 = vnow(); if (t0 - tEnc > gVQWait) gVQWait = t0 - tEnc;
    uint32_t seq = ++gVidSeq; int nfrag = (len + VC - 1) / VC;
    uint8_t pk[16 + VC], par[VC];
    for (int g = 0; g * VG < nfrag; g++) {
        memset(par, 0, VC);
        for (int k = 0; k < VG && g * VG + k < nfrag; k++) {
            int idx = g * VG + k, off = idx * VC, dl = MIN(VC, (int)len - off); uint8_t *p = pk;
            put32(&p, gVidSess); put32(&p, seq); put16(&p, idx); put16(&p, nfrag); *p++ = 0; *p++ = ts >> 16; *p++ = ts >> 8; *p++ = ts;
            memcpy(p, m + off, dl); for (int b = 0; b < dl; b++) par[b] ^= m[off + b];
            vidPace(16 + dl + 28); if (!vidLose()) send(gVid, pk, 16 + dl, 0); gVidPkts++;
        }
        uint8_t *p = pk; put32(&p, gVidSess); put32(&p, seq); put16(&p, g); put16(&p, nfrag); *p++ = 1; *p++ = ts >> 16; *p++ = ts >> 8; *p++ = ts;
        memcpy(p, par, VC); vidPace(16 + VC + 28); if (!vidLose()) send(gVid, pk, 16 + VC, 0); gVidPkts++;
    }
    if (vnow() - t0 > gVSendT) gVSendT = vnow() - t0;
}
static void vidOpen(int tcpfd, uint32_t sess) {
    struct sockaddr_storage a; socklen_t al = sizeof a;
    if (getpeername(tcpfd, (void *)&a, &al)) return;
    if (a.ss_family == AF_UNIX) {   // AWDL：画面连接是本机中转，视频通道也走 Network.framework
        int fd = awdlConnectUDP(7128); if (fd < 0) { LOG(@"AWDL 视频通道建立失败"); return; }
        gVidSess = sess; gVidSeq = 0; int old = gVid; gVid = fd; if (old >= 0) close(old); return;
    }
    if (a.ss_family == AF_INET) ((struct sockaddr_in *)&a)->sin_port = htons(7128); else ((struct sockaddr_in6 *)&a)->sin6_port = htons(7128);
    int fd = socket(a.ss_family, SOCK_DGRAM, 0), sb = 4 << 20; setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sb, sizeof sb);
    if (connect(fd, (void *)&a, al)) { close(fd); return; }
    gVidSess = sess; gVidSeq = 0; int old = gVid; gVid = fd; if (old >= 0) close(old);
}
static void vidClose(void) { int old = gVid; gVid = -1; if (old >= 0) close(old); }

#pragma mark - Host
@interface Host : NSObject
@end

@implementation Host {
    CGVirtualDisplay *_vd;
    CGDisplayStreamRef _ds;
    dispatch_queue_t _capQ, _workQ;
    int _fd[NCONN];
    NSString *_route; int _upgradeTick;
    int _lockSent; uint64_t _kpLast; NSData *_kpKey;   // 密码键盘
    BOOL _padActive, _audioOn, _audioPref; int _audioTick, _aGen; uint32_t _aSeq; float _lastVol; int _lastMute;   // 声音送 iPad
    int _busy; os_unfair_lock _pl; IOSurfaceRef _pending, _lastSurf; double _lastProcT; uint64_t _pendT, _curT; double _latSum, _latMax; int _latN; uint8_t _acc[NT];
    uint64_t *_HC, *_HS;
    @public CFMachPortRef _curTap; uint64_t _curHash;
    CGEventSourceRef _src; dispatch_queue_t _inQ; int _btn, _clicks; double _tiltX, _tiltY, _zoomAcc; BOOL _penEraser; BOOL _caps; CGEventFlags _mods; BOOL _fn; uint64_t _rawKeys; CFAbsoluteTime _lastDown; CGPoint _lastDownPt;   // 当前 / iPad 现有画面的行哈希（按竖条）
    uint8_t *_sent;                 // iPad 当前持有的画面（BGRA，W*H*4）
    BOOL _sentValid[NT];
    uint8_t *_out[NT];              // 每块压缩输出缓冲
    uint32_t _outLen[NT];
    uint8_t _codec[NT];
    int _ry[NT], _rh[NT];   // 每块实际发送的行范围
    int16_t _cvx[NT], _cvy[NT]; uint8_t _isCopy[NT];
    // 32×32 子块：每块最多 16 个像素矩形 / 16 个复制矩形
    uint8_t _pN[NT], _cN[NT]; uint16_t _pR[NT][16][4]; uint8_t _pCodec[NT][16]; uint32_t _pLen[NT][16], _pOff[NT][16];
    uint16_t _cR[NT][16][4]; int16_t _cV[NT][16][2]; uint8_t _sub[NT][16];   // 子块分类: 0 不变 1 像素 2+k 复制(候选 k)   // 任意方向位移：这一块整块等于"上一帧画面挪了 (vx,vy)"
    volatile int _tapCurX, _tapCurY; int _curHist[3][2]; int _lastVec[2]; uint64_t _copies;   // 光标位置历史（像素）、上次命中的位移
    uint32_t _frame;
    // —— 运动层（分层感知同步）——
    BOOL _motionOn;                       // 无线时开：持续在动的区域改走 HEVC
    uint8_t _act[NT], _owned[NT]; float _heat[NT]; double _heatT; uint64_t _tileH[NT]; BOOL _vRealDirty, _needFull, _fastCodec, _skipUSBOnce; NSString *_watchRoute; NSArray *_watchIfs; int _pendFds[NCONN]; NSString *_pendRoute; double _usbSeenT; BOOL _skipUSBNetOnce, _hbSeen, _skipLANOnce; double _lastRx; /* _fastCodec：这帧变化块多 → 用快的 LZ4（压缩时间比省下的流量更要紧） */ uint8_t _vChg[NT];   // _vChg：视频期间真的变过的块（补全时优先）   // _heat：每块最近的变化频度（按时间衰减，时间常数 100ms）         // 每块变化历史（位）/ 当前是否归 HEVC
    int _oX, _oY, _oW, _oH, _sentOX, _sentOY, _sentOW, _sentOH;   // 当前归属矩形（像素，按块对齐）/ 上次告诉 iPad 的
    uint32_t _regionId; double _lastActiveT, _shrinkSince;
    VTCompressionSessionRef _venc; int _vSessW, _vSessH, _vEncW, _vEncH; volatile BOOL _vNeedKey;
    uint64_t _vFrames, _vFrames2, _vBytes, _vKeys, _vDropped, _vPoolFail; volatile int _vQueued; dispatch_queue_t _vSendQ;
    dispatch_queue_t _sendQ[NCONN]; volatile int _lossInflight; uint8_t _lossDirty[NT]; uint64_t *_HP; uint64_t _skipLoss;   // 无损异步发送 / 攒着的变化 / 上一帧行哈希
    uint64_t _cbs, _frames, _bytes, _tiles, _skips, _moves, _idle; double _workMs; CFAbsoluteTime _statT;
}

- (instancetype)init {
    if ((self = [super init])) {
        for (int i = 0; i < NCONN; i++) _fd[i] = -1;
        _capQ = dispatch_queue_create("cap", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
        _workQ = dispatch_queue_create("work", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
        _sent = calloc((size_t)W * H * 4, 1);
        initKeymap(); _src = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
        _inQ = dispatch_queue_create("inject", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
        _HC = calloc((size_t)COLS * H, 8); _HS = calloc((size_t)COLS * H, 8); _pl = OS_UNFAIR_LOCK_INIT;
        _HP = calloc((size_t)COLS * H, 8);
        _vSendQ = dispatch_queue_create("vidsend", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
        for (int c = 0; c < NCONN; c++) _sendQ[c] = dispatch_queue_create("losssend", DISPATCH_QUEUE_SERIAL);
        for (int i = 0; i < NT; i++) _out[i] = malloc(T * T * 4 + 4096);
    }
    return self;
}

- (BOOL)makeDisplay {
    CGVirtualDisplayDescriptor *d = [CGVirtualDisplayDescriptor new];
    d.queue = dispatch_get_main_queue(); d.name = getenv("PADTEST") ? @"padlink-test" : @"iPad 120Hz";
    d.maxPixelsWide = W; d.maxPixelsHigh = H; d.sizeInMillimeters = CGSizeMake(263, 197);
    d.vendorID = 0x1234; d.productID = getenv("PADTEST") ? 0x0121 : 0x0120; d.serialNum = getenv("PADTEST") ? 2 : 1;
    // Display P3 原色 + D65 白点（与 iPad Pro 屏幕一致）
    if ([d respondsToSelector:@selector(setRedPrimary:)]) {
        d.redPrimary = CGPointMake(0.680, 0.320); d.greenPrimary = CGPointMake(0.265, 0.690);
        d.bluePrimary = CGPointMake(0.150, 0.060); d.whitePoint = CGPointMake(0.3127, 0.3290);
    } else LOG(@"descriptor 不支持设置原色");
    _vd = [[CGVirtualDisplay alloc] initWithDescriptor:d];
    CGVirtualDisplaySettings *s = [CGVirtualDisplaySettings new]; s.hiDPI = 1;
    double hz = getenv("VHZ") ? atof(getenv("VHZ")) : 120;
    s.modes = @[[[CGVirtualDisplayMode alloc] initWithWidth:W / 2 height:H / 2 refreshRate:hz]];
    if (![_vd applySettings:s]) { LOG(@"applySettings failed"); return NO; }
    LOG(@"virtual display %u: %dx%d px @%.0fHz", _vd.displayID, W, H, hz);
    return YES;
}

// —— 行哈希（硬件 CRC32C，4 路并行，拼成 64 位）——
static inline uint64_t rowHash(const uint8_t *p, int bytes) {
    const uint64_t *q = (const uint64_t *)p; int n = bytes / 8, i = 0;
    uint32_t a = 0x12345678, b = 0x9abcdef0, c = 0x0f1e2d3c, d = 0x4b5a6978;
    for (; i + 4 <= n; i += 4) { a = __crc32cd(a, q[i]); b = __crc32cd(b, q[i + 1]); c = __crc32cd(c, q[i + 2]); d = __crc32cd(d, q[i + 3]); }
    for (; i < n; i++) a = __crc32cd(a, q[i]);
    uint64_t h = ((uint64_t)a << 32 | b) ^ (((uint64_t)c << 32 | d) * 0x9E3779B97F4A7C15ull);
    return h | 1;
}

/// 把变化块复制进 _sent 并 LZ4 压缩
/// 只编码块里 [ty, ty+th) 这几行（按行精确：滚动时一个块通常只有几行是新的）
- (void)encodeTile:(int)i src:(const uint8_t *)base stride:(size_t)bpr y0:(int)ty rows:(int)th {
    int tx = (i % COLS) * T, tw = MIN(T, W - tx);
    _ry[i] = ty; _rh[i] = th;
    size_t rowB = (size_t)tw * 4;
    uint8_t raw[T * T * 4];
    for (int y = 0; y < th; y++) {
        const uint8_t *s = base + (size_t)(ty + y) * bpr + tx * 4;
        memcpy(raw + y * rowB, s, rowB);
        memcpy(_sent + ((size_t)(ty + y) * W + tx) * 4, s, rowB);
    }
    size_t n = compression_encode_buffer(_out[i], T * T * 4, raw, rowB * th, NULL, COMPRESSION_LZ4_RAW);
    if (n == 0 || n >= rowB * th) { memcpy(_out[i], raw, rowB * th); _outLen[i] = (uint32_t)(rowB * th); _codec[i] = 0; }
    else { _outLen[i] = (uint32_t)n; _codec[i] = 1; }
}

/// 编码块 i 里的一个矩形（写进 _out[i] 的 off 处），并更新本地镜像 _sent；返回写入字节数
- (uint32_t)encodeRect:(int)i x:(int)rx y:(int)ry w:(int)rw h:(int)rh src:(const uint8_t *)base stride:(size_t)bpr off:(uint32_t)off codec:(uint8_t *)codec {
    size_t rowB = (size_t)rw * 4; uint8_t raw[T * T * 4];
    for (int y = 0; y < rh; y++) {
        const uint8_t *s = base + (size_t)(ry + y) * bpr + rx * 4;
        memcpy(raw + y * rowB, s, rowB); memcpy(_sent + ((size_t)(ry + y) * W + rx) * 4, s, rowB);
    }
    // 无线（带宽是瓶颈）用 LZFSE：压缩率约为 LZ4 的 2 倍；USB 用更快的 LZ4。都是无损
    BOOL wifi = gWirelessCodec && !_fastCodec; compression_algorithm alg = wifi ? COMPRESSION_LZFSE : COMPRESSION_LZ4_RAW;
    size_t n = compression_encode_buffer(_out[i] + off, T * T * 4 + 4096 - off, raw, rowB * rh, NULL, alg);
    if (n == 0 || n >= rowB * rh) { memcpy(_out[i] + off, raw, rowB * rh); *codec = 0; return (uint32_t)(rowB * rh); }
    *codec = wifi ? 2 : 1; return (uint32_t)n;
}

enum { MAXD = 512, HTS = 8192, SB = 32 };
/// 复制源是否可信：源矩形覆盖的块既不归 HEVC（iPad 上是有损像素），也不在待补全（镜像过期）
static BOOL srcUsable(const uint8_t *owned, const BOOL *valid, int sx, int sy, int w, int h) {
    for (int ty = sy / T; ty <= (sy + h - 1) / T; ty++) for (int tx = sx / T; tx <= (sx + w - 1) / T; tx++) {
        int i = ty * COLS + tx; if (owned[i] || !valid[i]) return NO; }
    return YES;
}
/// 竖条 c 的整体平移量（hc = 当前行哈希，hs = iPad 现有行哈希）
static int stripShift(const uint64_t *hc, const uint64_t *hs, int changedRows) {
    if (changedRows < 32) return 0;
    static __thread uint64_t *tk; static __thread int32_t *tv;
    if (!tk) { tk = malloc(HTS * 8); tv = malloc(HTS * 4); }
    memset(tk, 0, HTS * 8);
    for (int y = 0; y < H; y++) {   // 重复的行（空白、纯色）不参与投票
        uint32_t i = (uint32_t)(hs[y] >> 20) & (HTS - 1);
        while (tk[i] && tk[i] != hs[y]) i = (i + 1) & (HTS - 1);
        if (!tk[i]) { tk[i] = hs[y]; tv[i] = y; } else tv[i] = -1;
    }
    int hist[2 * MAXD + 1]; memset(hist, 0, sizeof hist);
    for (int y = 0; y < H; y++) {
        if (hc[y] == hs[y]) continue;
        uint32_t i = (uint32_t)(hc[y] >> 20) & (HTS - 1);
        while (tk[i] && tk[i] != hc[y]) i = (i + 1) & (HTS - 1);
        if (!tk[i] || tv[i] < 0) continue;
        int dy = y - tv[i];
        if (dy && abs(dy) <= MAXD) hist[dy + MAXD]++;
    }
    int best = 0, bc = 0;
    for (int k = 0; k <= 2 * MAXD; k++) if (hist[k] > bc) { bc = hist[k]; best = k - MAXD; }
    return (bc >= 48 && bc * 3 >= changedRows) ? best : 0;
}

- (void)process:(IOSurfaceRef)surf dirty:(const uint8_t *)dirty {
    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
    IOSurfaceLock(surf, kIOSurfaceLockReadOnly, NULL);
    const uint8_t *base = IOSurfaceGetBaseAddress(surf);
    size_t bpr = IOSurfaceGetBytesPerRow(surf);
    {   // 运动判定按时间算，不按处理了几帧算（补全/补发的空帧不会把"热度"冲掉，也不会把它续上）
        double now = CFAbsoluteTimeGetCurrent(), k = _heatT ? exp(-(now - _heatT) / 0.1) : 0; _heatT = now;
        BOOL allDirty = YES; for (int i = 0; i < NT && allDirty; i++) allDirty = dirty[i];
        // 按真实像素变化算（系统报的脏区域常常一大片，实际只变一点）：脏块逐块算哈希，和上次比
        uint8_t *real = calloc(NT, 1); uint64_t *TH = _tileH;
        dispatch_apply(NT, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^(size_t i) {
            if (!dirty[i]) return;
            int tx = (int)(i % COLS) * T, ty = (int)(i / COLS) * T, tw = MIN(T, W - tx), th = MIN(T, H - ty);
            uint64_t h = 1469598103934665603ULL;
            for (int y = 0; y < th; y++) h = h * 1099511628211ULL ^ rowHash(base + (size_t)(ty + y) * bpr + tx * 4, tw * 4);
            if (h != TH[i]) { real[i] = 1; TH[i] = h; }
        });
        for (int i = 0; i < NT; i++) _heat[i] = (float)(_heat[i] * k + (real[i] && !allDirty ? 1 : 0));
        BOOL vd = NO; for (int i = 0; i < NT; i++) if (_owned[i] && real[i]) { vd = YES; _vChg[i] = 1; }
        _vRealDirty = vd; free(real);
    }
    BOOL vDirty = _vNeedKey || _vRealDirty;   // 运动区域里像素真的变了才编码
    // 上一帧无损还在路上（弱网时会阻塞）：这帧只做运动层，变化攒着下次一起发——运动层永远不被无损拖住
    if (_lossInflight > 0 && _fd[0] >= 0) {
        for (int i = 0; i < NT; i++) _lossDirty[i] |= dirty[i];
        double ta = CFAbsoluteTimeGetCurrent();
        [self updateMotionRegion:dirty full:NO];
        double tb = CFAbsoluteTimeGetCurrent();
        if (_oW && (vDirty || _vNeedKey)) [self encodeRegion:base stride:bpr];
        double tc = CFAbsoluteTimeGetCurrent();
        if (tc - t0 > 0.1) LOG(@"[慢] 跳过帧 %.0fms：区域判定 %.0f 编码 %.0f", (tc - t0) * 1000, (tb - ta) * 1000, (tc - tb) * 1000);
        IOSurfaceUnlock(surf, kIOSurfaceLockReadOnly, NULL);
        _skipLoss++; _workMs += (CFAbsoluteTimeGetCurrent() - t0) * 1000; return;
    }
    uint8_t dirtyAll[NT]; for (int i = 0; i < NT; i++) dirtyAll[i] = dirty[i] | _lossDirty[i];
    memset(_lossDirty, 0, NT); dirty = dirtyAll;
    // full = 新连接（全部块都无效）；部分块无效（运动层释放后待补全）只按块处理，不拖累整帧
    int ninv = 0; for (int i = 0; i < NT; i++) ninv += !_sentValid[i];
    BOOL full = _needFull && ninv == NT; _needFull = NO;   // 只有新连接才整屏重发；整屏视频结束后的补全按块分批
    // 补全分批：每帧最多补 24 块（约 1.5MB 原始像素），其余留到后面几帧——一条无损消息不会大到堵住网络几百毫秒
    uint8_t *defer = calloc(NT, 1);
    double tR0 = CFAbsoluteTimeGetCurrent();
    [self updateMotionRegion:dirty full:full];
    double tR1 = CFAbsoluteTimeGetCurrent();
    // （放在区域判定之后：刚释放的块这一帧就要参与分批）
    // 先补视频期间真的变过的块（每帧 12 块），没变过的块（视频画面和原图几乎一样）每帧只补 4 块，不挡正常更新
    if (!full) {
        int nb = 0, nq = 0;
        for (int i = 0; i < NT; i++) if (!_sentValid[i] && !_owned[i] && _vChg[i]) { if (nb++ >= 12) defer[i] = 1; }
        for (int i = 0; i < NT; i++) if (!_sentValid[i] && !_owned[i] && !_vChg[i]) { if (nb > 0 || nq++ >= 4) defer[i] = 1; }
        for (int i = 0; i < NT; i++) if (!defer[i] && !_owned[i]) _vChg[i] = 0;
    }
    uint8_t *sd = calloc(COLS, 1);
    for (int i = 0; i < NT; i++) if (full || dirty[i] || (!_sentValid[i] && !defer[i])) sd[i % COLS] = 1;
    uint64_t *HC = _HC, *HS = _HS;
    int *shift = calloc(COLS, sizeof(int)), *chg = calloc(COLS, sizeof(int));
    // 1) 当前画面行哈希 + 每条的平移量
    dispatch_apply(COLS, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^(size_t c) {
        if (!sd[c]) return;
        int x = (int)c * T, bytes = MIN(T, W - x) * 4;
        uint64_t *hc = HC + c * H, *hs = HS + c * H; int n = 0;
        for (int y = 0; y < H; y++) { hc[y] = rowHash(base + (size_t)y * bpr + x * 4, bytes); n += hc[y] != hs[y]; }
        chg[c] = n;
        if (!full) shift[c] = stripShift(hc, hs, n);
    });
    // 1a) 内容是否真的在变：与上一帧抓到的画面比（不是"发没发"），补全/首帧不算运动
    uint8_t *cc = calloc(NT, 1); uint64_t *HP = _HP;
    dispatch_apply(COLS, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^(size_t c) {
        if (!sd[c]) return;
        const uint64_t *hc = HC + c * H; uint64_t *hp = HP + c * H;
        for (int r = 0; r < ROWS; r++) { int y0 = r * T, y1 = MIN(H, y0 + T); for (int y = y0; y < y1; y++) if (hc[y] != hp[y]) { cc[r * COLS + c] = 1; break; } }
        memcpy(hp, hc, (size_t)H * 8);
    });
    // 1b) 已找到的平移量当候选，验证其它竖条（等宽文字、表格这类重复内容）
    if (!full) {
        int *cand = calloc(8, sizeof(int)), nc = 0;
        for (int c = 0; c < COLS && nc < 8; c++) if (shift[c]) { BOOL dup = NO; for (int k = 0; k < nc; k++) dup |= cand[k] == shift[c]; if (!dup) cand[nc++] = shift[c]; }
        if (nc) dispatch_apply(COLS, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^(size_t c) {
            if (!sd[c] || shift[c] || chg[c] < 32) return;
            const uint64_t *hc = HC + c * H, *hs = HS + c * H;
            int best = 0, bm = 0;
            for (int k = 0; k < nc; k++) {
                int dy = cand[k], m = 0, lo = MAX(0, dy), hi = MIN(H, H + dy);
                for (int y = lo; y < hi; y++) m += hc[y] == hs[y - dy];
                if (m > bm) { bm = m; best = dy; }
            }
            if (best && bm > (H - chg[c]) + chg[c] / 2) shift[c] = best;
        });
        free(cand);
    }
    // 3a) 任意方向位移候选：光标最近两帧的移动量 + 上次命中的位移（拖窗口时窗口跟着光标走）
    int cand[4][2], ncand = 0;
    {
        int cx = _tapCurX, cy = _tapCurY;   // 事件监听拿到的实时光标（CGEventCreate 在拖动时读不到最新位置）
        memmove(_curHist[1], _curHist[0], sizeof(int) * 4); _curHist[0][0] = cx; _curHist[0][1] = cy;
        int v1[2] = {_curHist[0][0] - _curHist[1][0], _curHist[0][1] - _curHist[1][1]};
        int v2[2] = {_curHist[1][0] - _curHist[2][0], _curHist[1][1] - _curHist[2][1]};
        int *vs[3] = {_lastVec, v1, v2};
        for (int k = 0; k < 3; k++) { if (!vs[k][0] && !vs[k][1]) continue; if (abs(vs[k][0]) > 600 || abs(vs[k][1]) > 600) continue;
            BOOL dup = NO; for (int j = 0; j < ncand; j++) dup |= cand[j][0] == vs[k][0] && cand[j][1] == vs[k][1];
            if (!dup) { cand[ncand][0] = vs[k][0]; cand[ncand][1] = vs[k][1]; ncand++; } }
    }
    if (ncand) memset(shift, 0, COLS * sizeof(int));
    for (int c = 0; c < COLS; c++) for (int r = 0; r < ROWS && shift[c]; r++) { int i = r * COLS + c; if (_owned[i] || !_sentValid[i]) shift[c] = 0; }   // 归属/待补全的竖条不做滚动平移
    if (getenv("DBGCOPY") && (_frame % 20) == 0) LOG(@"[dbg] cursor %d,%d hist1 %d,%d ncand %d c0 %d,%d", _curHist[0][0], _curHist[0][1], _curHist[1][0], _curHist[1][1], ncand, ncand ? cand[0][0] : 0, ncand ? cand[0][1] : 0);   // 光标在动（拖窗口等）：这一帧不做竖向滚动平移，交给任意方向复制
    // 2) 合并相邻同 dy 的竖条 → 平移指令；在 _sent 和行哈希上同步执行
    int mx[COLS], mw[COLS], mdy[COLS], nm = 0;
    for (int c = 0; c < COLS; ) {
        if (!shift[c]) { c++; continue; }
        int e = c; while (e + 1 < COLS && shift[e + 1] == shift[c]) e++;
        mx[nm] = c * T; mw[nm] = MIN((e + 1) * T, W) - c * T; mdy[nm] = shift[c]; nm++;
        c = e + 1;
    }
    uint8_t *sent = _sent;
    dispatch_apply(COLS, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^(size_t c) {
        int dy = shift[c]; if (!dy) return;
        int x = (int)c * T; size_t rb = (size_t)MIN(T, W - x) * 4; uint64_t *hs = HS + c * H;
        if (dy > 0) for (int y = H - 1; y >= dy; y--) { memcpy(sent + ((size_t)y * W + x) * 4, sent + ((size_t)(y - dy) * W + x) * 4, rb); hs[y] = hs[y - dy]; }
        else        for (int y = 0; y < H + dy; y++) { memcpy(sent + ((size_t)y * W + x) * 4, sent + ((size_t)(y - dy) * W + x) * 4, rb); hs[y] = hs[y - dy]; }
    });
    // 3a') 精确找位移：抽几块"变了的块"当探针，在候选位移 ±24 像素邻域里找真正的位移（先比 3 行，再整块逐像素核对）
    if (ncand && !full) {
        int probes[8], np = 0, nchgT = 0;
        for (int i = 0; i < NT; i++) { int c = i % COLS; if (!sd[c] || !_sentValid[i] || _owned[i]) continue;
            const uint64_t *hc = HC + c * H, *hs = HS + c * H; int ty = (i / COLS) * T, th = MIN(T, H - ty), d = 0;
            for (int y = ty; y < ty + th && !d; y++) d = hc[y] != hs[y];
            if (d) { nchgT++; if (np < 8 && (nchgT % 3) == 1) probes[np++] = i; } }
        int found[4][2], nf = 0, foundHits[4] = {0};
        for (int k = 0; k < ncand && nf < 4; k++) for (int oy = -24; oy <= 24; oy++) for (int ox = -24; ox <= 24; ox++) {
            int vx = cand[k][0] + ox, vy = cand[k][1] + oy; if (!vx && !vy) continue;
            BOOL dup = NO; for (int j = 0; j < nf; j++) dup |= found[j][0] == vx && found[j][1] == vy; if (dup) continue;
            int hits = 0;
            for (int q = 0; q < np; q++) {
                int i = probes[q], tx = (i % COLS) * T, ty = (i / COLS) * T, tw = MIN(T, W - tx), th = MIN(T, H - ty);
                int sx = tx - vx, sy = ty - vy; if (sx < 0 || sy < 0 || sx + tw > W || sy + th > H) continue;
                if (!srcUsable(_owned, _sentValid, sx, sy, tw, th)) continue;
                int rows[3] = {0, th / 2, th - 1}; BOOL ok = YES;
                for (int r = 0; r < 3 && ok; r++) ok = !memcmp(base + (size_t)(ty + rows[r]) * bpr + tx * 4, _sent + ((size_t)(sy + rows[r]) * W + sx) * 4, 64);   // 先比 16 像素，绝大多数位置立刻排除
                for (int r = 0; r < 3 && ok; r++) ok = !memcmp(base + (size_t)(ty + rows[r]) * bpr + tx * 4, _sent + ((size_t)(sy + rows[r]) * W + sx) * 4, (size_t)tw * 4);
                for (int y = 0; y < th && ok; y++) ok = !memcmp(base + (size_t)(ty + y) * bpr + tx * 4, _sent + ((size_t)(sy + y) * W + sx) * 4, (size_t)tw * 4);
                hits += ok;
            }
            if (hits) { found[nf][0] = vx; found[nf][1] = vy; foundHits[nf] = hits; nf++; if (nf >= 4) break; }
        }
        if (getenv("DBGCOPY")) LOG(@"[dbg] cand %d (%d,%d) probes %d/%d found %d (%d,%d hits %d)", ncand, ncand ? cand[0][0] : 0, ncand ? cand[0][1] : 0, np, nchgT, nf, nf ? found[0][0] : 0, nf ? found[0][1] : 0, nf ? foundHits[0] : 0);
        if (nf) {   // 用探针确认过的位移替换候选（命中多的在前）
            for (int a1 = 0; a1 < nf; a1++) for (int b1 = a1 + 1; b1 < nf; b1++) if (foundHits[b1] > foundHits[a1]) {
                int t0 = found[a1][0], t1 = found[a1][1], th2 = foundHits[a1];
                found[a1][0] = found[b1][0]; found[a1][1] = found[b1][1]; foundHits[a1] = foundHits[b1];
                found[b1][0] = t0; found[b1][1] = t1; foundHits[b1] = th2; }
            ncand = MIN(nf, 3); for (int k = 0; k < ncand; k++) { cand[k][0] = found[k][0]; cand[k][1] = found[k][1]; }
        }
    }
    // 3b) 逐块判定变化；对变了的块逐像素核对候选位移（只读 _sent，不写）
    BOOL *changed = calloc(NT, sizeof(BOOL));
    int *r0s = malloc(NT * sizeof(int)), *r1s = malloc(NT * sizeof(int));
    uint8_t *isCopy = _isCopy; int16_t *cvx = _cvx, *cvy = _cvy; int (*cnd)[2] = cand; int nc2 = ncand;
    memset(isCopy, 0, NT);
    memset(_pN, 0, sizeof _pN); memset(_cN, 0, sizeof _cN);   // 每帧清零：没变的块不能带着上一帧的复制/像素指令
    dispatch_apply(NT, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^(size_t i) {
        int c = (int)i % COLS, tx = c * T, ty = (int)(i / COLS) * T, th = MIN(T, H - ty), tw = MIN(T, W - tx);
        r0s[i] = -1;
        if (!sd[c] || self->_owned[i] || defer[i]) return;   // 归 HEVC 的块不走无损；排到后面补全的块这帧不碰
        const uint64_t *hc = HC + c * H, *hs = HS + c * H;
        int r0 = ty, r1 = ty + th - 1;
        if (!full && self->_sentValid[i]) {
            r0 = -1; for (int y = ty; y < ty + th; y++) if (hc[y] != hs[y]) { if (r0 < 0) r0 = y; r1 = y; }
            if (r0 < 0) return;
            if (gNoRowCrop) { r0 = ty; r1 = ty + th - 1; }
            for (int k = 0; k < nc2; k++) {   // 整块 == 上一帧挪过来的？
                int sx = tx - cnd[k][0], sy = ty - cnd[k][1];
                if (sx < 0 || sy < 0 || sx + tw > W || sy + th > H) continue;
                if (!srcUsable(self->_owned, self->_sentValid, sx, sy, tw, th)) continue;
                BOOL ok = YES;
                for (int y = 0; y < th && ok; y++) ok = !memcmp(base + (size_t)(ty + y) * bpr + tx * 4, sent + ((size_t)(sy + y) * W + sx) * 4, (size_t)tw * 4);
                if (ok) { isCopy[i] = 1; cvx[i] = cnd[k][0]; cvy[i] = cnd[k][1]; break; }
            }
            if (!isCopy[i]) {   // 整块对不上：拆成 32×32 子块分别判定（只读）
                uint8_t *sub = self->_sub[i];
                for (int sy0 = 0, q = 0; sy0 < th; sy0 += SB) for (int sx0 = 0; sx0 < tw; sx0 += SB, q++) {
                    int bx = tx + sx0, by = ty + sy0, bw = MIN(SB, tw - sx0), bh = MIN(SB, th - sy0); BOOL same = YES;
                    for (int y = 0; y < bh && same; y++) same = !memcmp(base + (size_t)(by + y) * bpr + bx * 4, sent + ((size_t)(by + y) * W + bx) * 4, (size_t)bw * 4);
                    if (same) { sub[q] = 0; continue; }
                    sub[q] = 1;
                    for (int k = 0; k < nc2; k++) {
                        int sx = bx - cnd[k][0], sy = by - cnd[k][1]; if (sx < 0 || sy < 0 || sx + bw > W || sy + bh > H) continue;
                        if (!srcUsable(self->_owned, self->_sentValid, sx, sy, bw, bh)) continue;
                        BOOL ok = YES; for (int y = 0; y < bh && ok; y++) ok = !memcmp(base + (size_t)(by + y) * bpr + bx * 4, sent + ((size_t)(sy + y) * W + sx) * 4, (size_t)bw * 4);
                        if (ok && !getenv("NOSUBCOPY")) { sub[q] = 2 + k; break; }
                    }
                }
            }
        }
        r0s[i] = r0; r1s[i] = r1;
    });
    { int nenc = 0; for (int i = 0; i < NT; i++) nenc += r0s[i] >= 0 && !isCopy[i]; _fastCodec = nenc > 40; }
    // 3c) 写入：复制块只更新本地镜像（内容已核对相同），其余块压缩
    int vote[4] = {0};
    for (int i = 0; i < NT; i++) if (isCopy[i]) for (int k = 0; k < ncand; k++) if (cand[k][0] == cvx[i] && cand[k][1] == cvy[i]) vote[k]++;
    dispatch_apply(NT, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^(size_t i) {
        if (r0s[i] < 0) return;
        int c = (int)i % COLS, tx = c * T, ty = (int)(i / COLS) * T, th = MIN(T, H - ty), tw = MIN(T, W - tx);
        const uint64_t *hc = HC + c * H; uint64_t *hs = HS + c * H;
        self->_pN[i] = 0; self->_cN[i] = 0;
        if (isCopy[i]) {
            for (int y = ty; y < ty + th; y++) memcpy(sent + ((size_t)y * W + tx) * 4, base + (size_t)y * bpr + tx * 4, (size_t)tw * 4);
            self->_cN[i] = 1; uint16_t *r = self->_cR[i][0]; r[0] = tx; r[1] = ty; r[2] = tw; r[3] = th; self->_cV[i][0][0] = cvx[i]; self->_cV[i][0][1] = cvy[i];
        } else if (full || !self->_sentValid[i]) {   // 首帧/新连接：整块（按行裁剪）
            uint8_t cd; uint32_t n = [self encodeRect:(int)i x:tx y:r0s[i] w:tw h:r1s[i] - r0s[i] + 1 src:base stride:bpr off:0 codec:&cd];
            self->_pN[i] = 1; uint16_t *r = self->_pR[i][0]; r[0] = tx; r[1] = r0s[i]; r[2] = tw; r[3] = r1s[i] - r0s[i] + 1;
            self->_pCodec[i][0] = cd; self->_pLen[i][0] = n; self->_pOff[i][0] = 0; changed[i] = YES;
        } else {   // 子块：同类相邻的合并成一个矩形（横向）
            const uint8_t *sub = self->_sub[i]; uint32_t off = 0; int cols = (tw + SB - 1) / SB;
            for (int sy0 = 0, row = 0; sy0 < th; sy0 += SB, row++) {
                int bh = MIN(SB, th - sy0);
                for (int c0 = 0; c0 < cols; ) {
                    int kind = sub[row * cols + c0], c1 = c0; while (c1 + 1 < cols && sub[row * cols + c1 + 1] == kind) c1++;
                    int bx = tx + c0 * SB, by = ty + sy0, bw = MIN(tx + tw, tx + (c1 + 1) * SB) - bx;
                    if (kind == 1) {
                        uint8_t cd; uint32_t n = [self encodeRect:(int)i x:bx y:by w:bw h:bh src:base stride:bpr off:off codec:&cd];
                        int q = self->_pN[i]++; uint16_t *r = self->_pR[i][q]; r[0] = bx; r[1] = by; r[2] = bw; r[3] = bh;
                        self->_pCodec[i][q] = cd; self->_pLen[i][q] = n; self->_pOff[i][q] = off; off += n;
                    } else if (kind >= 2) {
                        for (int y = 0; y < bh; y++) memcpy(sent + ((size_t)(by + y) * W + bx) * 4, base + (size_t)(by + y) * bpr + bx * 4, (size_t)bw * 4);
                        int q = self->_cN[i]++; uint16_t *r = self->_cR[i][q]; r[0] = bx; r[1] = by; r[2] = bw; r[3] = bh;
                        self->_cV[i][q][0] = cnd[kind - 2][0]; self->_cV[i][q][1] = cnd[kind - 2][1];
                    }
                    c0 = c1 + 1;
                }
            }
            if (self->_pN[i]) changed[i] = YES;
        }
        for (int y = ty; y < ty + th; y++) hs[y] = hc[y];
        self->_sentValid[i] = YES;
    });
    { int bk = -1, bv = 0; for (int k = 0; k < ncand; k++) if (vote[k] > bv) { bv = vote[k]; bk = k; }
      if (bk >= 0) { _lastVec[0] = cand[bk][0]; _lastVec[1] = cand[bk][1]; } else { _lastVec[0] = _lastVec[1] = 0; } }
    int ncopy = 0; for (int i = 0; i < NT; i++) ncopy += _cN[i];
    if (getenv("DBGCOPY") && ncand) { int nchg2 = 0; for (int i = 0; i < NT; i++) nchg2 += changed[i]; LOG(@"[dbg]   → copies %d, pixel tiles %d, final cand0 (%d,%d)", ncopy, nchg2, cand[0][0], cand[0][1]); }
    free(r0s); free(r1s);
    // 变化历史：无损块看这帧有没有发像素；HEVC 块看系统脏区（还在不在动）
    for (int i = 0; i < NT; i++) _act[i] = (uint8_t)((_act[i] << 1) | (full ? 0 : cc[i]));
    free(cc);
    double tE0 = CFAbsoluteTimeGetCurrent();
    if (_oW && (vDirty || _vNeedKey)) [self encodeRegion:base stride:bpr];
    double tE1 = CFAbsoluteTimeGetCurrent();
    if (tE1 - t0 > 0.1) LOG(@"[慢] 无损帧 %.0fms：区域判定 %.0f 无损分析+压缩 %.0f 区域编码 %.0f（全量=%d 待补全块=%d）", (tE1 - t0) * 1000, (tR1 - tR0) * 1000, (tE0 - tR1) * 1000, (tE1 - tE0) * 1000, full, ninv);
    IOSurfaceUnlock(surf, kIOSurfaceLockReadOnly, NULL);
    free(sd); free(shift); free(chg); free(defer);
    int nchg = 0; for (int i = 0; i < NT; i++) nchg += changed[i];
    BOOL ownChg = _oX != _sentOX || _oY != _sentOY || _oW != _sentOW || _oH != _sentOH;
    if (!nchg && !nm && !ncopy && !ownChg) { free(changed); _workMs += (CFAbsoluteTimeGetCurrent() - t0) * 1000; _idle++; return; }
    uint32_t frame = ++_frame;
    // 4) 每条连接发一份：[u32 frame][u8 nmoves]{[u16 x][u16 w][i16 dy]}[u16 n]{tile...}
    __block BOOL ok = YES; __block uint64_t bytes = 0;
    int *pmx = mx, *pmw = mw, *pmdy = mdy;
    dispatch_apply(NCONN, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^(size_t c) {
        int fd = self->_fd[c]; if (fd < 0) { ok = NO; return; }
        int moves = c == 0 ? nm : 0, copies = c == 0 ? ncopy : 0;
        size_t total = 4 + 1 + moves * 6 + 2 + copies * 12 + 2 + (c == 0 ? 12 : 0); int n = 0;
        for (int i = (int)c; i < NT; i += NCONN) if (changed[i]) for (int q = 0; q < self->_pN[i]; q++) { total += 13 + self->_pLen[i][q]; n++; }
        uint8_t *msg = malloc(5 + total), *p = msg;
        put32(&p, (uint32_t)total + 1); *p++ = 8; put32(&p, frame);
        *p++ = moves;
        for (int k = 0; k < moves; k++) { put16(&p, pmx[k]); put16(&p, pmw[k]); put16(&p, (uint16_t)(int16_t)pmdy[k]); }
        put16(&p, copies);   // 复制矩形: [u16 x][u16 y][u16 w][u16 h][i16 vx][i16 vy]，源 = (x-vx, y-vy)
        for (int i = 0; copies && i < NT; i++) for (int q = 0; q < self->_cN[i]; q++) {
            uint16_t *r = self->_cR[i][q]; put16(&p, r[0]); put16(&p, r[1]); put16(&p, r[2]); put16(&p, r[3]);
            put16(&p, (uint16_t)self->_cV[i][q][0]); put16(&p, (uint16_t)self->_cV[i][q][1]);
        }
        put16(&p, n);
        for (int i = (int)c; i < NT; i += NCONN) if (changed[i]) for (int q = 0; q < self->_pN[i]; q++) {
            uint16_t *r = self->_pR[i][q];
            put16(&p, r[0]); put16(&p, r[1]); put16(&p, r[2]); put16(&p, r[3]);
            *p++ = self->_pCodec[i][q]; put32(&p, self->_pLen[i][q]);
            memcpy(p, self->_out[i] + self->_pOff[i][q], self->_pLen[i][q]); p += self->_pLen[i][q];
        }
        if (c == 0) {   // 归属矩形：iPad 只在这个矩形里写 HEVC 像素（迟到的有损帧盖不到已补全的精确像素）
            put16(&p, self->_oX); put16(&p, self->_oY); put16(&p, self->_oW); put16(&p, self->_oH); put32(&p, self->_regionId);
        }
        if (gUdp >= 0) { udpSendMsg(msg + 5, (uint32_t)total, (int)c); free(msg); }   // 无线 UDP 版（默认关）
        else {   // 异步发：处理线程不等网络
            __sync_fetch_and_add(&self->_lossInflight, 1); size_t mlen = 5 + total;
            dispatch_async(self->_sendQ[c], ^{
                pthread_mutex_lock(&gWriteMu[c]); BOOL w = writeAll(fd, msg, mlen); pthread_mutex_unlock(&gWriteMu[c]);
                free(msg); __sync_fetch_and_sub(&self->_lossInflight, 1);
                if (!w) dispatch_async(self->_workQ, ^{ if (self->_fd[c] == fd) [self dropLink:@"write failed"]; });
            });
        }
        __sync_fetch_and_add(&bytes, 5 + total);
    });
    free(changed);
    BOOL allValid = YES; for (int i = 0; i < NT && allValid; i++) allValid = _sentValid[i];
    if (ok && gVerify && frame % 60 == 0 && !_oW && allValid) {   // 有运动层区域时镜像故意不更新，跳过校验   // 无损验证：告诉 iPad"这一帧之后你的画布应该是这个校验和"
        uint64_t hv = frameHash(_sent, (size_t)W * 4, W, H);
        uint8_t m[12] = {frame >> 24, frame >> 16, frame >> 8, frame, hv >> 56, hv >> 48, hv >> 40, hv >> 32, hv >> 24, hv >> 16, hv >> 8, hv};
        NSData *vm = [NSData dataWithBytes:m length:12]; dispatch_async(_sendQ[0], ^{ [self sendCtl:22 bytes:vm.bytes len:12]; });
    }
    if (ok) { _sentOX = _oX; _sentOY = _oY; _sentOW = _oW; _sentOH = _oH; }
    if (!ok) [self dropLink:@"write failed"];
    _frames++; _bytes += bytes; _tiles += nchg; _moves += nm ? 1 : 0; _copies += ncopy;
    { static mach_timebase_info_data_t tb; if (!tb.denom) mach_timebase_info(&tb);
      double lat = (double)(mach_absolute_time() - _curT) * tb.numer / tb.denom / 1e6;   // 合成器出帧 → 数据写进 socket
      if (lat > 0 && lat < 1000) { _latSum += lat; _latN++; if (lat > _latMax) _latMax = lat; } }
    _workMs += (CFAbsoluteTimeGetCurrent() - t0) * 1000;
}

/// 工作线程：总是处理"最新"那一帧，期间累积的脏区一并带上（跳帧不丢变化）

#pragma mark - 运动层：区域判定 / 归属 / HEVC 区域编码
static void vencCB(void *ref, void *src, OSStatus st, VTEncodeInfoFlags fl, CMSampleBufferRef sb) {
    if (st || !sb) return;
    [(__bridge Host *)ref encodedRegion:sb info:src];
}

/// 每帧开头：根据变化历史决定运动区域（只在无线时开），更新归属；离开归属的块标记待补全
- (void)updateMotionRegion:(const uint8_t *)dirty full:(BOOL)full {
    int nx = 0, ny = 0, nw = 0, nh = 0;
    if (_motionOn && !full) {
        int x0 = COLS, y0 = ROWS, x1 = -1, y1 = -1, na = 0;
        for (int i = 0; i < NT; i++) {
            // 持续在变（约 100ms 内变了 2 次以上）才算运动；光标闪烁、时钟跳秒、偶尔重绘都达不到
            BOOL active = _heat[i] >= 1.6f;
            if (!active) continue;
            na++; int c = i % COLS, r = i / COLS; x0 = MIN(x0, c); y0 = MIN(y0, r); x1 = MAX(x1, c); y1 = MAX(y1, r);
        }
        double now = CFAbsoluteTimeGetCurrent();
        // 整屏视频只给"大动作"（拖窗口、滚动、播放视频）：至少约 20 块在持续变化；已经在视频模式时 8 块就继续保持
        // 打字、文字流式输出、转圈这类小动画继续走无损（量小，Wi‑Fi 扛得住，而且清晰）
        if (gFullVid && na >= (_oW ? 8 : 20)) {   // 整屏视频：会话固定全屏，只建一次
            _lastActiveT = now;
            if (!_venc || _vSessW != W || _vSessH != H) [self makeRegionEncoder:W h:H];
            nx = 0; ny = 0; nw = W; nh = H;
        } else if (!gFullVid && na >= 4) {   // 至少 4 块在持续变化才算"运动"（光标闪烁、时钟跳秒不算）
            _lastActiveT = now;
            x0 = MAX(0, x0 - 1); y0 = MAX(0, y0 - 1); x1 = MIN(COLS - 1, x1 + 1); y1 = MIN(ROWS - 1, y1 + 1);   // 留一块余量
            int needW = MIN(W, (x1 + 1) * T) - x0 * T, needH = MIN(H, (y1 + 1) * T) - y0 * T;
            int sw = _vSessW, sh = _vSessH;
            // 会话只是"容器"：装不下就按 256 取整变大；持续 0.5 秒明显偏大（面积 < 一半）就缩小重建
            // 迟滞：扩大时一次留足余量（×1.25 + 256），缩小要连续 2 秒面积 < 35% 才做——避免拖动开头连续重建编码器
            if (_venc && (double)needW * needH < 0.35 * sw * sh) { if (!_shrinkSince) _shrinkSince = now; } else _shrinkSince = 0;
            if (!_venc || needW > sw || needH > sh || (_shrinkSince && now - _shrinkSince > 2.0)) {
                sw = MIN(W, ((int)(needW * 1.25) + 256 + 255) / 256 * 256); sh = MIN(H, ((int)(needH * 1.25) + 256 + 255) / 256 * 256);
                if ((double)sw * sh > 0.6 * W * H) { sw = W; sh = H; }   // 已经大半个屏：直接全屏会话，不再反复长大
                [self makeRegionEncoder:sw h:sh]; _shrinkSince = 0;
            }
            // 归属 = 真正在动的区域（按块对齐），不是会话大小
            nx = x0 * T; ny = y0 * T; nw = needW; nh = needH;
        } else if (_oW && now - _lastActiveT < 0.6) { nx = _oX; ny = _oY; nw = _oW; nh = _oH; }   // 刚停：保持 0.6 秒（手顿一下不算停，避免区域反复开关闪烁）
    }
    // 归属变化：离开归属的块 → 待补全（下一次无损按整块重发）
    for (int i = 0; i < NT; i++) {
        int tx = (i % COLS) * T, ty = (i / COLS) * T;
        BOOL own = nw && tx >= nx && tx < nx + nw && ty >= ny && ty < ny + nh;
        if (_owned[i] && !own) _sentValid[i] = NO;
        _owned[i] = own;
    }
    if (!nw && _oW) LOG(@"运动区域结束 → 无损补全");
    if (nw && !_oW) { _regionId++; _vNeedKey = YES; }   // 新区域：新编号 + 关键帧
    _oX = nx; _oY = ny; _oW = nw; _oH = nh;
}

- (void)makeRegionEncoder:(int)w h:(int)h {
    if (_venc) { VTCompressionSessionCompleteFrames(_venc, kCMTimeInvalid); VTCompressionSessionInvalidate(_venc); CFRelease(_venc); _venc = NULL; }
    // 像素预算：M1 硬件编码约 3.5 亿像素/秒；按 120fps 每帧最多约 2.9M 像素，超了就 2 倍缩小编码（iPad 放大）
    int ew = w, eh = h; if (gFullVid) { ew = (int)(w * gVidScale); eh = (int)(h * gVidScale); } else if ((double)w * h > 2.9e6) { ew = w / 2; eh = h / 2; }
    ew &= ~1; eh &= ~1;
    NSDictionary *spec = @{(id)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: @YES};
    NSDictionary *src = @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA), (id)kCVPixelBufferIOSurfacePropertiesKey: @{}};
    OSStatus e = VTCompressionSessionCreate(NULL, ew, eh, kCMVideoCodecType_HEVC, (__bridge CFDictionaryRef)spec, (__bridge CFDictionaryRef)src, NULL, vencCB, (__bridge void *)self, &_venc);
    if (e) { LOG(@"区域编码器创建失败 %d", (int)e); _venc = NULL; return; }
    int br = (gFullVid ? gVidMbps : MAX(8, MIN(60, (int)((double)ew * eh / 3.0e6 * 50)))) * 1000 * 1000;   // 码率：整屏 40Mbps；小区域随面积
    VTSessionSetProperty(_venc, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    VTSessionSetProperty(_venc, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
    VTSessionSetProperty(_venc, kVTCompressionPropertyKey_ExpectedFrameRate, (__bridge CFTypeRef)@(gFpsWifi));
    VTSessionSetProperty(_venc, kVTCompressionPropertyKey_AverageBitRate, (__bridge CFTypeRef)@(br));
    VTSessionSetProperty(_venc, kVTCompressionPropertyKey_DataRateLimits, (__bridge CFArrayRef)@[@(br / 8 * 3 / 2), @1]);
    // 每 12 帧（约 100ms）一个关键帧：Wi‑Fi 成串丢包时，卡顿最长不超过 100ms，不必等请求往返（VideoToolbox 解码器缺参考帧不能硬解）
    VTSessionSetProperty(_venc, kVTCompressionPropertyKey_MaxKeyFrameInterval, (__bridge CFTypeRef)@(getenv("GOP") ? atoi(getenv("GOP")) : gFullVid ? (int)gFpsWifi * 3 : MAX(6, (int)(gFpsWifi / 8))));   // 整屏关键帧大：1 秒一个，丢包靠 iPad 请求关键帧   // 约 125ms 一个关键帧
    VTSessionSetProperty(_venc, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main_AutoLevel);
    VTSessionSetProperty(_venc, kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_P3_D65);
    VTSessionSetProperty(_venc, kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2);
    VTSessionSetProperty(_venc, kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_sRGB);   // 和源画面（P3 + sRGB 曲线）完全一致：VideoToolbox 不做任何色彩转换，只做 RGB↔YCbCr
    VTCompressionSessionPrepareToEncodeFrames(_venc);
    _vSessW = w; _vSessH = h; _vEncW = ew; _vEncH = eh; _vNeedKey = YES;
    LOG(@"区域编码器 %dx%d（编码 %dx%d，%d Mbps）", w, h, ew, eh, br / 1000000);
}

/// 把归属矩形裁出来（必要时缩小），送硬件编码
- (void)encodeRegion:(const uint8_t *)base stride:(size_t)bpr {
    if (!_venc || gVid < 0) return;
    CVPixelBufferPoolRef pool = VTCompressionSessionGetPixelBufferPool(_venc); if (!pool) return;
    CVPixelBufferRef pb = NULL; if (CVPixelBufferPoolCreatePixelBuffer(NULL, pool, &pb) || !pb) { _vPoolFail++; return; }
    CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_P3_D65, kCVAttachmentMode_ShouldPropagate);   // 源像素就是 Display P3：标对，免得被当成 sRGB 再转一次（之前的偏色）
    CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVPixelBufferLockBaseAddress(pb, 0);
    uint8_t *dst = CVPixelBufferGetBaseAddress(pb); size_t dbpr = CVPixelBufferGetBytesPerRow(pb);
    OSType fmt = CVPixelBufferGetPixelFormatType(pb);
    // 归属矩形放在编码画面左上角，按会话的缩放比例缩放；iPad 用 (w,h) 与缩放比例还原
    int w = _oW, h = _oH, cw = (int)((long)w * _vEncW / _vSessW), ch = (int)((long)h * _vEncH / _vSessH);
    cw = MIN(cw, _vEncW); ch = MIN(ch, _vEncH);
    if (fmt == kCVPixelFormatType_32BGRA && cw > 0 && ch > 0) {
        vImage_Buffer src = {(void *)(base + (size_t)_oY * bpr + _oX * 4), (vImagePixelCount)h, (vImagePixelCount)w, bpr};
        vImage_Buffer d = {dst, (vImagePixelCount)ch, (vImagePixelCount)cw, dbpr};
        if (cw == w && ch == h) vImageCopyBuffer(&src, &d, 4, kvImageNoFlags);
        else vImageScale_ARGB8888(&src, &d, NULL, kvImageNoFlags);
    }
    CVPixelBufferUnlockBaseAddress(pb, 0);
    // 本帧的位置/尺寸随帧带出去（区域在动，编码画面跟着走）
    uint32_t meta[6] = {_regionId, (uint32_t)_oX, (uint32_t)_oY, (uint32_t)w, (uint32_t)h, (uint32_t)((cw << 16) | ch)};
    NSData *m = [NSData dataWithBytes:meta length:sizeof meta];
    NSDictionary *props = nil; if (_vNeedKey) { props = @{(id)kVTEncodeFrameOptionKey_ForceKeyFrame: @YES}; _vNeedKey = NO; }
    if (gVidBrDirty) { gVidBrDirty = NO; int br = gVidMbps * 1000 * 1000;
        VTSessionSetProperty(_venc, kVTCompressionPropertyKey_AverageBitRate, (__bridge CFTypeRef)@(br));
        VTSessionSetProperty(_venc, kVTCompressionPropertyKey_DataRateLimits, (__bridge CFArrayRef)@[@(br / 8 * 3 / 2), @1]);
        VTSessionSetProperty(_venc, kVTCompressionPropertyKey_ExpectedFrameRate, (__bridge CFTypeRef)@(gFpsWifi)); }
    VTCompressionSessionEncodeFrame(_venc, pb, CMTimeMake(++_vFrames, 120), kCMTimeInvalid, (__bridge CFDictionaryRef)props, (void *)CFBridgingRetain(m), NULL);
    CVPixelBufferRelease(pb);
}

/// 编码完成：组成区域帧经 UDP 发出
/// [u32 regionId][u16 x][u16 y][u16 w][u16 h][u16 encW][u16 encH][u8 key][u8 nps]{[u16 len][ps]}[AVCC]
- (void)encodedRegion:(CMSampleBufferRef)sb info:(void *)info {
    NSData *m = CFBridgingRelease(info); const uint32_t *meta = m.bytes;
    CFArrayRef att = CMSampleBufferGetSampleAttachmentsArray(sb, false);
    BOOL key = !(att && CFArrayGetCount(att) && CFDictionaryContainsKey(CFArrayGetValueAtIndex(att, 0), kCMSampleAttachmentKey_NotSync));
    CMFormatDescriptionRef fd = CMSampleBufferGetFormatDescription(sb);
    CMVideoDimensions dim = CMVideoFormatDescriptionGetDimensions(fd);
    NSMutableData *o = [NSMutableData dataWithLength:4 + 12 + 2]; uint8_t *p = o.mutableBytes;
    put32(&p, meta[0]); put16(&p, meta[1]); put16(&p, meta[2]); put16(&p, meta[3]); put16(&p, meta[4]); put16(&p, meta[5] >> 16); put16(&p, meta[5] & 0xFFFF);   // 编码画面里有效内容的尺寸
    *p++ = key;
    size_t nps = 0; if (key) CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, 0, NULL, NULL, &nps, NULL);
    *p++ = (uint8_t)nps;
    for (size_t k = 0; k < nps; k++) { const uint8_t *ps; size_t len; CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, k, &ps, &len, NULL, NULL);
        uint8_t l2[2] = {len >> 8, len}; [o appendBytes:l2 length:2]; [o appendBytes:ps length:len]; }
    CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb); size_t len = CMBlockBufferGetDataLength(bb);
    size_t off = o.length; [o setLength:off + len]; CMBlockBufferCopyDataBytes(bb, 0, len, (uint8_t *)o.mutableBytes + off);
    // 交给独立发送队列：编码回调线程绝不被网络节奏拖住（否则编码器缓冲池耗尽、悄悄丢帧）
    if (_vQueued > 4 && !key) { _vDropped++; _vNeedKey = YES; return; }   // 网络跟不上：丢旧的非关键帧，下一帧出关键帧
    __sync_fetch_and_add(&_vQueued, 1);
    double tEnc = vnow(); uint32_t ts = (uint32_t)(uint64_t)(tEnc * 1000) & 0xFFFFFF;
    dispatch_async(_vSendQ, ^{ vidSendFrame(o.bytes, (uint32_t)o.length, ts, tEnc); __sync_fetch_and_sub(&self->_vQueued, 1); });
    _vBytes += o.length; _vFrames2++; if (key) _vKeys++;
}

- (void)drain {
    while (1) {
        // 帧率上限：离上次处理不足 1/fps 就先等，等待期间新画面会替换 _pending（总处理最新一帧）
        double cap = gWirelessCodec ? gFpsWifi : gFpsUsb, wait = _lastProcT + 1.0 / cap - CFAbsoluteTimeGetCurrent();
        if (wait > 0 && wait < 0.05) usleep((useconds_t)(wait * 1e6));
        os_unfair_lock_lock(&_pl);
        IOSurfaceRef s = _pending; _pending = NULL; _curT = _pendT;
        uint8_t d[NT]; memcpy(d, _acc, NT); memset(_acc, 0, NT);
        if (!s) { _busy = 0; os_unfair_lock_unlock(&_pl); [self scheduleRepump]; return; }
        os_unfair_lock_unlock(&_pl);
        _lastProcT = CFAbsoluteTimeGetCurrent();
        // 无线流控：未确认的消息超过 4 条（2 帧）就先不发，变化会合并进下一帧——延迟不会越积越多
        for (int w = 0; gUdp >= 0 && (int32_t)(gUdpSeq - gUdpAck) > 4 && w < 60; w++) usleep(1000);
        if (_fd[0] >= 0) [self process:s dirty:d];
        if (_lastSurf) { IOSurfaceDecrementUseCount(_lastSurf); CFRelease(_lastSurf); }
        _lastSurf = s;   // 留着最新一帧：画面静止时还能继续补全、结束运动区域
    }
}
/// 画面静止但还有活没干完（攒着的变化 / 待补全的块 / 运动区域还没结束）：过一会儿用最新一帧再处理一次
- (void)scheduleRepump {
    BOOL more = _oW > 0;
    for (int i = 0; i < NT && !more; i++) more = _lossDirty[i] || (!_sentValid[i] && !_owned[i]);
    if (!more || !_lastSurf || _fd[0] < 0) return;
    double cap = gWirelessCodec ? gFpsWifi : gFpsUsb;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1e9 / cap)), _workQ, ^{
        os_unfair_lock_lock(&self->_pl);
        BOOL start = NO;
        if (!self->_pending && !self->_busy && self->_lastSurf) {
            CFRetain(self->_lastSurf); IOSurfaceIncrementUseCount(self->_lastSurf); self->_pending = self->_lastSurf; self->_pendT = mach_absolute_time();
            self->_busy = 1; start = YES;
        }
        os_unfair_lock_unlock(&self->_pl);
        if (start) [self drain];
    });
}

- (void)startStream {
    NSDictionary *o = @{(__bridge id)kCGDisplayStreamMinimumFrameTime: @(0.0), (__bridge id)kCGDisplayStreamShowCursor: @(!gLocalCursor),
                        (__bridge id)kCGDisplayStreamQueueDepth: @5,
                        (__bridge id)kCGDisplayStreamColorSpace: (__bridge_transfer id)CGColorSpaceCreateWithName(kCGColorSpaceDisplayP3)};
    _ds = CGDisplayStreamCreateWithDispatchQueue(_vd.displayID, W, H, 'BGRA', (__bridge CFDictionaryRef)o, _capQ,
        ^(CGDisplayStreamFrameStatus st, uint64_t t, IOSurfaceRef surf, CGDisplayStreamUpdateRef u) {
            if (st != kCGDisplayStreamFrameStatusFrameComplete || !surf) return;
            self->_cbs++;
            size_t n = 0; const CGRect *r = u ? CGDisplayStreamUpdateGetRects(u, kCGDisplayStreamUpdateDirtyRects, &n) : NULL;
            os_unfair_lock_lock(&self->_pl);
            if (!r) memset(self->_acc, 1, NT);
            for (size_t k = 0; k < n; k++) {
                int x0 = MAX(0, (int)floor(CGRectGetMinX(r[k]))) / T, x1 = MIN(W - 1, (int)ceil(CGRectGetMaxX(r[k])) - 1) / T;
                int y0 = MAX(0, (int)floor(CGRectGetMinY(r[k]))) / T, y1 = MIN(H - 1, (int)ceil(CGRectGetMaxY(r[k])) - 1) / T;
                for (int ty = y0; ty <= y1; ty++) for (int tx = x0; tx <= x1; tx++) self->_acc[ty * COLS + tx] = 1;
            }
            if (self->_pending) { IOSurfaceDecrementUseCount(self->_pending); CFRelease(self->_pending); self->_skips++; }
            CFRetain(surf); IOSurfaceIncrementUseCount(surf); self->_pending = surf; self->_pendT = t;
            BOOL start = !self->_busy; self->_busy = 1;
            os_unfair_lock_unlock(&self->_pl);
            if (start) dispatch_async(self->_workQ, ^{ [self drain]; });
        });
    if (!_ds || CGDisplayStreamStart(_ds)) { LOG(@"CGDisplayStream failed (需要 屏幕录制 权限)"); exit(3); }
    CGColorSpaceRef dcs = CGDisplayCopyColorSpace(_vd.displayID); CFStringRef nm = CGColorSpaceCopyName(dcs);
    LOG(@"display colorspace: %@ (wide gamut %d)", nm ?: CFSTR("(custom)"), CGColorSpaceIsWideGamutRGB(dcs)); if (nm) CFRelease(nm); CGColorSpaceRelease(dcs);
    LOG(@"stream started %dx%d BGRA, %d tiles of %d, %d conns", W, H, NT, T, NCONN);
}



#pragma mark - 多指手势 → 动作（设置在"系统设置 → iPadBook → 触控"，存于 com.ipadbook.settings 的 gestures）
static NSString *const kGestureKeys[14] = {nil, @"pinch2", @"dtap2", @"swipe2r", @"swipe2l", @"swipe3u", @"swipe3d", @"swipe3l", @"swipe3r", @"pinch4in", @"pinch4out", @"rotate2", @"pinch3in", @"pinch3out"};
static NSDictionary *gestureDefaults(void) {
    return @{@"pinch2": @"zoom", @"dtap2": @"smartzoom", @"swipe2r": @"back", @"swipe2l": @"forward",
             @"swipe3u": @"missioncontrol", @"swipe3d": @"appwindows", @"swipe3l": @"spaceright", @"swipe3r": @"spaceleft",
             @"pinch4in": @"launchpad", @"pinch4out": @"showdesktop", @"rotate2": @"rotate", @"pinch3in": @"launchpad", @"pinch3out": @"showdesktop"};
}
static NSString *gestureAction(NSString *key) {
    CFPreferencesAppSynchronize(CFSTR("com.ipadbook.settings"));   // 设置页改了立即生效
    CFPropertyListRef en = CFPreferencesCopyAppValue(CFSTR("gesturesEnabled"), CFSTR("com.ipadbook.settings"));
    BOOL on = !en || (CFGetTypeID(en) == CFBooleanGetTypeID() && CFBooleanGetValue(en)); if (en) CFRelease(en);
    if (!on) return @"none";
    NSDictionary *m = CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("gestures"), CFSTR("com.ipadbook.settings")));
    NSString *a = [m isKindOfClass:NSDictionary.class] ? m[key] : nil;
    return [a isKindOfClass:NSString.class] && a.length ? a : gestureDefaults()[key];
}
/// 未公开的 CGEvent 手势：type 29，字段 110 = IOHID 事件类型（8 缩放 5 旋转 22 智能缩放 61 开始 62 结束），113 缩放量，114 旋转角度，132 阶段（1 开始 2 变化 4 结束）
static void postTrackpadGesture(int hid, int phase, double zoom, double rot) {
    CGEventRef e = CGEventCreate(NULL); CGEventSetType(e, 29);
    CGEventSetIntegerValueField(e, 110, hid); if (phase) CGEventSetIntegerValueField(e, 132, phase);
    if (zoom != 0) CGEventSetDoubleValueField(e, 113, zoom); if (rot != 0) CGEventSetDoubleValueField(e, 114, rot);
    CGEventPost(kCGHIDEventTap, e); CFRelease(e);
}
/// "cmd+shift+t"、"ctrl+left"、"f11" → 按键
static BOOL parseCombo(NSString *combo, CGKeyCode *kc, CGEventFlags *fl) {
    static NSDictionary *keys; static dispatch_once_t once;
    dispatch_once(&once, ^{
        keys = @{@"a":@0,@"s":@1,@"d":@2,@"f":@3,@"h":@4,@"g":@5,@"z":@6,@"x":@7,@"c":@8,@"v":@9,@"b":@11,@"q":@12,@"w":@13,@"e":@14,@"r":@15,@"y":@16,@"t":@17,
                 @"1":@18,@"2":@19,@"3":@20,@"4":@21,@"6":@22,@"5":@23,@"=":@24,@"9":@25,@"7":@26,@"-":@27,@"8":@28,@"0":@29,@"]":@30,@"o":@31,@"u":@32,@"[":@33,@"i":@34,@"p":@35,
                 @"l":@37,@"j":@38,@"'":@39,@"k":@40,@";":@41,@"\\":@42,@",":@43,@"/":@44,@"n":@45,@"m":@46,@".":@47,@"`":@50,
                 @"return":@36,@"enter":@36,@"tab":@48,@"space":@49,@"delete":@51,@"backspace":@51,@"esc":@53,@"escape":@53,
                 @"left":@123,@"right":@124,@"down":@125,@"up":@126,@"home":@115,@"end":@119,@"pageup":@116,@"pagedown":@121,@"forwarddelete":@117,
                 @"f1":@122,@"f2":@120,@"f3":@99,@"f4":@118,@"f5":@96,@"f6":@97,@"f7":@98,@"f8":@100,@"f9":@101,@"f10":@109,@"f11":@103,@"f12":@111};
    });
    *fl = 0; BOOL have = NO;
    for (NSString *raw in [combo.lowercaseString componentsSeparatedByString:@"+"]) {
        NSString *p = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if ([p isEqual:@"cmd"] || [p isEqual:@"command"] || [p isEqual:@"⌘"]) *fl |= kCGEventFlagMaskCommand;
        else if ([p isEqual:@"shift"] || [p isEqual:@"⇧"]) *fl |= kCGEventFlagMaskShift;
        else if ([p isEqual:@"alt"] || [p isEqual:@"option"] || [p isEqual:@"opt"] || [p isEqual:@"⌥"]) *fl |= kCGEventFlagMaskAlternate;
        else if ([p isEqual:@"ctrl"] || [p isEqual:@"control"] || [p isEqual:@"⌃"]) *fl |= kCGEventFlagMaskControl;
        else if ([p isEqual:@"fn"]) *fl |= kCGEventFlagMaskSecondaryFn;
        else if (keys[p]) { *kc = [keys[p] unsignedShortValue]; have = YES; }
        else if (p.length) return NO;
    }
    if (*kc >= 123 && *kc <= 126) *fl |= kCGEventFlagMaskNumericPad | kCGEventFlagMaskSecondaryFn;   // 方向键要带这两个标志系统快捷键才认
    return have;
}
static void postCombo(NSString *combo) {
    CGKeyCode kc = 0; CGEventFlags fl = 0; if (!parseCombo(combo, &kc, &fl)) { LOG(@"手势：看不懂的快捷键 %@", combo); return; }
    for (int down = 1; down >= 0; down--) { CGEventRef e = CGEventCreateKeyboardEvent(NULL, kc, down); CGEventSetFlags(e, fl); CGEventPost(kCGHIDEventTap, e); CFRelease(e); }
}
static void runMissionControl(NSString *arg) {
    NSTask *t = [NSTask new]; t.executableURL = [NSURL fileURLWithPath:@"/System/Applications/Mission Control.app/Contents/MacOS/Mission Control"];
    t.arguments = arg ? @[arg] : @[]; [t launchAndReturnError:nil];
}
static void runDiscreteAction(NSString *a) {
    if ([a isEqual:@"none"]) return;
    if ([a isEqual:@"smartzoom"]) { postTrackpadGesture(61, 0, 0, 0); postTrackpadGesture(22, 0, 0, 0); postTrackpadGesture(62, 0, 0, 0); }
    else if ([a isEqual:@"back"] || [a isEqual:@"forward"]) {
        // 看图类 App（照片、预览、快速查看）翻上一张/下一张用方向键；其他（浏览器、访达等）用 ⌘[ / ⌘]
        NSString *front = NSWorkspace.sharedWorkspace.frontmostApplication.bundleIdentifier ?: @"";
        static NSSet *viewers; static dispatch_once_t once;
        dispatch_once(&once, ^{ viewers = [NSSet setWithArray:@[@"com.apple.Photos", @"com.apple.Preview", @"com.apple.QuickLookUIFramework.QLPreviewGenerationExtension", @"com.apple.quicklook.QuickLookUIService", @"com.apple.Image_Capture"]]; });
        BOOL viewer = [viewers containsObject:front];
        BOOL back = [a isEqual:@"back"];
        // 看图 App 在处理刚才那段横向滚动时会忽略紧接着的方向键（实测 150ms 内无效、350ms 有效）：等 0.4 秒再翻页
        if (viewer) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 400 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ postCombo(back ? @"left" : @"right"); });
        else postCombo(back ? @"cmd+[" : @"cmd+]");
        LOG(@"手势 %@：前台 %@ → %@", a, front, viewer ? (back ? @"←" : @"→") : (back ? @"⌘[" : @"⌘]"));
    }
    else if ([a isEqual:@"missioncontrol"]) runMissionControl(nil);
    else if ([a isEqual:@"appwindows"]) runMissionControl(@"2");
    else if ([a isEqual:@"showdesktop"]) runMissionControl(@"1");
    else if ([a isEqual:@"spaceleft"]) postCombo(@"ctrl+left");
    else if ([a isEqual:@"spaceright"]) postCombo(@"ctrl+right");
    else if ([a isEqual:@"launchpad"]) [NSWorkspace.sharedWorkspace openApplicationAtURL:[NSURL fileURLWithPath:@"/System/Applications/Launchpad.app"] configuration:[NSWorkspaceOpenConfiguration configuration] completionHandler:nil];
    else if ([a hasPrefix:@"key:"]) postCombo([a substringFromIndex:4]);
    else if ([a hasPrefix:@"open:"]) { NSString *app = [a substringFromIndex:5];
        NSURL *u = [app hasPrefix:@"/"] ? [NSURL fileURLWithPath:app] : [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:app];
        if (!u) for (NSString *dir in @[@"/Applications", @"/System/Applications", @"/System/Applications/Utilities", [NSHomeDirectory() stringByAppendingPathComponent:@"Applications"]]) {
            NSString *p = [[dir stringByAppendingPathComponent:app] stringByAppendingString:[app hasSuffix:@".app"] ? @"" : @".app"];
            if ([NSFileManager.defaultManager fileExistsAtPath:p]) { u = [NSURL fileURLWithPath:p]; break; } }
        if (u) [NSWorkspace.sharedWorkspace openApplicationAtURL:u configuration:[NSWorkspaceOpenConfiguration configuration] completionHandler:nil];
        else LOG(@"手势：找不到应用 %@", app); }
    else LOG(@"手势：未知动作 %@", a);
}

#pragma mark - 输入注入（iPad → Mac 虚拟屏）
static int16_t kUsage2Key[256];
static void initKeymap(void) {
    static const int16_t m[256] = { [0x04] = 0, [0x16] = 1, [0x07] = 2, [0x09] = 3, [0x0B] = 4, [0x0A] = 5, [0x1D] = 6, [0x1B] = 7, [0x06] = 8, [0x19] = 9, [0x64] = 10, [0x05] = 11, [0x14] = 12, [0x1A] = 13, [0x08] = 14, [0x15] = 15, [0x1C] = 16, [0x17] = 17, [0x1E] = 18, [0x1F] = 19, [0x20] = 20, [0x21] = 21, [0x23] = 22, [0x22] = 23, [0x2E] = 24, [0x26] = 25, [0x24] = 26, [0x2D] = 27, [0x25] = 28, [0x27] = 29, [0x30] = 30, [0x12] = 31, [0x18] = 32, [0x2F] = 33, [0x0C] = 34, [0x13] = 35, [0x28] = 36, [0x0F] = 37, [0x0D] = 38, [0x34] = 39, [0x0E] = 40, [0x33] = 41, [0x31] = 42, [0x36] = 43, [0x38] = 44, [0x11] = 45, [0x10] = 46, [0x37] = 47, [0x2B] = 48, [0x2C] = 49, [0x35] = 50, [0x2A] = 51, [0x29] = 53, [0x58] = 76, [0x3A] = 122, [0x3B] = 120, [0x3C] = 99, [0x3D] = 118, [0x3E] = 96, [0x3F] = 97, [0x40] = 98, [0x41] = 100, [0x42] = 101, [0x43] = 109, [0x44] = 103, [0x45] = 111, [0x50] = 123, [0x4F] = 124, [0x51] = 125, [0x52] = 126, [0x4C] = 117, [0x4A] = 115, [0x4D] = 119, [0x4B] = 116, [0x4E] = 121, [0x63] = 65, [0x55] = 67, [0x57] = 69, [0x54] = 75, [0x56] = 78, [0x67] = 81, [0x62] = 82, [0x59] = 83, [0x5A] = 84, [0x5B] = 85, [0x5C] = 86, [0x5D] = 87, [0x5E] = 88, [0x5F] = 89, [0x60] = 91, [0x61] = 92, [0x53] = 71,
        [0xE0] = 59, [0xE1] = 56, [0xE2] = 58, [0xE3] = 55, [0xE4] = 62, [0xE5] = 60, [0xE6] = 61, [0xE7] = 54, [0x39] = 57 };
    for (int i = 0; i < 256; i++) kUsage2Key[i] = -1;
    kUsage2Key[0x04] = 0;   // 'a' 的 keycode 恰好是 0
    for (int i = 0; i < 256; i++) if (m[i]) kUsage2Key[i] = m[i];
}

- (CGPoint)toGlobal:(int)x y:(int)y {
    CGRect b = CGDisplayBounds(_vd.displayID);
    return CGPointMake(b.origin.x + (x + 0.5) * b.size.width / W, b.origin.y + (y + 0.5) * b.size.height / H);
}

- (void)postMouse:(CGEventType)type at:(CGPoint)p button:(CGMouseButton)btn pressure:(double)pr tablet:(BOOL)tab {
    CGEventRef e = CGEventCreateMouseEvent(_src, type, p, btn);
    CGEventSetFlags(e, _mods);
    if (type == kCGEventLeftMouseDown || type == kCGEventLeftMouseUp || type == kCGEventRightMouseDown || type == kCGEventRightMouseUp)
        CGEventSetIntegerValueField(e, kCGMouseEventClickState, _clicks);
    CGEventSetDoubleValueField(e, kCGMouseEventPressure, pr);
    if (tab) {
        CGEventSetIntegerValueField(e, kCGMouseEventSubtype, kCGEventMouseSubtypeTabletPoint);
        CGEventSetIntegerValueField(e, kCGTabletEventPointX, (int64_t)p.x); CGEventSetIntegerValueField(e, kCGTabletEventPointY, (int64_t)p.y);
        CGEventSetDoubleValueField(e, kCGTabletEventPointPressure, pr);
        CGEventSetDoubleValueField(e, kCGTabletEventTiltX, _tiltX); CGEventSetDoubleValueField(e, kCGTabletEventTiltY, _tiltY);
        CGEventSetIntegerValueField(e, kCGTabletEventDeviceID, 1);
    }
    CGEventPost(kCGHIDEventTap, e); CFRelease(e);
}

- (void)onPointer:(const uint8_t *)b len:(int)n {
    int src = b[0], btn = b[1], x = (b[2] << 8) | b[3], y = (b[4] << 8) | b[5];
    double pr = ((b[6] << 8) | b[7]) / 65535.0;
    CGPoint p = [self toGlobal:x y:y]; BOOL tab = src == 1;
    if (tab && n >= 12) { _tiltX = (int16_t)((b[8] << 8) | b[9]) / 32767.0; _tiltY = (int16_t)((b[10] << 8) | b[11]) / 32767.0; }
    int was = _btn, chg = was ^ btn;
    if (chg & 1) {
        if (btn & 1) {
            CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
            _clicks = (now - _lastDown < 0.35 && hypot(p.x - _lastDownPt.x, p.y - _lastDownPt.y) < 6) ? _clicks + 1 : 1;
            _lastDown = now; _lastDownPt = p;
            [self postMouse:kCGEventLeftMouseDown at:p button:kCGMouseButtonLeft pressure:tab ? pr : 1 tablet:tab];
        } else [self postMouse:kCGEventLeftMouseUp at:p button:kCGMouseButtonLeft pressure:0 tablet:tab];
    }
    if (chg & 2) {
        if (btn & 2) { _clicks = 1; [self postMouse:kCGEventRightMouseDown at:p button:kCGMouseButtonRight pressure:1 tablet:NO]; }
        else [self postMouse:kCGEventRightMouseUp at:p button:kCGMouseButtonRight pressure:0 tablet:NO];
    }
    if (!chg) {
        if (btn & 1) [self postMouse:kCGEventLeftMouseDragged at:p button:kCGMouseButtonLeft pressure:tab ? pr : 1 tablet:tab];
        else if (btn & 2) [self postMouse:kCGEventRightMouseDragged at:p button:kCGMouseButtonRight pressure:1 tablet:NO];
        else [self postMouse:kCGEventMouseMoved at:p button:kCGMouseButtonLeft pressure:0 tablet:tab];
    }
    _btn = btn;
}

/// 多指手势：[u8 手势][u8 阶段 0单次 1开始 2进行 3结束][i32 数值×10000]
- (void)onGesture:(const uint8_t *)b {
    int gid = b[0], ph = b[1]; double v = (int32_t)((uint32_t)b[2] << 24 | b[3] << 16 | b[4] << 8 | b[5]) / 10000.0;
    if (gid < 1 || gid > 13) return;
    NSString *a = gestureAction(kGestureKeys[gid]);
    if (gid == 1) {   // 双指捏合：连续
        if ([a isEqual:@"zoom"]) {
            if (ph == 1) { postTrackpadGesture(61, 0, 0, 0); postTrackpadGesture(8, 1, 0, 0); }
            else if (ph == 2) postTrackpadGesture(8, 2, v, 0);
            else if (ph == 3) { postTrackpadGesture(8, 4, 0, 0); postTrackpadGesture(62, 0, 0, 0); }
        } else if ([a isEqual:@"zoomkeys"]) {   // 不认触控板缩放的软件：每放大/缩小 25% 发一次 ⌘= / ⌘-
            if (ph == 1) _zoomAcc = 1; else if (ph == 2) { _zoomAcc *= 1 + v;
                while (_zoomAcc > 1.25) { postCombo(@"cmd+="); _zoomAcc /= 1.25; } while (_zoomAcc < 0.8) { postCombo(@"cmd+-"); _zoomAcc *= 1.25; } }
        }
    } else if (gid == 11) {   // 双指旋转：连续（iPad 顺时针为正、弧度；Mac 逆时针为正、角度）
        if ([a isEqual:@"rotate"]) {
            if (ph == 1) { postTrackpadGesture(61, 0, 0, 0); postTrackpadGesture(5, 1, 0, 0); }
            else if (ph == 2) postTrackpadGesture(5, 2, 0, -v * 180 / M_PI);
            else if (ph == 3) { postTrackpadGesture(5, 4, 0, 0); postTrackpadGesture(62, 0, 0, 0); }
        }
    } else if (ph == 0) {
        LOG(@"手势 %@ → %@", kGestureKeys[gid], a);
        dispatch_async(dispatch_get_main_queue(), ^{ runDiscreteAction(a); });
    }
}

/// 数位笔进出范围（绘画软件靠它认出"这是笔"、以及笔尖还是橡皮擦）
- (void)onPenProximity:(const uint8_t *)b {
    BOOL enter = b[0]; int type = b[1] == 3 ? 3 : 1;   // 1 笔尖，3 橡皮擦
    CGEventRef e = CGEventCreate(_src); CGEventSetType(e, kCGEventTabletProximity);
    CGEventSetLocation(e, CGEventGetLocation(e));
    CGEventSetIntegerValueField(e, kCGTabletProximityEventVendorID, 0x05AC);
    CGEventSetIntegerValueField(e, kCGTabletProximityEventTabletID, 1);
    CGEventSetIntegerValueField(e, kCGTabletProximityEventPointerID, type);
    CGEventSetIntegerValueField(e, kCGTabletProximityEventDeviceID, 1);
    CGEventSetIntegerValueField(e, kCGTabletProximityEventSystemTabletID, 1);
    CGEventSetIntegerValueField(e, kCGTabletProximityEventVendorPointerType, type == 3 ? 0x080A : 0x0802);
    CGEventSetIntegerValueField(e, kCGTabletProximityEventVendorPointerSerialNumber, 1);
    CGEventSetIntegerValueField(e, kCGTabletProximityEventCapabilityMask, 0x0001 | 0x0002 | 0x0004 | 0x0040 | 0x0080 | 0x0100 | 0x0400);   // 设备号、X、Y、按键、X 倾斜、Y 倾斜、压力
    CGEventSetIntegerValueField(e, kCGTabletProximityEventPointerType, type);
    CGEventSetIntegerValueField(e, kCGTabletProximityEventEnterProximity, enter);
    CGEventPost(kCGHIDEventTap, e); CFRelease(e);
    _penEraser = enter && type == 3;
}

- (void)onScroll:(const uint8_t *)b {
    int16_t dx = (int16_t)((b[0] << 8) | b[1]), dy = (int16_t)((b[2] << 8) | b[3]); int ph = b[4];
    CGRect bd = CGDisplayBounds(_vd.displayID); double k = bd.size.width / W;   // 像素 → 点
    CGEventRef e = CGEventCreateScrollWheelEvent2(_src, kCGScrollEventUnitPixel, 2, (int32_t)lround(dy * k), (int32_t)lround(dx * k), 0);
    CGEventSetIntegerValueField(e, kCGScrollWheelEventIsContinuous, 1);
    switch (ph) {
        case 1: CGEventSetIntegerValueField(e, kCGScrollWheelEventScrollPhase, kCGScrollPhaseBegan); break;
        case 2: CGEventSetIntegerValueField(e, kCGScrollWheelEventScrollPhase, kCGScrollPhaseChanged); break;
        case 3: CGEventSetIntegerValueField(e, kCGScrollWheelEventScrollPhase, kCGScrollPhaseEnded); break;
        case 6: CGEventSetIntegerValueField(e, kCGScrollWheelEventMomentumPhase, kCGMomentumScrollPhaseBegin); break;
        case 4: CGEventSetIntegerValueField(e, kCGScrollWheelEventMomentumPhase, kCGMomentumScrollPhaseContinue); break;
        case 5: CGEventSetIntegerValueField(e, kCGScrollWheelEventMomentumPhase, kCGMomentumScrollPhaseEnd); break;
    }
    CGEventSetFlags(e, _mods);
    CGEventPost(kCGHIDEventTap, e); CFRelease(e);
}

- (void)onKey:(const uint8_t *)b {
    BOOL down = b[0]; int u = (b[1] << 8) | b[2];
    if (u > 255 || kUsage2Key[u] < 0) return;
    CGKeyCode kc = kUsage2Key[u];
    CGEventFlags f = 0;
    switch (u) { case 0xE0: case 0xE4: f = kCGEventFlagMaskControl; break; case 0xE1: case 0xE5: f = kCGEventFlagMaskShift; break;
                 case 0xE2: case 0xE6: f = kCGEventFlagMaskAlternate; break; case 0xE3: case 0xE7: f = kCGEventFlagMaskCommand; break; }
    CGEventRef e = CGEventCreateKeyboardEvent(_src, kc, down);
    if (f) { _mods = down ? (_mods | f) : (_mods & ~f); CGEventSetType(e, kCGEventFlagsChanged); }
    else if (u == 0x39) { if (down) _caps = !_caps; CGEventSetType(e, kCGEventFlagsChanged); }
    CGEventSetFlags(e, _mods | (_caps ? kCGEventFlagMaskAlphaShift : 0) | (_fn ? kCGEventFlagMaskSecondaryFn : 0) | (u >= 0x4F && u <= 0x52 ? (kCGEventFlagMaskNumericPad | kCGEventFlagMaskSecondaryFn) : 0));
    CGEventPost(kCGHIDEventTap, e); CFRelease(e);
}

/// iPad 每 2 秒的无线回报：[u16 卡顿][u16 抖动95分位ms][u16 丢帧][u16 断音][u16 播放延迟ms][u16 帧间隔95分位ms][u16 显示帧数]
- (void)onWifiStats:(const uint8_t *)q {
    uint16_t v[7]; memcpy(v, q, 14);
    int stall = v[0], jit = v[1], lost = v[2], under = v[3], dly = v[4], ivp = v[5], shown = v[6];
    double now = CFAbsoluteTimeGetCurrent();
    BOOL bad = stall >= 2 || lost >= 2 || under >= 1 || (shown > 20 && ivp > 60);
    BOOL good = !stall && !lost && !under && (shown < 20 || ivp < 1.6e3 / gFpsWifi);   // 抖动已被 iPad 的播放延迟吸收，不再拿它判断
    int lv = gWLevel;
    if (bad) { gWGood = 0; if (lv < 3 && now - gWChanged > 4) lv++; }
    else if (good) { if (++gWGood >= 5 && lv > 0 && now - gWChanged > 10) { lv--; gWGood = 0; } }
    else gWGood = 0;
    if (lv != gWLevel || shown || stall || under)
        LOG(@"无线状况：卡顿 %d，抖动 %dms，丢帧 %d，断音 %d，播放延迟 %dms，帧间隔 %dms（95%%）｜Mac 排队最长 %.0fms、发一帧最长 %.0fms｜档位 %d → %d", stall, jit, lost, under, dly, ivp, gVQWait * 1000, gVSendT * 1000, gWLevel, lv);
    gVQWait = gVSendT = 0;
    if (lv != gWLevel) { gWLevel = lv; gWChanged = now;
        gFpsWifi = MIN(gFpsWifiMax, kWLv[lv].fps); gVidMbps = MIN(gVidMbpsMax, kWLv[lv].mbps); gVidRate = gVidMbps * 1e6 / 8 * 5; gVidBrDirty = YES;
        LOG(@"无线档位 %d：%.0f 帧 / %d Mbps（%@）", lv, gFpsWifi, gVidMbps, bad ? @"网络变差，降一档求稳" : @"一直稳定，升一档"); }
}

/// 声音：无线线路 + iPad 前台是 PadView + 设置开着 → 截取并发送；否则停止（Mac 喇叭自动恢复）
- (void)audioCheck {
    if (_audioTick++ % 5 == 0) { CFPreferencesAppSynchronize(CFSTR("com.ipadbook.settings"));
        CFPropertyListRef v = CFPreferencesCopyAppValue(CFSTR("audioToIPad"), CFSTR("com.ipadbook.settings"));
        _audioPref = v ? CFBooleanGetValue(v) : YES; if (v) CFRelease(v); }
    BOOL want = _fd[0] >= 0 && gWirelessCodec && _padActive && _audioPref && !getenv("NOAUDIO");
    if (_audioOn) { float v; int m;   // 声音在 iPad 上播：Mac 音量一变就同步给 iPad（Mac 的音量键照常用，两边一起变）
        if (macVolume(&v, &m) && (fabsf(v - _lastVol) > 0.004f || m != _lastMute)) { uint8_t b[5]; memcpy(b, &v, 4); b[4] = m; [self sendCtl:31 bytes:b len:5]; _lastVol = v; _lastMute = m;
            LOG(@"音量同步给 iPad：%.0f%%%@", v * 100, m ? @"（静音）" : @""); } }
    if (want == _audioOn) return;
    if (want) { if (!audioStart()) { _audioPref = NO; return; }   // 启动失败：这一秒不再重试
        _audioOn = YES; _lastVol = -1; _lastMute = -1; [@"1" writeToFile:audioFlagPath() atomically:NO encoding:NSUTF8StringEncoding error:nil];
        int g = ++_aGen; NSThread *t = [[NSThread alloc] initWithBlock:^{ [self audioSender:g]; }]; t.qualityOfService = NSQualityOfServiceUserInteractive; [t start]; }
    else { _audioOn = NO; audioStop(); [NSFileManager.defaultManager removeItemAtPath:audioFlagPath() error:nil];
        LOG(@"声音截取停止（%@），声音回到 Mac 喇叭", _fd[0] < 0 ? @"断线" : !gWirelessCodec ? @"有线" : !_padActive ? @"iPad 模式" : @"设置关闭"); }
}
/// 每 10ms 一包：[u32 采样率][u32 序号][int16 立体声 × N]；全静音的包不发（iPad 端自然断流、省电省带宽）
- (void)audioSender:(int)gen {
    uint32_t per = (uint32_t)(gArRate / 100); int16_t pkt[6 + 960 * 2];
    while (_audioOn && gen == _aGen) {   // 快速关了又开：旧线程自动退出
        usleep(4000);
        uint64_t w = atomic_load(&gArW), r = atomic_load(&gArR);
        if (w - r > (uint64_t)(gArRate * 0.25)) r = w - per * 5;   // 线路卡住积压了：只留最近 50ms
        while (w - r >= per && per <= 960 && _audioOn) {
            int16_t *s = pkt + 6; BOOL silent = YES;
            for (uint32_t i = 0; i < per; i++) { size_t k = (size_t)((r + i) % AR_FRAMES) * 2; s[2 * i] = gAR[k]; s[2 * i + 1] = gAR[k + 1]; silent &= !gAR[k] && !gAR[k + 1]; }
            r += per;
            if (silent) continue;
            uint32_t rate = (uint32_t)gArRate, seq = _aSeq++;
            uint32_t ts = (uint32_t)(uint64_t)((vnow() - (double)(w - r) / gArRate) * 1000) & 0xFFFFFF;   // 这包最后一个采样的截取时刻
            pkt[0] = rate & 0xFFFF; pkt[1] = rate >> 16; pkt[2] = seq & 0xFFFF; pkt[3] = seq >> 16; pkt[4] = ts & 0xFFFF; pkt[5] = ts >> 16;   // 小端，和 iPad 一致
            [self sendCtl:28 bytes:pkt len:12 + per * 4];
            if (seq % 1000 == 999) LOG(@"声音：已发给 iPad %u 包（每包 10ms）", seq + 1);
        }
        atomic_store(&gArR, r);
    }
}

/// 密码键盘：[8 字节计数][密文][16 字节校验]，明文 [kind][UTF‑8]；kind 1 文字 / 2 删除 / 3 回车。内容绝不写日志
- (void)onSecureKey:(const uint8_t *)q len:(int)n {
    if (!_kpKey) { NSData *k = [NSData dataWithContentsOfFile:[@"~/Documents/Scripts/padlink/host/keypad.key" stringByExpandingTildeInPath]];
        if (k.length != 32) { LOG(@"密码键盘：缺少密钥文件，忽略"); return; } _kpKey = k; }
    int ct = n - 8 - 16; if (ct < 1 || ct > 40) return;
    uint8_t tag[32]; kpTag(_kpKey.bytes, q, 8 + ct, tag);
    if (timingsafe_bcmp(tag, q + 8 + ct, 16)) { LOG(@"密码键盘：校验不通过，丢弃"); return; }
    uint64_t c = 0; for (int i = 0; i < 8; i++) c = c << 8 | q[i];
    if (c <= _kpLast) { LOG(@"密码键盘：重复的消息，丢弃"); return; }
    _kpLast = c;
    uint8_t pt[48]; kpCrypt(_kpKey.bytes, q, q + 8, pt, ct);
    if (pt[0] == 2) [self tapKey:51 flags:0];
    else if (pt[0] == 3) [self tapKey:36 flags:0];
    else if (pt[0] == 1) {
        NSString *s = [[NSString alloc] initWithBytes:pt + 1 length:ct - 1 encoding:NSUTF8StringEncoding];
        [s enumerateSubstringsInRange:NSMakeRange(0, s.length) options:NSStringEnumerationByComposedCharacterSequences usingBlock:^(NSString *ch, NSRange a, NSRange b, BOOL *stop) {
            unichar u = [ch characterAtIndex:0]; const char *p;
            if (ch.length == 1 && u > 0 && u < 128 && (p = strchr(kUSPlain, u)) && u != 1) [self tapKey:(CGKeyCode)(p - kUSPlain) flags:0];
            else if (ch.length == 1 && u > 0 && u < 128 && (p = strchr(kUSShift, u)) && u != 1) [self tapKey:(CGKeyCode)(p - kUSShift) flags:kCGEventFlagMaskShift];
            else { unichar buf[8]; NSUInteger L = MIN(ch.length, 8); [ch getCharacters:buf range:NSMakeRange(0, L)];   // 其他字符：直接按 Unicode 发
                for (int d = 1; d >= 0; d--) { CGEventRef e = CGEventCreateKeyboardEvent(self->_src, 0, d); CGEventKeyboardSetUnicodeString(e, L, buf); CGEventPost(kCGHIDEventTap, e); CFRelease(e); } } }];
    }
    memset(pt, 0, sizeof pt);
}
- (void)tapKey:(CGKeyCode)k flags:(CGEventFlags)f {
    if (f & kCGEventFlagMaskShift) { CGEventRef e = CGEventCreateKeyboardEvent(_src, 56, true); CGEventSetFlags(e, kCGEventFlagMaskShift); CGEventPost(kCGHIDEventTap, e); CFRelease(e); }
    for (int d = 1; d >= 0; d--) { CGEventRef e = CGEventCreateKeyboardEvent(_src, k, d); CGEventSetFlags(e, f); CGEventPost(kCGHIDEventTap, e); CFRelease(e); }
    if (f & kCGEventFlagMaskShift) { CGEventRef e = CGEventCreateKeyboardEvent(_src, 56, false); CGEventSetFlags(e, 0); CGEventPost(kCGHIDEventTap, e); CFRelease(e); }
}

/// keytap 转来的原始按键：[u8 down][u16 page][u16 usage]
- (void)onRawKey:(const uint8_t *)b {
    BOOL down = b[0]; int page = (b[1] << 8) | b[2], usage = (b[3] << 8) | b[4];
    _rawKeys++;
    if (page == 0x07) { uint8_t k[3] = {down, usage >> 8, usage}; [self onKey:k]; return; }
    if (page == 0xFF && usage == 0x03) {   // 地球键 → Fn
        _fn = down;
        CGEventRef e = CGEventCreateKeyboardEvent(_src, 63, down); CGEventSetType(e, kCGEventFlagsChanged);
        CGEventSetFlags(e, _mods | (down ? kCGEventFlagMaskSecondaryFn : 0)); CGEventPost(kCGHIDEventTap, e); CFRelease(e);
        return;
    }
    if (page == 0x0C) {   // 媒体键 → NX 系统按键
        int nx = -1;
        switch (usage) { case 0xE9: nx = 0; break; case 0xEA: nx = 1; break; case 0xE2: nx = 7; break; case 0xCD: nx = 16; break;
                         case 0xB5: nx = 17; break; case 0xB6: nx = 18; break; case 0x6F: nx = 2; break; case 0x70: nx = 3; break; }
        if (nx < 0) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            NSEvent *ev = [NSEvent otherEventWithType:NSEventTypeSystemDefined location:NSZeroPoint modifierFlags:(down ? 0xa00 : 0xb00)
                                            timestamp:0 windowNumber:0 context:nil subtype:8 data1:(nx << 16) | ((down ? 0xa : 0xb) << 8) data2:-1];
            CGEventPost(kCGHIDEventTap, ev.CGEvent);
        });
    }
}

- (void)releaseAll {   // 断线时松开所有按键/按钮，避免卡键
    if (_btn & 1) [self postMouse:kCGEventLeftMouseUp at:CGEventGetLocation(CGEventCreate(NULL)) button:kCGMouseButtonLeft pressure:0 tablet:NO];
    _btn = 0;
    for (int u = 0xE0; u <= 0xE7; u++) { uint8_t b[3] = {0, 0, u}; if (_mods) [self onKey:b]; }
    _mods = 0;
}

- (void)readCtl:(int)fd {
    [NSThread detachNewThreadWithBlock:^{
        uint8_t h[5], b[64];
        while (1) {
            if (recv(fd, h, 5, MSG_WAITALL) != 5) break;
            uint32_t len = ((uint32_t)h[0] << 24 | h[1] << 16 | h[2] << 8 | h[3]) - 1;
            if (len > sizeof b || (len && recv(fd, b, len, MSG_WAITALL) != (ssize_t)len)) break;
            uint8_t type = h[4]; NSData *d = [NSData dataWithBytes:b length:len];
            self->_lastRx = CFAbsoluteTimeGetCurrent(); if (type == 24) { self->_hbSeen = YES; continue; }   // 心跳
            dispatch_async(self->_inQ, ^{
                const uint8_t *q = d.bytes; NSUInteger n = d.length;
                switch (type) { case 10: if (n >= 8) [self onPointer:q len:(int)n]; break; case 11: if (n >= 5) [self onScroll:q]; break; case 12: if (n >= 3) [self onKey:q]; break; case 13: if (n >= 5) [self onRawKey:q]; break; case 14: if (n >= 2) [self onPenProximity:q]; break; case 15: if (n >= 6) [self onGesture:q]; break; case 23: self->_vNeedKey = YES; break; case 27: [self onSecureKey:q len:(int)n]; break; case 30: if (n >= 1) self->_padActive = q[0] != 0; break; case 32: if (n >= 14) [self onWifiStats:q]; break; }
            });
        }
        dispatch_async(self->_inQ, ^{ [self releaseAll]; });
        dispatch_async(self->_workQ, ^{ if (self->_fd[0] == fd) [self dropLink:@"iPad closed"]; });   // 对端关闭 → 立即重连
    }];
}


#pragma mark - 本地光标（type 20 位置 [u16 x][u16 y]，0xFFFF=不在这块屏；type 21 形状 [u16 hx][u16 hy][u16 w][u16 h][BGRA 预乘]）
- (void)sendCtl:(uint8_t)type bytes:(const void *)b len:(uint32_t)n {
    int fd = _fd[0]; if (fd < 0) return;
    uint8_t h[5] = {(n + 1) >> 24, (n + 1) >> 16, (n + 1) >> 8, n + 1, type};
    pthread_mutex_lock(&gWriteMu[0]);
    BOOL ok = writeAll(fd, h, 5) && (!n || writeAll(fd, b, n));
    pthread_mutex_unlock(&gWriteMu[0]);
    if (!ok) dispatch_async(_workQ, ^{ [self dropLink:@"ctl write failed"]; });   // 画面静止时也能发现断线
}
- (void)sendCursorPos:(CGPoint)g {
    CGRect b = CGDisplayBounds(_vd.displayID);
    _tapCurX = (int)lround((g.x - b.origin.x) * W / b.size.width); _tapCurY = (int)lround((g.y - b.origin.y) * H / b.size.height);   // 实时光标（位移候选用）
    uint16_t x = 0xFFFF, y = 0xFFFF;
    if (CGRectContainsPoint(b, g)) { x = (uint16_t)((g.x - b.origin.x) * W / b.size.width); y = (uint16_t)((g.y - b.origin.y) * H / b.size.height); }
    uint8_t m[4] = {x >> 8, x, y >> 8, y};
    [self sendCtl:20 bytes:m len:4];
}
static CGEventRef cursorTapCB(CGEventTapProxy p, CGEventType t, CGEventRef e, void *ctx) {
    Host *h = (__bridge Host *)ctx;
    if (t == kCGEventTapDisabledByTimeout || t == kCGEventTapDisabledByUserInput) { CGEventTapEnable(h->_curTap, true); return e; }
    [h sendCursorPos:CGEventGetLocation(e)];
    return e;
}
- (void)startCursor {
    if (!gLocalCursor) return;
    [NSThread detachNewThreadWithBlock:^{
        CGEventMask m = CGEventMaskBit(kCGEventMouseMoved) | CGEventMaskBit(kCGEventLeftMouseDragged) | CGEventMaskBit(kCGEventRightMouseDragged) | CGEventMaskBit(kCGEventOtherMouseDragged);
        self->_curTap = CGEventTapCreate(kCGSessionEventTap, kCGTailAppendEventTap, kCGEventTapOptionListenOnly, m, cursorTapCB, (__bridge void *)self);
        if (!self->_curTap) { LOG(@"光标监听失败（辅助功能权限？）"); return; }
        CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(NULL, self->_curTap, 0), kCFRunLoopCommonModes);
        CGEventTapEnable(self->_curTap, true);
        CFRunLoopRun();
    }];
    // 形状：轮询当前系统光标，变了才发
    [NSTimer scheduledTimerWithTimeInterval:0.03 repeats:YES block:^(NSTimer *t) { [self pollCursorImage]; }];
}
- (void)pollCursorImage {
    if (self->_fd[0] < 0) { _curHash = 0; return; }
    NSCursor *c = [NSCursor currentSystemCursor]; if (!c) return;
    NSImage *img = c.image; NSSize sz = img.size; if (sz.width < 1) return;
    int w = (int)ceil(sz.width * 2), h = (int)ceil(sz.height * 2);
    if (w > 256 || h > 256) return;
    NSMutableData *px = [NSMutableData dataWithLength:(size_t)w * h * 4];
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceDisplayP3);
    CGContextRef cg = CGBitmapContextCreate(px.mutableBytes, w, h, 8, w * 4, cs, kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(cs);
    NSGraphicsContext *gc = [NSGraphicsContext graphicsContextWithCGContext:cg flipped:NO];
    [NSGraphicsContext saveGraphicsState]; NSGraphicsContext.currentContext = gc;
    [img drawInRect:NSMakeRect(0, 0, w, h)];
    [NSGraphicsContext restoreGraphicsState]; CGContextRelease(cg);
    NSPoint hs = c.hotSpot; uint64_t hash = 1469598103934665603ull;
    const uint8_t *q = px.bytes; for (size_t i = 0; i < px.length; i += 7) hash = (hash ^ q[i]) * 1099511628211ull;
    hash ^= ((uint64_t)hs.x << 40) ^ ((uint64_t)hs.y << 20) ^ w ^ ((uint64_t)h << 10);
    if (hash == _curHash) return;
    _curHash = hash;
    NSMutableData *m = [NSMutableData dataWithLength:8 + px.length]; uint8_t *p = m.mutableBytes;
    uint16_t hx = (uint16_t)lround(hs.x * 2), hy = (uint16_t)lround(hs.y * 2);
    p[0] = hx >> 8; p[1] = hx; p[2] = hy >> 8; p[3] = hy; p[4] = w >> 8; p[5] = w; p[6] = h >> 8; p[7] = h;
    memcpy(p + 8, px.bytes, px.length);
    [self sendCtl:21 bytes:m.bytes len:(uint32_t)m.length];
    [self sendCursorPos:CGEventGetLocation(CGEventCreate(NULL))];
}

- (void)dropLink:(NSString *)why {
    if (_fd[0] < 0) return;
    LOG(@"link down (%@)", why);
    if ([_route hasPrefix:@"USBNET("] && ![why isEqual:@"upgrade"]) _skipUSBNetOnce = YES;   // USB 网卡上掉线：下一轮先不试它（多半还没恢复），先用 usbmux / 无线顶上，之后再自动升级回来
    for (int c = 0; c < NCONN; c++) { if (_fd[c] >= 0) close(_fd[c]); _fd[c] = -1; }
    _route = @"-";   // 统计行不再显示过期线路
    udpClose(); vidClose();
    memset(_owned, 0, sizeof _owned); _oX = _oY = _oW = _oH = 0; _sentOX = _sentOY = _sentOW = _sentOH = -1;
}

- (void)connectLoop {
    [NSFileManager.defaultManager removeItemAtPath:audioFlagPath() error:nil];
    { static pthread_t lt; pthread_create(&lt, NULL, lanResolver, NULL); }   // 后台按名字找 iPad 的家里网络地址
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        while (1) {
            if (self->_fd[0] < 0) {
                int fds[NCONN]; NSString *route = @"USB"; BOOL ok = NO;
                for (int c = 0; c < NCONN; c++) fds[c] = -1;
                if (getenv("PADTEST")) {   // 测试台：连本机模拟接收端，按无线条件处理
                    ok = YES; route = @"LAN";
                    for (int c = 0; c < NCONN; c++) { struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons(7230)}; a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
                        fds[c] = socket(AF_INET, SOCK_STREAM, 0); if (connect(fds[c], (void *)&a, sizeof a)) { close(fds[c]); fds[c] = -1; ok = NO; } }
                    if (!ok) { for (int c = 0; c < NCONN; c++) if (fds[c] >= 0) close(fds[c]); sleep(1); continue; }
                    goto linked;
                }
                // 1) 原生 USB 网卡（两条连接分别走不同网卡）
                BOOL skipUSB = self->_skipUSBOnce; self->_skipUSBOnce = NO;
                BOOL skipLAN = self->_skipLANOnce; self->_skipLANOnce = NO;   // 家里网络刚断（心跳超时）：这一轮不试它，直接 AWDL   // 刚拔线：这一轮直接走无线，不去等 USB 超时
                BOOL skipNet = self->_skipUSBNetOnce; self->_skipUSBNetOnce = NO;
                if (!getenv("NOUSB") && !getenv("NOUSBNET") && !skipUSB && (!skipNet || self->_pendRoute)) {
                    Peer pe[4]; int np = 0;
                    if (self->_pendRoute) {   // 升级时已在无线还开着时连好的 USB 连接：直接接管，切换零等待
                        for (int c = 0; c < NCONN; c++) fds[c] = self->_pendFds[c];
                        ok = YES; route = self->_pendRoute; self->_pendRoute = nil;
                    } else np = findUSBNetPeers(pe, 4);
                    if (np) {
                        ok = YES; NSMutableArray *ifs = [NSMutableArray new];
                        for (int c = 0; c < NCONN; c++) { Peer *P = &pe[c % np]; fds[c] = connectAddr6(&P->addr); if (fds[c] < 0) ok = NO; [ifs addObject:@(P->ifname)]; }
                        route = [NSString stringWithFormat:@"USBNET(%@)", [ifs componentsJoinedByString:@"+"]];
                        if (!ok) for (int c = 0; c < NCONN; c++) if (fds[c] >= 0) { close(fds[c]); fds[c] = -1; }
                    }
                }
                // 2) usbmux
                if (!ok && !skipUSB) { ok = YES; route = @"USB"; for (int c = 0; c < NCONN; c++) { fds[c] = getenv("NOUSB") ? -1 : connectUSB(); if (fds[c] < 0) ok = NO; } }
                if (!ok) {
                    for (int c = 0; c < NCONN; c++) if (fds[c] >= 0) close(fds[c]);
                    ok = YES; route = @"LAN";
                    if (skipLAN) ok = NO;
                    else if (!getenv("NOLAN")) for (int c = 0; c < NCONN; c++) { { char ip[INET_ADDRSTRLEN]; lanIP(ip); fds[c] = connectTCP(ip); } if (fds[c] < 0) ok = NO; }
                    else ok = NO;
                }
                if (!ok) {   // 没有 USB、也不在同一个局域网：走 AWDL 点对点直连（失败后 10 秒内不再试，免得反复唤醒 AWDL 干扰 Wi‑Fi）
                    for (int c = 0; c < NCONN; c++) if (fds[c] >= 0) { close(fds[c]); fds[c] = -1; }
                    static double lastFail; route = @"AWDL"; ok = NO;
                    if (!getenv("NOAWDL") && (skipLAN || CFAbsoluteTimeGetCurrent() - lastFail > 2)) {   // 失败后 2 秒再试（以前 10 秒，AWDL 发现时有时无，等太久）
                        double t0 = CFAbsoluteTimeGetCurrent(); ok = YES;
                        for (int c = 0; ok && c < NCONN; c++) { fds[c] = awdlConnectTCP(c == 0 ? 6 : 3); if (fds[c] < 0) ok = NO; }   // 第一条多等一会儿让 AWDL 发现对方
                        if (ok) LOG(@"AWDL 直连建立（%.1f 秒）", CFAbsoluteTimeGetCurrent() - t0);
                        else { lastFail = CFAbsoluteTimeGetCurrent(); for (int c = 0; c < NCONN; c++) if (fds[c] >= 0) { close(fds[c]); fds[c] = -1; } }
                    }
                }
            linked:
                if (ok) {
                    for (int c = 0; c < NCONN; c++) {
                        // 无线时发送缓冲只给 512KB：8MB 在 20MB/s 的 Wi‑Fi 上等于 400ms 排队（之前的延迟尖峰）
                        int one = 1, sb = ([route isEqual:@"LAN"] || [route isEqual:@"AWDL"]) ? (gWifiSndKB << 10) : (8 << 20);
                        setsockopt(fds[c], IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
                        setsockopt(fds[c], SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
                        struct timeval to = {2, 0}; setsockopt(fds[c], SOL_SOCKET, SO_SNDTIMEO, &to, sizeof to);   // 拔线/断网：写 2 秒不动就判断线，马上换线路，不再卡死
                        setsockopt(fds[c], SOL_SOCKET, SO_SNDBUF, &sb, sizeof sb);
                    }
                    uint32_t sess = arc4random() | 1;
                    for (int c = 0; c < NCONN; c++) {
                        uint8_t m[10] = {0, 0, 0, 6, 9, (uint8_t)c, sess >> 24, sess >> 16, sess >> 8, sess};
                        writeAll(fds[c], m, 10);
                    }
                    int f0 = fds[0], f1 = fds[1];
                    dispatch_sync(self->_workQ, ^{
                        memset(self->_sentValid, 0, sizeof self->_sentValid); self->_needFull = YES;   // 新连接：整屏重发
                        self->_fd[0] = f0; self->_fd[1] = f1;
                        self->_route = route; gWirelessCodec = [route isEqual:@"LAN"] || [route isEqual:@"AWDL"];
                    });
                    if ([route isEqual:@"LAN"] || [route isEqual:@"AWDL"]) { if ([[NSUserDefaults.alloc initWithSuiteName:@"com.ipadbook.padhost"] boolForKey:@"udp"]) udpOpen(f0, sess); /* UDP 仍在调，默认走 TCP */ } else udpClose();
                    BOOL wireless = [route isEqual:@"LAN"] || [route isEqual:@"AWDL"];
                    self->_motionOn = wireless || getenv("FORCEMOTION");   // 运动层：无线开，USB 关（带宽够，全无损）
                    if (self->_motionOn) vidOpen(f0, sess); else vidClose();
                    self->_hbSeen = NO; self->_lastRx = CFAbsoluteTimeGetCurrent(); self->_lockSent = -1; self->_padActive = YES;   // 新连接：重发锁屏状态；默认 iPad 在前台
                    LOG(@"link up via %@ x%d%@", route, NCONN, self->_motionOn ? @"（运动层开）" : @"");
                    [self readCtl:f0];
                    self->_curHash = 0;   // 新连接：重发光标形状
                } else for (int c = 0; c < NCONN; c++) if (fds[c] >= 0) close(fds[c]);
            } else if (routeRank(self->_route) > 0 && ++self->_upgradeTick % 2 == 0) {
                // 不在最优线路：每 2 秒看看有没有更好的（插回线 → 自动换回 USB）。找到就带着结果立刻重连，不等下一轮、不重新搜索
                Peer pe[4]; int better = 0, np = 0;
                if (!getenv("NOUSB") && !getenv("NOUSBNET") && (np = findUSBNetPeers(pe, 4))) {
                    // 先把 USB 连接全部建好（无线照常在用），都通了再切；某张网卡连不上就两条都走能通的那张
                    double t0 = CFAbsoluteTimeGetCurrent(); int f[NCONN], good = -1; NSMutableArray *ifs = [NSMutableArray new];
                    for (int c = 0; c < NCONN; c++) { Peer *P = &pe[c % np]; f[c] = connectAddr6(&P->addr); if (f[c] >= 0 && good < 0) good = c % np; }
                    for (int c = 0; c < NCONN; c++) if (f[c] < 0 && good >= 0) f[c] = connectAddr6(&pe[good].addr);
                    BOOL all = YES; for (int c = 0; c < NCONN; c++) all &= f[c] >= 0;
                    if (all) {
                        for (int c = 0; c < NCONN; c++) { int k = c % np; for (int j = 0; j < np; j++) if (!memcmp(&pe[j].addr, &pe[k].addr, sizeof pe[j].addr)) k = j; [ifs addObject:@(pe[k].ifname)]; }
                        for (int c = 0; c < NCONN; c++) self->_pendFds[c] = f[c];
                        self->_pendRoute = [NSString stringWithFormat:@"USBNET(%@)", [ifs componentsJoinedByString:@"+"]]; better = 1;
                        LOG(@"USB 连接已预先建好（%.0fms）", (CFAbsoluteTimeGetCurrent() - t0) * 1000);
                    } else for (int c = 0; c < NCONN; c++) if (f[c] >= 0) close(f[c]);
                }
                else if (routeRank(self->_route) > 2 && !getenv("NOLAN")) { char ip[INET_ADDRSTRLEN]; lanIP(ip); int t = connectTCP(ip); if (t >= 0) { close(t); better = 1; } }   // AWDL → 家里网络恢复了就换回去
                else if (routeRank(self->_route) > 1 && !getenv("NOUSB")) {
                    // 插线后 usbmux 比 USB 网卡早几秒出现：先别急着切到较慢的 usbmux，等 USB 网卡；8 秒后网卡还没有才用 usbmux
                    int t = connectUSB();
                    if (t >= 0) { close(t); if (!self->_usbSeenT) self->_usbSeenT = CFAbsoluteTimeGetCurrent(); else if (CFAbsoluteTimeGetCurrent() - self->_usbSeenT > 8) better = 1; }
                    else self->_usbSeenT = 0;
                }
                if (better) {
                    LOG(@"发现更好的线路，从 %@ 升级", self->_route); self->_usbSeenT = 0;
                    for (int c = 0; c < NCONN; c++) if (self->_fd[c] >= 0) shutdown(self->_fd[c], SHUT_RDWR);   // 先让卡在无线发送上的线程立刻返回，切换不排队
                    dispatch_sync(self->_workQ, ^{ [self dropLink:@"upgrade"]; }); continue;
                }
            }
            // 连着 USB 网卡时每 0.2 秒看一眼网卡：一拔线马上断开并改走无线（不用等发送缓冲堆满、写超时）
            for (int k = 0; k < 5; k++) {
                usleep(200000);
                if (self->_fd[0] >= 0) { int L = screenLocked();   // 锁屏状态变了就告诉 iPad（显示 / 收起密码键盘按钮）
                    if (L != self->_lockSent) { uint8_t b = L; [self sendCtl:26 bytes:&b len:1]; if (self->_lockSent >= 0 || L) LOG(L ? @"Mac 锁屏 → iPad 显示密码键盘按钮" : @"Mac 已解锁"); self->_lockSent = L; } }
                [self audioCheck];
                // 心跳：iPad 每 0.25 秒报一次平安；1.2 秒收不到 = 这条线路断了（Wi‑Fi 掉线、走出范围），立刻换线路
                if (self->_fd[0] >= 0 && self->_hbSeen && CFAbsoluteTimeGetCurrent() - self->_lastRx > 1.2) {
                    NSString *r = self->_route; if ([r isEqual:@"LAN"]) self->_skipLANOnce = YES;   // 家里网络断了：下一轮直接试 AWDL
                    for (int c = 0; c < NCONN; c++) if (self->_fd[c] >= 0) shutdown(self->_fd[c], SHUT_RDWR);
                    dispatch_sync(self->_workQ, ^{ [self dropLink:[NSString stringWithFormat:@"心跳超时（%@ 上 1.2 秒没回应）", r]]; });
                    break;
                }
                NSString *r = self->_route;
                if (self->_fd[0] >= 0 && [r hasPrefix:@"USBNET("]) {
                    NSString *ifs = [r substringWithRange:NSMakeRange(7, r.length - 8)]; BOOL gone = NO;
                    if (![r isEqual:self->_watchRoute]) {   // 新连接：只监视此刻确实激活的网卡（避免把本来就"未激活"的误判成拔线）
                        self->_watchRoute = r; NSMutableArray *w = [NSMutableArray new];
                        for (NSString *n in [ifs componentsSeparatedByString:@"+"]) if (ifUp(n.UTF8String) && ![w containsObject:n]) [w addObject:n];
                        self->_watchIfs = w; LOG(@"监视 USB 网卡：%@", w.count ? [w componentsJoinedByString:@" "] : @"（无可监视的）");
                    }
                    for (NSString *n in self->_watchIfs) if (!ifUp(n.UTF8String)) { gone = YES; break; }
                    if (gone) { self->_skipUSBOnce = YES; self->_watchRoute = nil;
                        for (int c = 0; c < NCONN; c++) if (self->_fd[c] >= 0) shutdown(self->_fd[c], SHUT_RDWR);
                        dispatch_sync(self->_workQ, ^{ [self dropLink:@"USB 网卡断开（拔线）"]; }); break; }
                }
            }
        }
    });
}

- (void)run {
    if (!AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{(__bridge id)kAXTrustedCheckOptionPrompt: @YES})) LOG(@"需要 辅助功能 权限（输入注入）");
    if (!CGPreflightScreenCaptureAccess()) { CGRequestScreenCaptureAccess(); LOG(@"需要 屏幕录制 权限"); }
    if (![self makeDisplay]) exit(2);
    _statT = CFAbsoluteTimeGetCurrent();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [self startStream]; });
    [self connectLoop];
    gLocalCursor = ![[NSUserDefaults.alloc initWithSuiteName:@"com.ipadbook.padhost"] boolForKey:@"noLocalCursor"];
    [self startCursor];
    gNoRowCrop = getenv("NOROWCROP") != NULL;
    gVerify = [[NSUserDefaults.alloc initWithSuiteName:@"com.ipadbook.padhost"] boolForKey:@"verify"];
    { NSUserDefaults *ud = [NSUserDefaults.alloc initWithSuiteName:@"com.ipadbook.padhost"];
      if ([ud doubleForKey:@"fpsWifi"] > 0) gFpsWifi = [ud doubleForKey:@"fpsWifi"]; if ([ud doubleForKey:@"fpsUsb"] > 0) gFpsUsb = [ud doubleForKey:@"fpsUsb"];
      if (getenv("FPSWIFI")) gFpsWifi = atof(getenv("FPSWIFI"));
      gFpsWifiMax = gFpsWifi;
      if ([ud stringForKey:@"ipadUDID"].length) kUDID = strdup([ud stringForKey:@"ipadUDID"].UTF8String);
      if ([ud objectForKey:@"fullVideo"]) gFullVid = [ud boolForKey:@"fullVideo"]; if (getenv("FULLVID")) gFullVid = atoi(getenv("FULLVID"));
      if ([ud integerForKey:@"vidMbps"] > 0) gVidMbps = (int)[ud integerForKey:@"vidMbps"]; gVidMbpsMax = gVidMbps; gVidRate = gVidMbps * 1e6 / 8 * 5; if ([ud integerForKey:@"wifiSndKB"] > 0) gWifiSndKB = (int)[ud integerForKey:@"wifiSndKB"];
      if ([ud doubleForKey:@"vidScale"] > 0) gVidScale = [ud doubleForKey:@"vidScale"]; if (getenv("VIDSCALE")) gVidScale = atof(getenv("VIDSCALE")); }
    [NSTimer scheduledTimerWithTimeInterval:3 repeats:YES block:^(NSTimer *t) {
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent(), dt = now - self->_statT;
        if (self->_cbs)
            LOG(@"%@: captured %.0f/s, sent %.0f fps, %.0f MB/s, %.0f tiles/frame, scroll-moves %.0f/s, copies %.0f/frame, work %.1f ms/frame, skipped %.0f/s, capture->sent %.1f ms (max %.1f), keytap keys %llu, udp pkts %llu retx %llu nacks %llu rate %.0f MB/s | 无损跳过 %.0f/s | 运动层 %@ %.0f fps %.1f MB/s 关键帧 %llu 丢弃 %llu 池空 %llu",
                self->_route ?: @"-", self->_cbs / dt, self->_frames / dt, self->_bytes / dt / 1e6,
                self->_frames ? (double)self->_tiles / self->_frames : 0, self->_moves / dt, self->_frames ? (double)self->_copies / self->_frames : 0, self->_frames ? self->_workMs / self->_frames : 0, self->_skips / dt, self->_latN ? self->_latSum / self->_latN : 0, self->_latMax, self->_rawKeys, gUdpPkts, gUdpRetx, gUdpNacks, gRate / 1e6, self->_skipLoss / dt, self->_oW ? [NSString stringWithFormat:@"%dx%d@%d,%d", self->_oW, self->_oH, self->_oX, self->_oY] : @"-", self->_vFrames2 / dt, self->_vBytes / dt / 1e6, self->_vKeys, self->_vDropped, self->_vPoolFail); self->_vDropped = 0; self->_vPoolFail = 0; self->_vFrames2 = 0; self->_vBytes = 0; self->_vKeys = 0; self->_skipLoss = 0; gUdpPkts = gUdpRetx = gUdpNacks = 0;
        self->_latSum = 0; self->_latN = 0; self->_latMax = 0;
        self->_cbs = self->_frames = self->_bytes = self->_tiles = self->_skips = self->_moves = self->_copies = 0; self->_workMs = 0; self->_statT = now;
    }];
}
@end

int main(void) {
    @autoreleasepool {
        signal(SIGPIPE, SIG_IGN);
        [NSApplication sharedApplication].activationPolicy = NSApplicationActivationPolicyProhibited;
        Host *h = [Host new];
        [h run];
        dispatch_source_t s = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
        signal(SIGTERM, SIG_IGN);
        dispatch_source_set_event_handler(s, ^{ exit(0); });
        dispatch_resume(s);
        [[NSRunLoop mainRunLoop] run];
    }
}
