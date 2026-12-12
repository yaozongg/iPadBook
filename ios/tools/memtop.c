// memtop：按实际内存占用（phys_footprint）列出前 N 个进程
#include <stdint.h>
#include <sys/resource.h>
int proc_listallpids(void *buffer, int buffersize); int proc_pid_rusage(int pid, int flavor, rusage_info_t *buffer); int proc_name(int pid, void *buffer, uint32_t buffersize);

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef struct { int pid; unsigned long long fp; char name[64]; } E;
static int cmp(const void *a, const void *b) { unsigned long long x = ((E *)a)->fp, y = ((E *)b)->fp; return x < y ? 1 : x > y ? -1 : 0; }
int main(int c, char **v) {
  int n = c > 1 ? atoi(v[1]) : 15; static int pids[4096]; int k = proc_listallpids(pids, sizeof pids) ; static E e[4096]; int m = 0;
  for (int i = 0; i < k; i++) { struct rusage_info_v4 ri; if (proc_pid_rusage(pids[i], RUSAGE_INFO_V4, (rusage_info_t *)&ri)) continue;
    e[m].pid = pids[i]; e[m].fp = ri.ri_phys_footprint; proc_name(pids[i], e[m].name, sizeof e[m].name); m++; }
  qsort(e, m, sizeof *e, cmp); unsigned long long tot = 0; for (int i = 0; i < m; i++) tot += e[i].fp;
  for (int i = 0; i < n && i < m; i++) printf("%6d %8.1f MB  %s\n", e[i].pid, e[i].fp / 1048576.0, e[i].name);
  printf("合计 %.0f MB（%d 个进程）\n", tot / 1048576.0, m); }
