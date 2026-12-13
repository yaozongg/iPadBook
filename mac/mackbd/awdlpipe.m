// awdlpipe <端口>：通过 AWDL（不经路由器）连到 iPad 上的 awdlrelay，再转到 iPad 本机的 <端口>（22 或 7124），标准输入输出直通。
// 给 MacKBD 用：键鼠通道 ssh -o ProxyCommand="awdlpipe 22"；控制通道直接 awdlpipe 7124。连不上 4 秒内退出（返回 1）。
#import <Foundation/Foundation.h>
#import <Network/Network.h>
#include <unistd.h>
int main(int argc, char **argv) { @autoreleasepool {
    if (argc < 2) return 2; uint16_t port = atoi(argv[1]);
    nw_parameters_t p = nw_parameters_create_secure_tcp(NW_PARAMETERS_DISABLE_PROTOCOL, ^(nw_protocol_options_t o) { nw_tcp_options_set_no_delay(o, true); });
    nw_parameters_set_include_peer_to_peer(p, true);
    nw_parameters_set_service_class(p, nw_service_class_interactive_voice);   // 键鼠：最高优先级、最低延迟
    // 只许 AWDL：其余网卡（家里 Wi‑Fi、USB 等）全部禁止
    nw_path_monitor_t m = nw_path_monitor_create(); dispatch_semaphore_t ms = dispatch_semaphore_create(0); __block BOOL got = NO;
    nw_path_monitor_set_queue(m, dispatch_get_global_queue(0, 0));
    nw_path_monitor_set_update_handler(m, ^(nw_path_t path) { if (got) return; got = YES;
        nw_path_enumerate_interfaces(path, ^bool(nw_interface_t i) { if (strcmp(nw_interface_get_name(i), "awdl0")) nw_parameters_prohibit_interface(p, i); return true; });
        dispatch_semaphore_signal(ms); });
    nw_path_monitor_start(m); dispatch_semaphore_wait(ms, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)); nw_path_monitor_cancel(m);
    nw_connection_t c = nw_connection_create(nw_endpoint_create_bonjour_service("padrelay", "_padrelay._tcp", "local."), p);
    dispatch_queue_t q = dispatch_queue_create("awdlpipe", DISPATCH_QUEUE_SERIAL);
    dispatch_semaphore_t ready = dispatch_semaphore_create(0); __block int st = 0;
    nw_connection_set_state_changed_handler(c, ^(nw_connection_state_t s, nw_error_t e) {
        if (s == nw_connection_state_ready && !st) { st = 1; dispatch_semaphore_signal(ready); }
        else if (s == nw_connection_state_failed || s == nw_connection_state_cancelled) { if (!st) { st = -1; dispatch_semaphore_signal(ready); } else exit(0); } });
    nw_connection_set_queue(c, q); nw_connection_start(c);
    dispatch_semaphore_wait(ready, dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC));
    if (st != 1) { fprintf(stderr, "awdlpipe: AWDL 上连不到 iPad 中转服务\n"); return 1; }
    uint8_t hp[2] = {port >> 8, port & 255};
    nw_connection_send(c, dispatch_data_create(hp, 2, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT), NW_CONNECTION_DEFAULT_MESSAGE_CONTEXT, false, ^(nw_error_t e) {});
    __block void (^rx)(void); rx = ^{   // iPad → 标准输出
        nw_connection_receive(c, 1, 1 << 16, ^(dispatch_data_t d, nw_content_context_t x, bool done, nw_error_t e) {
            if (d) dispatch_data_apply(d, ^bool(dispatch_data_t r, size_t off, const void *b, size_t n) { const char *s = b; while (n) { ssize_t w = write(1, s, n); if (w <= 0) exit(0); s += w; n -= w; } return true; });
            if (done || e) exit(0); rx(); }); };
    rx();
    dispatch_async(dispatch_get_global_queue(0, 0), ^{   // 标准输入 → iPad
        char buf[65536]; dispatch_semaphore_t sent = dispatch_semaphore_create(0);
        while (1) { ssize_t n = read(0, buf, sizeof buf); if (n <= 0) break;
            nw_connection_send(c, dispatch_data_create(buf, n, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT), NW_CONNECTION_DEFAULT_MESSAGE_CONTEXT, false, ^(nw_error_t e) { if (e) exit(0); dispatch_semaphore_signal(sent); });
            dispatch_semaphore_wait(sent, DISPATCH_TIME_FOREVER); }
        nw_connection_send(c, NULL, NW_CONNECTION_FINAL_MESSAGE_CONTEXT, true, ^(nw_error_t e) { exit(0); });
    });
    dispatch_main();
}}
