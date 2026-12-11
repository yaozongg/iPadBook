// keytap — PadView 模式下接管 iPad 实体键盘（含 Cmd+Tab、地球键、媒体键），在 iPadOS 处理前截下转给 Mac
// 作为 root LaunchDaemon 常驻；监听 127.0.0.1:7123。PadView 在前台且连着 Mac 时连上来 → 开始接管；断开 → 键盘还给 iPadOS
// 发给 PadView 的帧: [u8 down][u16 page][u16 usage]
#include <CoreFoundation/CoreFoundation.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <time.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
typedef void *IOHIDEventSystemClientRef, *IOHIDEventRef, *IOHIDServiceClientRef;
typedef bool (*FilterCB)(void *, void *, IOHIDServiceClientRef, IOHIDEventRef);
extern IOHIDEventSystemClientRef IOHIDEventSystemClientCreateWithType(CFAllocatorRef, int, void *);
extern void IOHIDEventSystemClientRegisterEventFilterCallback(IOHIDEventSystemClientRef, FilterCB, void *, void *);
extern void IOHIDEventSystemClientScheduleWithRunLoop(IOHIDEventSystemClientRef, CFRunLoopRef, CFStringRef);
extern uint32_t IOHIDEventGetType(IOHIDEventRef);
extern CFIndex IOHIDEventGetIntegerValue(IOHIDEventRef, uint32_t);
extern CFTypeRef IOHIDServiceClientCopyProperty(IOHIDServiceClientRef, CFStringRef);

static volatile int peer = -1;
static int testMode;   // KEYTAP_TEST=1：连虚拟键盘也接管（自测用）     // PadView 的连接；>=0 表示接管中
static void logf_(const char *fmt, ...) {
    time_t t = time(NULL); char ts[32]; strftime(ts, sizeof ts, "%m-%d %H:%M:%S", localtime(&t));
    va_list ap; va_start(ap, fmt); fprintf(stderr, "%s ", ts); vfprintf(stderr, fmt, ap); fputc('\n', stderr); va_end(ap);
}
static bool isOurVirtual(IOHIDServiceClientRef s) {
    if (!s) return false;
    CFTypeRef p = IOHIDServiceClientCopyProperty(s, CFSTR("Product")); bool r = false;
    if (p) { r = CFGetTypeID(p) == CFStringGetTypeID() && CFEqual(p, CFSTR("Mac Keyboard")); CFRelease(p); }
    return r;
}
static bool filter(void *t, void *r, IOHIDServiceClientRef s, IOHIDEventRef e) {
    int fd = peer;
    if (fd < 0 || IOHIDEventGetType(e) != 3 || (!testMode && isOurVirtual(s))) return false;   // 3 = keyboard 事件
    long page = IOHIDEventGetIntegerValue(e, 3 << 16), usage = IOHIDEventGetIntegerValue(e, (3 << 16) | 1), down = IOHIDEventGetIntegerValue(e, (3 << 16) | 2);
    uint8_t m[5] = {(uint8_t)(down != 0), page >> 8, page, usage >> 8, usage};
    if (send(fd, m, 5, MSG_DONTWAIT) != 5) return false;   // 发不出去就别吞，免得键盘"消失"
    return true;
}
static void *server(void *arg) {
    int s = socket(AF_INET, SOCK_STREAM, 0), one = 1;
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons(7123), .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    if (bind(s, (void *)&a, sizeof a) || listen(s, 2)) { logf_("bind failed %d", errno); exit(1); }
    while (1) {
        int fd = accept(s, NULL, NULL); if (fd < 0) continue;
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
        int old = peer; peer = fd; if (old >= 0) close(old);
        logf_("PadView attached: keyboard → Mac");
        char b[64]; while (recv(fd, b, sizeof b, 0) > 0) {}      // PadView 断开 = 退出接管
        if (peer == fd) { peer = -1; logf_("PadView detached: keyboard → iPadOS"); }
        close(fd);
    }
    return NULL;
}
int main(void) {
    signal(SIGPIPE, SIG_IGN);
    testMode = getenv("KEYTAP_TEST") != NULL;
    IOHIDEventSystemClientRef c = IOHIDEventSystemClientCreateWithType(kCFAllocatorDefault, 0, NULL);
    if (!c) { logf_("HID admin client failed"); return 1; }
    IOHIDEventSystemClientRegisterEventFilterCallback(c, filter, NULL, NULL);
    IOHIDEventSystemClientScheduleWithRunLoop(c, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
    pthread_t th; pthread_create(&th, NULL, server, NULL);
    logf_("keytap ready");
    CFRunLoopRun();
}
