// padctl — iPad 端模式控制（root LaunchDaemon）
//   127.0.0.1:7123  PadView 在前台时连着 → front=1；断开 → front=0。padctl 可向它发 "home" 让它退到后台
//   [::]:7124       Mac（MacKBD）连进来（usbmux / USB 网卡 / 局域网 / AWDL 都可）：
//                   上行 "front 0|1\n"（连上即发一次，之后变化时发）；下行 "open\n"（打开 PadView）/"home\n"（PadView 退后台）
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <errno.h>
#include <time.h>
#include <stdarg.h>
#include <signal.h>
#include <pthread.h>
#include <spawn.h>
#include <dlfcn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>

// 模拟 iPad 实体音量键（消费类 HID：0xE9 音量+、0xEA 音量−、0xE2 静音）：iPad 显示自己的音量提示，和按实体键一样
static void volKey(uint32_t usage) {
    static void *(*cCreate)(void *); static void *(*eCreate)(void *, uint64_t, uint32_t, uint32_t, int, uint32_t);
    static void (*eSender)(void *, uint64_t); static void (*cDispatch)(void *, void *); static void *client;
    if (!client) { void *h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW); if (!h) return;
        cCreate = dlsym(h, "IOHIDEventSystemClientCreate"); eCreate = dlsym(h, "IOHIDEventCreateKeyboardEvent");
        eSender = dlsym(h, "IOHIDEventSetSenderID"); cDispatch = dlsym(h, "IOHIDEventSystemClientDispatchEvent");
        if (!cCreate || !eCreate || !cDispatch) return; client = cCreate(NULL); if (!client) return; }
    for (int down = 1; down >= 0; down--) {
        void *e = eCreate(NULL, mach_absolute_time(), 0x0C, usage, down, 0); if (!e) return;
        if (eSender) eSender(e, 0x8000000817319372ULL);
        cDispatch(client, e); CFRelease(e);
    }
}
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <sys/wait.h>
#include <sys/sysctl.h>
#include <CoreFoundation/CoreFoundation.h>
extern char **environ;
#define MAXC 8
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static int viewFd = -1, macs[MAXC], front = 0;

static void logf_(const char *fmt, ...) {
    time_t t = time(NULL); char ts[32]; strftime(ts, sizeof ts, "%m-%d %H:%M:%S", localtime(&t));
    va_list ap; va_start(ap, fmt); fprintf(stderr, "%s ", ts); vfprintf(stderr, fmt, ap); fputc('\n', stderr); va_end(ap);
}
static void broadcast(void) {   // 调用者持锁
    char m[16]; int n = snprintf(m, sizeof m, "front %d\n", front);
    for (int i = 0; i < MAXC; i++) if (macs[i] >= 0 && send(macs[i], m, n, MSG_DONTWAIT) != n) { close(macs[i]); macs[i] = -1; }
}
#define FRONT_FILE "/var/jb/var/run/padctl.front"
static int deliberate = 0;   // Mac 主动要求 home → 离开前台是预期的
static void saveFront(void) { FILE *f = fopen(FRONT_FILE, "w"); if (f) { fprintf(f, "%d %d\n", front, deliberate); fclose(f); } }
/// iPad 的多指系统手势（四/五指捏合回主屏等，"设置 → 多任务与手势"里的开关 = SpringBoard 的 SBUseSystemGestures）：
/// PadView 在前台（Mac 模式）时关掉，免得四指捏合把 Mac 模式切回 iPad；离开时恢复成用户原来的设置
#define SBGEST_FILE "/var/jb/var/run/padctl.sbgest"   // 存用户原来的值：u 未设置 / 1 开 / 0 关
static void sysGestures(int macMode) {
    CFStringRef key = CFSTR("SBUseSystemGestures"), dom = CFSTR("com.apple.springboard"), user = CFSTR("mobile");
    if (macMode) {
        if (access(SBGEST_FILE, F_OK) != 0) {   // 只在第一次关时记下原值
            CFPropertyListRef x = CFPreferencesCopyValue(key, dom, user, kCFPreferencesAnyHost);
            FILE *f = fopen(SBGEST_FILE, "w"); if (f) { fputs(!x ? "u" : CFBooleanGetValue(x) ? "1" : "0", f); fclose(f); } if (x) CFRelease(x);
        }
        CFPreferencesSetValue(key, kCFBooleanFalse, dom, user, kCFPreferencesAnyHost);
        logf_("iPad 多指系统手势：关（Mac 模式）");
    } else {
        char o = 'u'; FILE *f = fopen(SBGEST_FILE, "r"); if (!f) return; o = fgetc(f); fclose(f);
        CFPreferencesSetValue(key, o == 'u' ? NULL : o == '1' ? kCFBooleanTrue : kCFBooleanFalse, dom, user, kCFPreferencesAnyHost);
        unlink(SBGEST_FILE); logf_("iPad 多指系统手势：恢复原设置（%s）", o == 'u' ? "默认" : o == '1' ? "开" : "关");
    }
    CFPreferencesSynchronize(dom, user, kCFPreferencesAnyHost);
}
static void setFront(int f) {
    pthread_mutex_lock(&mu);
    if (front != f) { front = f; logf_("PadView %s", f ? "前台 → Mac 模式" : "离开前台 → iPad 模式"); broadcast(); saveFront(); sysGestures(f); }
    pthread_mutex_unlock(&mu);
}
static int listenOn(int v6, int port) {
    int s = socket(v6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0), one = 1, zero = 0;
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    if (v6) {
        setsockopt(s, IPPROTO_IPV6, IPV6_V6ONLY, &zero, sizeof zero);
        setsockopt(s, SOL_SOCKET, 0x1104 /* SO_RECV_ANYIF：AWDL 也收 */, &one, sizeof one);
        struct sockaddr_in6 a = {.sin6_len = sizeof a, .sin6_family = AF_INET6, .sin6_port = htons(port), .sin6_addr = in6addr_any};
        if (bind(s, (void *)&a, sizeof a) || listen(s, 4)) { logf_("bind %d failed %d", port, errno); exit(1); }
    } else {
        struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons(port), .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
        if (bind(s, (void *)&a, sizeof a) || listen(s, 4)) { logf_("bind %d failed %d", port, errno); exit(1); }
    }
    return s;
}
/// 只接受：本机（usbmux 进来也是本机）、链路本地（USB 网卡 / AWDL）、Mac 的局域网和 WireGuard 地址
static int allowed(struct sockaddr_in6 *a) {
    const uint8_t *b = a->sin6_addr.s6_addr;
    if (IN6_IS_ADDR_LOOPBACK(&a->sin6_addr) || IN6_IS_ADDR_LINKLOCAL(&a->sin6_addr)) return 1;
    if (IN6_IS_ADDR_V4MAPPED(&a->sin6_addr)) {
        uint32_t v4 = (b[12] << 24) | (b[13] << 16) | (b[14] << 8) | b[15];
        return (v4 >> 24) == 127 || (v4 >> 24) == 10 || (v4 >> 20) == 0xAC1 /* 172.16/12 */ || (v4 >> 16) == 0xC0A8 /* 192.168/16 */;
    }
    return 0;
}
static void spawnOpen(void) {
    pid_t p; char *argv[] = {"/var/jb/usr/bin/uiopen", "--bundleid", "com.ipadbook.padview", NULL};
    if (posix_spawn(&p, argv[0], NULL, NULL, argv, environ) == 0) waitpid(p, NULL, 0);
}
/// PadView 进程还在吗（退到后台 = 还在；被杀 = 不在）
static int padviewAlive(void) {
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0}; size_t len = 0;
    if (sysctl(mib, 4, NULL, &len, NULL, 0)) return 1;
    struct kinfo_proc *kp = malloc(len + 4096); len += 4096;
    if (sysctl(mib, 4, kp, &len, NULL, 0)) { free(kp); return 1; }
    int n = (int)(len / sizeof *kp), alive = 0;
    for (int i = 0; i < n; i++) if (!strcmp(kp[i].kp_proc.p_comm, "PadView")) { alive = 1; break; }
    free(kp); return alive;
}
static int relaunchAllowed(void) {   // 5 分钟内最多 3 次
    time_t now = time(NULL), hist[3] = {0}; FILE *h = fopen("/var/jb/var/run/padctl.relaunch", "r");
    if (h) { for (int i = 0; i < 3; i++) if (fscanf(h, "%ld", &hist[i]) != 1) hist[i] = 0; fclose(h); }
    int recent = 0; for (int i = 0; i < 3; i++) recent += now - hist[i] < 300;
    if (recent >= 3) return 0;
    h = fopen("/var/jb/var/run/padctl.relaunch", "w"); if (h) { fprintf(h, "%ld %ld %ld\n", now, hist[0], hist[1]); fclose(h); }
    return 1;
}
static void *viewServer(void *x) {
    int s = listenOn(0, 7123);
    while (1) {
        int fd = accept(s, NULL, NULL); if (fd < 0) continue;
        pthread_mutex_lock(&mu); if (viewFd >= 0) close(viewFd); viewFd = fd; pthread_mutex_unlock(&mu);
        setFront(1);
        char b[64]; while (recv(fd, b, sizeof b, 0) > 0) {}
        pthread_mutex_lock(&mu); int mine = viewFd == fd; if (mine) viewFd = -1; pthread_mutex_unlock(&mu);
        close(fd);
        if (mine) {
            int wasFront = front, del = deliberate;
            usleep(400000);   // 给系统一点时间回收进程
            if (wasFront && !del && !padviewAlive()) {   // Mac 模式下 PadView 意外死亡 → 立即拉回（不经过 iPad 模式）
                if (relaunchAllowed()) { logf_("自愈：PadView 进程意外消失 → 立即重新拉起"); spawnOpen(); continue; }
                logf_("自愈：5 分钟内已拉起 3 次，不再自动拉起");
            }
            setFront(0);
        }
    }
}
static void *macClient(void *x) {
    int fd = (int)(intptr_t)x; char buf[256]; int len = 0;
    while (1) {
        ssize_t r = recv(fd, buf + len, sizeof buf - 1 - len, 0); if (r <= 0) break;
        len += r; buf[len] = 0; char *nl;
        while ((nl = strchr(buf, '\n'))) {
            *nl = 0;
            if (!strncmp(buf, "vol ", 4)) { volKey(!strcmp(buf + 4, "up") ? 0xE9 : !strcmp(buf + 4, "down") ? 0xEA : 0xE2); }   // Mac 模式 + 无线时 Mac 的音量键
            else if (!strcmp(buf, "ping")) { char m[16]; int n = snprintf(m, sizeof m, "pong %d\n", front); send(fd, m, n, MSG_DONTWAIT); }   // Mac 的控制通道心跳
            else if (!strcmp(buf, "open")) { logf_("Mac 请求：打开 PadView"); deliberate = 0; spawnOpen(); }
            else if (!strcmp(buf, "home")) { deliberate = 1;
                logf_("Mac 请求：PadView 退后台");
                pthread_mutex_lock(&mu); if (viewFd >= 0) send(viewFd, "home\n", 5, MSG_DONTWAIT); pthread_mutex_unlock(&mu);
            }
            len -= nl + 1 - buf; memmove(buf, nl + 1, len + 1);
        }
    }
    pthread_mutex_lock(&mu); for (int i = 0; i < MAXC; i++) if (macs[i] == fd) macs[i] = -1; pthread_mutex_unlock(&mu);
    close(fd); return NULL;
}
#include <execinfo.h>
static void fatal(int sig) { void *bt[32]; int n = backtrace(bt, 32); logf_("FATAL signal %d", sig); backtrace_symbols_fd(bt, n, 2); signal(sig, SIG_DFL); raise(sig); }
/// 提高自己在系统内存回收里的优先级：默认 40（后台守护）会在内存紧张时最先被杀
extern int memorystatus_control(uint32_t cmd, int32_t pid, uint32_t flags, void *buf, size_t size);
typedef struct { int32_t priority; uint64_t user_data; } msprio_t;
static void raiseJetsamPriority(void) {
    msprio_t p = {180, 0};
    int rc = memorystatus_control(2 /* SET_PRIORITY_PROPERTIES */, getpid(), 0, &p, sizeof p);
    logf_("jetsam priority -> 180 (rc=%d)", rc);
}
int main(void) {
    signal(SIGSEGV, fatal); signal(SIGBUS, fatal); signal(SIGABRT, fatal); signal(SIGILL, fatal);
    signal(SIGPIPE, SIG_IGN);
    for (int i = 0; i < MAXC; i++) macs[i] = -1;
    pthread_t t; pthread_create(&t, NULL, viewServer, NULL);
    int s = listenOn(1, 7124), one = 1;
    raiseJetsamPriority();
    logf_("padctl ready");
    // 自愈：上次退出时 PadView 在前台（Mac 模式），而且不是 Mac 主动让它退的 → 现在它不在了就重新拉起（5 分钟内最多 3 次）
    { int was = 0, del = 0; FILE *f = fopen(FRONT_FILE, "r"); if (f) { if (fscanf(f, "%d %d", &was, &del) != 2) was = 0; fclose(f); }
      if (was && !del) {
        time_t now = time(NULL), hist[3] = {0}; FILE *h = fopen("/var/jb/var/run/padctl.relaunch", "r");
        if (h) { for (int i = 0; i < 3; i++) if (fscanf(h, "%ld", &hist[i]) != 1) hist[i] = 0; fclose(h); }
        int recent = 0; for (int i = 0; i < 3; i++) recent += now - hist[i] < 300;
        if (recent < 3) {
            sleep(2);   // 等 PadView 若还活着会先连上来
            pthread_mutex_lock(&mu); int up = viewFd >= 0; pthread_mutex_unlock(&mu);
            if (!up) { logf_("自愈：PadView 意外消失（上次在 Mac 模式）→ 重新拉起"); spawnOpen();
                h = fopen("/var/jb/var/run/padctl.relaunch", "w"); if (h) { fprintf(h, "%ld %ld %ld\n", now, hist[0], hist[1]); fclose(h); } }
        } else logf_("自愈：5 分钟内已拉起 3 次，不再自动拉起");
      } }
    while (1) {
        struct sockaddr_in6 a; socklen_t al = sizeof a;
        int fd = accept(s, (void *)&a, &al); if (fd < 0) continue;
        if (!allowed(&a)) { char ip[64]; inet_ntop(AF_INET6, &a.sin6_addr, ip, sizeof ip); logf_("拒绝 %s", ip); close(fd); continue; }
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
        pthread_mutex_lock(&mu);
        int slot = -1; for (int i = 0; i < MAXC; i++) if (macs[i] < 0) { slot = i; break; }
        if (slot < 0) { pthread_mutex_unlock(&mu); close(fd); continue; }
        macs[slot] = fd;
        char m[16]; int n = snprintf(m, sizeof m, "front %d\n", front); send(fd, m, n, 0);
        pthread_mutex_unlock(&mu);
        pthread_t c; pthread_create(&c, NULL, macClient, (void *)(intptr_t)fd); pthread_detach(c);
    }
}
