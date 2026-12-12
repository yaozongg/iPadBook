// ifctl list | up <if> | down <if> | media <if>
// iPad 端（root）开关 USB 网卡，用来不动手模拟拔线/插线：ifctl down anpi0; ifctl down en2 …… ifctl up anpi0; ifctl up en2
// iOS SDK 没有 net/if_media.h：编译时从 macOS SDK 拷一份到 -I 目录
#include <ifaddrs.h>
#include <net/if.h>
#include <net/if_media.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
int main(int c, char **v) {
  if (c >= 2 && !strcmp(v[1], "list")) { struct ifaddrs *ia, *p; getifaddrs(&ia);
    for (p = ia; p; p = p->ifa_next) { char a[64] = ""; if (p->ifa_addr && p->ifa_addr->sa_family == AF_INET6) inet_ntop(AF_INET6, &((struct sockaddr_in6 *)p->ifa_addr)->sin6_addr, a, sizeof a);
      else if (p->ifa_addr && p->ifa_addr->sa_family == AF_INET) inet_ntop(AF_INET, &((struct sockaddr_in *)p->ifa_addr)->sin_addr, a, sizeof a); else continue;
      printf("%s flags=%x %s\n", p->ifa_name, p->ifa_flags, a); } return 0; }
  if (c < 3) return 2;
  int s = socket(AF_INET, SOCK_DGRAM, 0); struct ifreq r; memset(&r, 0, sizeof r); strlcpy(r.ifr_name, v[2], sizeof r.ifr_name);
  if (!strcmp(v[1], "media")) { struct ifmediareq m; memset(&m, 0, sizeof m); strlcpy(m.ifm_name, v[2], sizeof m.ifm_name); ioctl(s, SIOCGIFMEDIA, &m); printf("active=%d\n", !!(m.ifm_status & IFM_ACTIVE)); return 0; }
  if (ioctl(s, SIOCGIFFLAGS, &r)) { perror("get"); return 1; }
  if (!strcmp(v[1], "up")) r.ifr_flags |= IFF_UP; else r.ifr_flags &= ~IFF_UP;
  if (ioctl(s, SIOCSIFFLAGS, &r)) { perror("set"); return 1; } printf("%s %s\n", v[2], v[1]); return 0; }
