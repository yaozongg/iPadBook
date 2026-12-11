// dispctl — 断开/恢复 MacBook 内屏（像 Mac mini 一样没有内置显示器）
//   dispctl off | on | status | test <秒>（断开，到时自动恢复，除非 /tmp/dispctl.keep 存在）
//   dispctl daemon：常驻，开机/唤醒/显示器变动时自动断开内屏，并把外接显示器设为主屏
//   （~/Documents/Scripts/headless/disable 不存在时守护进程不动内屏：rm 它即可恢复内屏）
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <AppKit/AppKit.h>
extern CGError CGSConfigureDisplayEnabled(CGDisplayConfigRef, CGDirectDisplayID, bool);
static CGDirectDisplayID builtin(void) {
    CGDirectDisplayID ids[16]; uint32_t n = 0; CGGetOnlineDisplayList(16, ids, &n);
    for (uint32_t i = 0; i < n; i++) if (CGDisplayIsBuiltin(ids[i])) return ids[i];
    return 0;
}
static int others(CGDirectDisplayID skip) {   // 除内屏外还在工作的显示器数（外接 + 虚拟）
    CGDirectDisplayID ids[16]; uint32_t n = 0, k = 0; CGGetActiveDisplayList(16, ids, &n);
    for (uint32_t i = 0; i < n; i++) if (ids[i] != skip && !CGDisplayIsBuiltin(ids[i])) k++;
    return k;
}
static CGError setEnabled(CGDirectDisplayID d, bool on) {
    CGDisplayConfigRef c; CGBeginDisplayConfiguration(&c);
    CGError e = CGSConfigureDisplayEnabled(c, d, on);
    if (e) { CGCancelDisplayConfiguration(c); return e; }
    return CGCompleteDisplayConfiguration(c, kCGConfigureForSession);
}
static void LOGF(const char *fmt, ...) {
    time_t t = time(NULL); char ts[32]; strftime(ts, sizeof ts, "%m-%d %H:%M:%S", localtime(&t));
    va_list ap; va_start(ap, fmt); fprintf(stderr, "%s ", ts); vfprintf(stderr, fmt, ap); fputc('\n', stderr); va_end(ap);
}
static const char *flagPath(void) { static char p[512]; snprintf(p, sizeof p, "%s/Documents/Scripts/headless/disable", getenv("HOME")); return p; }
/// 外接（非内置、非虚拟）显示器设为主屏：把它挪到原点，其余跟着平移
static void fixMain(void) {
    CGDirectDisplayID ids[16]; uint32_t n = 0; CGGetActiveDisplayList(16, ids, &n);
    CGDirectDisplayID ext = 0;
    for (uint32_t i = 0; i < n; i++) if (!CGDisplayIsBuiltin(ids[i]) && CGDisplayVendorNumber(ids[i]) != 0x1234) { ext = ids[i]; break; }
    if (!ext || CGDisplayIsMain(ext)) return;
    CGRect e = CGDisplayBounds(ext);
    CGDisplayConfigRef c; CGBeginDisplayConfiguration(&c);
    for (uint32_t i = 0; i < n; i++) { CGRect b = CGDisplayBounds(ids[i]); CGConfigureDisplayOrigin(c, ids[i], (int32_t)(b.origin.x - e.origin.x), (int32_t)(b.origin.y - e.origin.y)); }
    CGError r = CGCompleteDisplayConfiguration(c, kCGConfigureForSession);
    LOGF("main display -> %u (rc=%d)", ext, r);
}
static void enforce(void) {
    if (access(flagPath(), F_OK)) return;
    CGDirectDisplayID b = builtin();
    if (b) { CGError e = setEnabled(b, false); LOGF("builtin %u disabled (rc=%d), others=%d", b, e, others(b)); }
    fixMain();
}
static void reconf(CGDirectDisplayID d, CGDisplayChangeSummaryFlags f, void *u) {
    if (f & kCGDisplayBeginConfigurationFlag) return;
    static dispatch_block_t pend;   // 去抖：变动停下 1 秒后再处理
    if (pend) dispatch_block_cancel(pend);
    pend = dispatch_block_create(0, ^{ enforce(); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), pend);
}
int main(int argc, char **argv) {
    const char *cmd = argc > 1 ? argv[1] : "status";
    CGDirectDisplayID b = builtin();
    if (!strcmp(cmd, "daemon")) {
        LOGF("headless daemon start (flag %s)", access(flagPath(), F_OK) ? "absent" : "present");
        enforce();
        CGDisplayRegisterReconfigurationCallback(reconf, NULL);
        [[NSWorkspace sharedWorkspace].notificationCenter addObserverForName:NSWorkspaceDidWakeNotification object:nil queue:nil
            usingBlock:^(NSNotification *n) { LOGF("wake"); dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ enforce(); }); }];
        dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());   // 兜底：每 30 秒检查一次
        dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC), 30 * NSEC_PER_SEC, NSEC_PER_SEC);
        dispatch_source_set_event_handler(t, ^{ if (!access(flagPath(), F_OK) && builtin()) enforce(); });
        dispatch_resume(t);
        [[NSRunLoop mainRunLoop] run];
    }
    if (!strcmp(cmd, "status")) { printf("builtin=%s others=%d\n", b ? "on" : "off", others(b)); return 0; }
    if (!strcmp(cmd, "on"))  { if (b) { puts("already on"); return 0; } CGError e = setEnabled(1, true); printf("on rc=%d\n", e); return e != 0; }
    if (!strcmp(cmd, "off") || !strcmp(cmd, "test")) {
        if (!b) { puts("already off"); return 0; }
        CGError e = setEnabled(b, false); printf("off rc=%d\n", e);
        if (e || strcmp(cmd, "test")) return e != 0;
        int secs = argc > 2 ? atoi(argv[2]) : 20; sleep(secs);
        if (access("/tmp/dispctl.keep", F_OK)) { e = setEnabled(b, true); printf("auto-restored rc=%d\n", e); }
        return 0;
    }
    fprintf(stderr, "usage: dispctl off|on|status|test [secs]\n"); return 2;
}
