// awdlrelay — iPad 端 AWDL 中转（root 常驻）：让 Mac 的控制通道（padctl 7124）和键鼠通道（sshd 22）在没有路由器时也能走 AWDL
// 监听 7129（允许 AWDL），连接先发 2 字节目标端口（只许 22、7124），之后双向转发到本机该端口。
// 只在 iPad 没连 Wi‑Fi 网络时以 _padrelay._tcp（实例名 padrelay）在 AWDL 上广播；连着路由器时不广播，免得 AWDL 干扰 Wi‑Fi。
#include <dns_sd.h>
#include <dispatch/dispatch.h>
#include <ifaddrs.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <sys/socket.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <time.h>
static void lg(const char *m) { time_t t = time(NULL); char b[32]; strftime(b, sizeof b, "%m-%d %H:%M:%S", localtime(&t)); fprintf(stderr, "%s %s\n", b, m); }
static int wifiJoined(void) { struct ifaddrs *ia; int yes = 0; if (getifaddrs(&ia)) return 1;
  for (struct ifaddrs *p = ia; p; p = p->ifa_next) if (!strcmp(p->ifa_name, "en0") && p->ifa_addr && p->ifa_addr->sa_family == AF_INET) {
    uint32_t a = ntohl(((struct sockaddr_in *)p->ifa_addr)->sin_addr.s_addr); if ((a >> 16) != 0xA9FE) { yes = 1; break; } }
  freeifaddrs(ia); return yes; }
typedef struct { int a, b; } Pair;
static void *pump(void *x) { Pair *p = x; char buf[65536]; ssize_t n; while ((n = recv(p->a, buf, sizeof buf, 0)) > 0) { char *q = buf; while (n > 0) { ssize_t w = send(p->b, q, n, 0); if (w <= 0) goto out; q += w; n -= w; } }
  out: shutdown(p->a, SHUT_RDWR); shutdown(p->b, SHUT_RDWR); return NULL; }
static void *client(void *x) {
  int c = (int)(long)x, one = 1; unsigned char hp[2]; setsockopt(c, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
  if (recv(c, hp, 2, MSG_WAITALL) != 2) { close(c); return NULL; }
  int port = hp[0] << 8 | hp[1]; if (port != 22 && port != 7124) { close(c); return NULL; }
  int t = socket(AF_INET, SOCK_STREAM, 0); struct sockaddr_in a = {.sin_len = sizeof a, .sin_family = AF_INET, .sin_port = htons(port), .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
  if (connect(t, (void *)&a, sizeof a)) { close(c); close(t); return NULL; }
  setsockopt(t, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
  char m[64]; snprintf(m, sizeof m, "中转连接 → 本机 %d", port); lg(m);
  Pair p1 = {c, t}, p2 = {t, c}; pthread_t th; pthread_create(&th, NULL, pump, &p2); pump(&p1); pthread_join(th, NULL); close(c); close(t); return NULL; }
static DNSServiceRef reg; static int regOn = -1;
static void regCB(DNSServiceRef r, DNSServiceFlags f, DNSServiceErrorType e, const char *n, const char *t, const char *d, void *c) {}
static void *watchWifi(void *x) {   // 每 2 秒看 Wi‑Fi：没连网络时才在 AWDL 上广播
  while (1) {
    int want = !wifiJoined();
    if (want != regOn) { DNSServiceRef old = reg; reg = NULL; if (old) DNSServiceRefDeallocate(old);
      if (want) DNSServiceRegister(&reg, kDNSServiceFlagsIncludeP2P | kDNSServiceFlagsIncludeAWDL, kDNSServiceInterfaceIndexAny, "padrelay", "_padrelay._tcp", NULL, NULL, htons(7129), 0, NULL, regCB, NULL);
      if (reg) DNSServiceSetDispatchQueue(reg, dispatch_get_global_queue(0, 0));   // 注册结果在系统队列里处理，换注册时不会和处理线程打架
      regOn = want; lg(want ? "iPad 没连 Wi‑Fi 网络：在 AWDL 上广播中转服务" : "iPad 连着 Wi‑Fi 网络：停止 AWDL 广播"); }
    sleep(2);
  }
  return NULL;
}
int main(void) {
  int s = socket(AF_INET6, SOCK_STREAM, 0), one = 1, zero = 0;
  setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one); setsockopt(s, IPPROTO_IPV6, IPV6_V6ONLY, &zero, sizeof zero);
  setsockopt(s, SOL_SOCKET, 0x1104 /* SO_RECV_ANYIF */, &one, sizeof one);
  if (setsockopt(s, SOL_SOCKET, 0x1113 /* SO_AWDL_UNRESTRICTED */, &one, sizeof one)) lg("允许 AWDL 标记设置失败（缺授权？）");
  struct sockaddr_in6 a = {.sin6_len = sizeof a, .sin6_family = AF_INET6, .sin6_port = htons(7129), .sin6_addr = in6addr_any};
  if (bind(s, (void *)&a, sizeof a) || listen(s, 8)) { lg("监听 7129 失败"); return 1; }
  pthread_t t;
  pthread_create(&t, NULL, watchWifi, NULL);
  lg("awdlrelay 就绪，监听 7129");
  while (1) { int c = accept(s, NULL, NULL); if (c < 0) continue; pthread_t th; pthread_create(&th, NULL, client, (void *)(long)c); pthread_detach(th); }
}
