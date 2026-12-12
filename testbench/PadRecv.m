// PadRecv — 测试台：在 Mac 上模拟 iPad 接收端（同协议），CPU 合成画布，统计卡顿/帧率，并做无损收敛校验
// 用法: PadRecv <测试虚拟屏 displayID>   收到 SIGUSR1 → 抓一帧真实屏幕与画布逐像素比对
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CoreGraphics/CoreGraphics.h>
#import <IOSurface/IOSurface.h>
#import <Accelerate/Accelerate.h>
#import <compression.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <signal.h>

enum { W = 2732, H = 2048, T = 128, COLS = (W + T - 1) / T, VC = 1384, VG = 4 };
static uint8_t *canvas, *snap;
static pthread_mutex_t cmu = PTHREAD_MUTEX_INITIALIZER;
static int oX, oY, oW, oH; static uint32_t oRegion;
static uint32_t session; static int ctlFd = -1;
static CGDirectDisplayID testDisp;
// 统计
static uint64_t sTileFrames, sVidFrames, sVidBroken, sKeyReq, sVidPkts, sFec;
static double lastUpd, maxGap, sumGap; static uint64_t nGap;

static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec / 1e9; }
static inline uint16_t g16(const uint8_t *p) { return (p[0] << 8) | p[1]; }
static inline uint32_t g32(const uint8_t *p) { return ((uint32_t)p[0] << 24) | (p[1] << 16) | (p[2] << 8) | p[3]; }
static BOOL readAll(int fd, void *b, size_t n) { uint8_t *p = b; while (n) { ssize_t r = recv(fd, p, n, 0); if (r <= 0) return NO; p += r; n -= r; } return YES; }
static void noteUpdate(void) { double t = now(); if (lastUpd && oW) {   /* 只在有运动区域时统计停顿（静止时没东西可更新不算卡）*/ double g = t - lastUpd; if (g > maxGap) maxGap = g; sumGap += g; nGap++; } lastUpd = t; }

#pragma mark - 无损分片（type 8）
static NSMutableArray *q2[2]; static NSCondition *cond;
static void applyFrame(NSData *a, NSData *b) {
    pthread_mutex_lock(&cmu);
    const uint8_t *p = (const uint8_t *)a.bytes + 4; int nm = *p++;
    for (int k = 0; k < nm; k++, p += 6) {   // 竖向平移
        int x = g16(p), w = g16(p + 2), dy = (int16_t)g16(p + 4); size_t rb = (size_t)w * 4;
        if (dy > 0) for (int y = H - 1; y >= dy; y--) memcpy(canvas + ((size_t)y * W + x) * 4, canvas + ((size_t)(y - dy) * W + x) * 4, rb);
        else for (int y = 0; y < H + dy; y++) memcpy(canvas + ((size_t)y * W + x) * 4, canvas + ((size_t)(y - dy) * W + x) * 4, rb);
    }
    int ncp = g16(p); const uint8_t *cp = p + 2;
    if (ncp) {   // 复制矩形：先全部读到快照再写（与 iPad 一致）
        memcpy(snap, canvas, (size_t)W * H * 4);
        for (int k = 0; k < ncp; k++) { const uint8_t *c = cp + k * 12; int x = g16(c), y = g16(c + 2), w = g16(c + 4), h = g16(c + 6), vx = (int16_t)g16(c + 8), vy = (int16_t)g16(c + 10);
            if (x - vx < 0 || y - vy < 0 || x - vx + w > W || y - vy + h > H) continue;
            for (int r = 0; r < h; r++) memcpy(canvas + ((size_t)(y + r) * W + x) * 4, snap + ((size_t)(y - vy + r) * W + x - vx) * 4, (size_t)w * 4); }
    }
    NSData *parts[2] = {a, b};
    for (int k = 0; k < 2; k++) {
        const uint8_t *q = (const uint8_t *)parts[k].bytes + 4, *end = (const uint8_t *)parts[k].bytes + parts[k].length;
        int m = *q++; q += m * 6; int nc = g16(q); q += 2 + nc * 12; int n = g16(q); q += 2;
        uint8_t *buf = malloc(T * T * 4 + 64);
        for (int t = 0; t < n && q + 13 <= end; t++) {
            int x = g16(q), y = g16(q + 2), w = g16(q + 4), h = g16(q + 6), codec = q[8]; uint32_t dl = g32(q + 9); const uint8_t *d = q + 13; q += 13 + dl;
            size_t raw = (size_t)w * h * 4; const uint8_t *px = d;
            if (codec) { if (compression_decode_buffer(buf, raw, d, dl, NULL, codec == 2 ? COMPRESSION_LZFSE : COMPRESSION_LZ4_RAW) != raw) continue; px = buf; }
            for (int r = 0; r < h; r++) memcpy(canvas + ((size_t)(y + r) * W + x) * 4, px + (size_t)r * w * 4, (size_t)w * 4);
        }
        free(buf);
        if (k == 0 && q + 12 <= end) { oX = g16(q); oY = g16(q + 2); oW = g16(q + 4); oH = g16(q + 6); oRegion = g32(q + 8); }
    }
    sTileFrames++; noteUpdate();
    pthread_mutex_unlock(&cmu);
}
static void *applier(void *x) {
    while (1) {
        NSData *a, *b; [cond lock];
        while (1) {
            if ([q2[0] count] && [q2[1] count]) { a = q2[0][0]; b = q2[1][0]; uint32_t fa = g32(a.bytes), fb = g32(b.bytes);
                if (fa == fb) { [q2[0] removeObjectAtIndex:0]; [q2[1] removeObjectAtIndex:0]; break; }
                [q2[fa < fb ? 0 : 1] removeObjectAtIndex:0]; continue; }
            [cond wait];
        }
        [cond unlock];
        applyFrame(a, b);
    }
    return NULL;
}
static void *tcpConn(void *x) {
    int fd = (int)(intptr_t)x; uint8_t h[5], hello[5];
    if (!readAll(fd, h, 5) || h[4] != 9 || !readAll(fd, hello, 5)) { close(fd); return NULL; }
    int slot = hello[0] & 1; uint32_t sess = g32(hello + 1);
    [cond lock]; if (sess != session) { session = sess; [q2[0] removeAllObjects]; [q2[1] removeAllObjects]; } if (slot == 0) ctlFd = fd; [cond unlock];
    fprintf(stderr, "[recv] 连接 slot %d session %u\n", slot, sess);
    while (1) {
        if (!readAll(fd, h, 5)) break; uint32_t len = g32(h) - 1; if (len > (64u << 20)) break;
        NSMutableData *d = [NSMutableData dataWithLength:len]; if (!readAll(fd, d.mutableBytes, len)) break;
        if (h[4] != 8) continue;
        [cond lock]; [q2[slot] addObject:d]; [cond broadcast]; [cond unlock];
    }
    close(fd); return NULL;
}
static void requestKey(uint32_t region) {
    static double last; if (now() - last < 0.1 || ctlFd < 0) return;   /* 关键帧最多每秒要一次：丢帧后继续解码，停下有无损补全兜底 */ last = now(); sKeyReq++;
    uint8_t m[9] = {0, 0, 0, 5, 23, region >> 24, region >> 16, region >> 8, region}; send(ctlFd, m, 9, 0);
}

#pragma mark - 运动层视频（UDP 7128）
typedef struct { uint32_t seq; int nfrag, got; uint8_t *buf, *have, *par, *parHave; uint32_t len; double t0; } VF;
static VF vf[64];
static uint32_t vNext = 1; static BOOL vBroken = YES;
static VTDecompressionSessionRef dec; static CMVideoFormatDescriptionRef decFmt;
static uint32_t curRegion; static int fX, fY, fW, fH, fCW, fCH;
static void vfFree(VF *f) { free(f->buf); free(f->have); free(f->par); free(f->parHave); memset(f, 0, sizeof *f); }
static void colorCheck(uint8_t *img, int fx, int fy, int fw, int fh);
static void decOut(void *r, void *s, OSStatus st, VTDecodeInfoFlags fl, CVImageBufferRef img, CMTime pts, CMTime dur) {
    if (st || !img) { vBroken = YES; return; }
    CVPixelBufferLockBaseAddress(img, kCVPixelBufferLock_ReadOnly);
    vImage_Buffer src = {CVPixelBufferGetBaseAddress(img), (vImagePixelCount)fCH, (vImagePixelCount)fCW, CVPixelBufferGetBytesPerRow(img)};   // 只取有效内容（左上角）
    uint8_t *tmp = malloc((size_t)fW * fH * 4); vImage_Buffer dst = {tmp, (vImagePixelCount)fH, (vImagePixelCount)fW, (size_t)fW * 4};
    if (src.width == (vImagePixelCount)fW && src.height == (vImagePixelCount)fH) vImageCopyBuffer(&src, &dst, 4, kvImageNoFlags);
    else vImageScale_ARGB8888(&src, &dst, NULL, kvImageNoFlags);
    CVPixelBufferUnlockBaseAddress(img, kCVPixelBufferLock_ReadOnly);
    pthread_mutex_lock(&cmu);
    if (curRegion == oRegion && oW) {   // 只写进 TCP 宣布的归属矩形，迟到/过期的有损帧不生效
        int x0 = MAX(fX, oX), y0 = MAX(fY, oY), x1 = MIN(fX + fW, oX + oW), y1 = MIN(fY + fH, oY + oH);
        for (int y = y0; y < y1; y++) memcpy(canvas + ((size_t)y * W + x0) * 4, tmp + ((size_t)(y - fY) * fW + (x0 - fX)) * 4, (size_t)MAX(0, x1 - x0) * 4);
        sVidFrames++; noteUpdate();
        static double lastCC; if (now() - lastCC > 2) { lastCC = now(); uint8_t *c = malloc((size_t)fW * fH * 4); memcpy(c, tmp, (size_t)fW * fH * 4); int a = fX, b = fY, w = fW, h = fH;
            dispatch_async(dispatch_get_global_queue(0, 0), ^{ colorCheck(c, a, b, w, h); }); }
    }
    pthread_mutex_unlock(&cmu);
    free(tmp);
}
static void decodeFrame(const uint8_t *m, uint32_t len) {
    uint32_t region = g32(m); int x = g16(m + 4), y = g16(m + 6), w = g16(m + 8), h = g16(m + 10); BOOL key = m[16]; int nps = m[17];
    const uint8_t *q = m + 18;
    if (key && nps) {
        const uint8_t *ps[8]; size_t pl[8]; for (int k = 0; k < nps && k < 8; k++) { pl[k] = g16(q); ps[k] = q + 2; q += 2 + pl[k]; }
        CMVideoFormatDescriptionRef fd = NULL;
        if (!CMVideoFormatDescriptionCreateFromHEVCParameterSets(NULL, MIN(nps, 8), ps, pl, 4, NULL, &fd)) {
            if (!dec || !decFmt || !CMFormatDescriptionEqual(fd, decFmt)) {
                if (dec) { VTDecompressionSessionInvalidate(dec); CFRelease(dec); dec = NULL; } if (decFmt) CFRelease(decFmt);
                decFmt = fd; NSDictionary *attr = @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)};
                VTDecompressionOutputCallbackRecord cb = {decOut, NULL};
                VTDecompressionSessionCreate(NULL, decFmt, NULL, (__bridge CFDictionaryRef)attr, &cb, &dec);
            } else CFRelease(fd);
        }
        vBroken = NO;
    }
    if (!dec) { requestKey(region); return; }
    if (vBroken) { requestKey(region); return; }   // VideoToolbox 缺参考帧不能硬解：等关键帧（每 12 帧一个，或请求）
    curRegion = region; fX = x; fY = y; fW = w; fH = h; fCW = g16(m + 12); fCH = g16(m + 14);
    size_t dl = len - (q - m); CMBlockBufferRef bb = NULL; CMSampleBufferRef sb = NULL;
    CMBlockBufferCreateWithMemoryBlock(NULL, NULL, dl, NULL, NULL, 0, dl, 0, &bb); CMBlockBufferReplaceDataBytes(q, bb, 0, dl);
    size_t ss = dl; CMSampleBufferCreateReady(NULL, bb, decFmt, 1, 0, NULL, 1, &ss, &sb);
    VTDecompressionSessionDecodeFrame(dec, sb, 0, NULL, NULL); VTDecompressionSessionWaitForAsynchronousFrames(dec);
    CFRelease(sb); CFRelease(bb);
}
static void tryGroup(VF *f, int g) {
    int lo = g * VG, hi = MIN(f->nfrag, lo + VG), miss = -1, nm = 0;
    for (int i = lo; i < hi; i++) if (!f->have[i]) { miss = i; nm++; }
    if (nm != 1 || !f->parHave[g]) return;
    uint8_t r[VC]; memcpy(r, f->par + g * VC, VC);
    for (int i = lo; i < hi; i++) if (i != miss) { int off = i * VC, dl = MIN(VC, (int)f->len - off); if (dl < 0) dl = 0; for (int b = 0; b < dl; b++) r[b] ^= f->buf[off + b]; }
    int off = miss * VC; f->have[miss] = 1; f->got++; sFec++;
    memcpy(f->buf + off, r, MIN(VC, (int)f->len - off));
}
static void *udpLoop(void *x) {
    int s = socket(AF_INET, SOCK_DGRAM, 0), rb = 8 << 20; setsockopt(s, SOL_SOCKET, SO_RCVBUF, &rb, sizeof rb);
    struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons(7128)}; a.sin_addr.s_addr = htonl(INADDR_LOOPBACK); bind(s, (void *)&a, sizeof a);
    uint8_t b[2048];
    while (1) {
        ssize_t r = recv(s, b, sizeof b, 0); if (r < 16) continue; sVidPkts++;
        uint32_t sess = g32(b), seq = g32(b + 4); int idx = g16(b + 8), nfrag = g16(b + 10), kind = b[12];
        if (sess != session) continue;
        if ((int32_t)(seq - vNext) < 0) continue;
        if ((int32_t)(seq - vNext) >= 64) { for (int i = 0; i < 64; i++) vfFree(&vf[i]); vNext = seq; vBroken = YES; }
        VF *f = &vf[seq % 64];
        if (f->seq != seq || !f->buf) { vfFree(f); f->seq = seq; f->nfrag = nfrag; int ng = (nfrag + VG - 1) / VG;
            f->buf = calloc((size_t)nfrag * VC, 1); f->have = calloc(nfrag, 1); f->par = malloc((size_t)ng * VC); f->parHave = calloc(ng, 1); f->t0 = now(); f->len = (uint32_t)nfrag * VC; }
        if (kind == 0 && idx < nfrag && !f->have[idx]) { memcpy(f->buf + idx * VC, b + 16, r - 16); if (idx == nfrag - 1) f->len = idx * VC + (uint32_t)(r - 16); f->have[idx] = 1; f->got++; tryGroup(f, idx / VG); }
        else if (kind == 1 && idx < (nfrag + VG - 1) / VG) { memcpy(f->par + idx * VC, b + 16, MIN(VC, (int)r - 16)); f->parHave[idx] = 1; tryGroup(f, idx); }
        // 交付：按序；前一帧缺而且后面已经有完整帧 → 判丢，进入等关键帧
        while (1) {
            VF *x2 = &vf[vNext % 64];
            if (x2->seq == vNext && x2->buf && x2->got >= x2->nfrag) { decodeFrame(x2->buf, x2->len); vfFree(x2); vNext++; continue; }
            BOOL laterDone = NO; for (uint32_t k = vNext + 1; k < vNext + 64; k++) { VF *y = &vf[k % 64]; if (y->seq == k && y->buf && y->got >= y->nfrag) { laterDone = YES; break; } }
            if (laterDone && (!(x2->seq == vNext && x2->buf) || now() - x2->t0 > 0.03)) { vfFree(x2); vNext++; vBroken = YES; sVidBroken++; continue; }
            break;
        }
    }
    return NULL;
}

#pragma mark - 色差测量：解码画面 vs 真实屏幕（静止部分应几乎一致；整体偏差 = 偏色）
static void colorCheck(uint8_t *img, int fx, int fy, int fw, int fh) {
    __block int done = 0;
    NSDictionary *o = @{(__bridge id)kCGDisplayStreamShowCursor: @NO, (__bridge id)kCGDisplayStreamColorSpace: (__bridge_transfer id)CGColorSpaceCreateWithName(kCGColorSpaceDisplayP3)};
    __block CGDisplayStreamRef st = CGDisplayStreamCreateWithDispatchQueue(testDisp, W, H, 'BGRA', (__bridge CFDictionaryRef)o, dispatch_get_global_queue(0, 0),
      ^(CGDisplayStreamFrameStatus s2, uint64_t t, IOSurfaceRef f, CGDisplayStreamUpdateRef u) {
        if (done || !f) return; done = 1;
        IOSurfaceLock(f, kIOSurfaceLockReadOnly, NULL); const uint8_t *q = IOSurfaceGetBaseAddress(f); size_t bpr = IOSurfaceGetBytesPerRow(f);
        double sd[3] = {0}, ad[3] = {0}; long n = 0, close = 0;
        for (int y = 0; y < fh; y += 2) for (int x = 0; x < fw; x += 2) {
            const uint8_t *a = img + ((size_t)y * fw + x) * 4, *b = q + (size_t)(fy + y) * bpr + (fx + x) * 4;
            int d0 = a[0] - b[0], d1 = a[1] - b[1], d2 = a[2] - b[2];
            if (abs(d0) + abs(d1) + abs(d2) > 60) continue;   // 动的部分（时间差）不算
            sd[0] += d0; sd[1] += d1; sd[2] += d2; ad[0] += abs(d0); ad[1] += abs(d1); ad[2] += abs(d2); n++; close += abs(d0) + abs(d1) + abs(d2) <= 6;
        }
        IOSurfaceUnlock(f, kIOSurfaceLockReadOnly, NULL);
        if (n) fprintf(stderr, "[recv] 色差 %dx%d：平均偏差 B%+.2f G%+.2f R%+.2f，平均绝对差 B%.2f G%.2f R%.2f，%.0f%% 像素差≤6\n", fw, fh,
                       sd[0] / n, sd[1] / n, sd[2] / n, ad[0] / n, ad[1] / n, ad[2] / n, 100.0 * close / n);
        free(img);
        dispatch_async(dispatch_get_global_queue(0, 0), ^{ CGDisplayStreamStop(st); });
      });
    CGDisplayStreamStart(st);
}

#pragma mark - 笔测试：PENTEST=1 时模拟 iPad 发笔进入范围、带倾斜和压力的移动/按下、离开范围
static void ctlSend(uint8_t type, const uint8_t *b, int n) { uint8_t m[64]; uint32_t L = n + 1; m[0] = L >> 24; m[1] = L >> 16; m[2] = L >> 8; m[3] = L; m[4] = type; memcpy(m + 5, b, n); send(ctlFd, m, 5 + n, 0); }
static void penPt(int btn, int x, int y, double pr, double tx, double ty) {
    int p = (int)(pr * 65535); int16_t a = (int16_t)(tx * 32767), c = (int16_t)(ty * 32767);
    uint8_t b[12] = {1, btn, x >> 8, x, y >> 8, y, p >> 8, p, (uint16_t)a >> 8, (uint8_t)a, (uint16_t)c >> 8, (uint8_t)c}; ctlSend(10, b, 12);
}
static void gestSend(int g, int ph, double v) { int32_t x = (int32_t)(v * 10000); uint8_t b[6] = {g, ph, (uint32_t)x >> 24, (uint32_t)x >> 16, (uint32_t)x >> 8, (uint32_t)x}; ctlSend(15, b, 6); usleep(20000); }
static void gestTest(void) {   // GESTTEST=1：光标移到屏幕中间，再发捏合、旋转、双指轻点两下、双指右扫（后退）
    if (!getenv("NOMOVE")) { uint8_t mv[8] = {0, 0, 1366 >> 8, 1366 & 255, 1024 >> 8, 1024 & 255, 0, 0}; ctlSend(10, mv, 8); } usleep(200000);
    gestSend(1, 1, 0); for (int i = 0; i < 5; i++) gestSend(1, 2, 0.04); gestSend(1, 3, 0); usleep(300000);
    gestSend(11, 1, 0); for (int i = 0; i < 3; i++) gestSend(11, 2, 0.1); gestSend(11, 3, 0); usleep(300000);
    gestSend(2, 0, 0); usleep(300000); gestSend(3, 0, 0); usleep(300000);
    fprintf(stderr, "[recv] 手势测试已发送\n");
}
static void penTest(void) {
    uint8_t en[2] = {1, 1}; ctlSend(14, en, 2); usleep(100000);
    for (int i = 0; i < 5; i++) { penPt(0, 600 + i * 20, 1500, 0, 0.5, -0.25); usleep(30000); }
    penPt(1, 700, 1500, 0.3, 0.5, -0.25); usleep(30000);
    for (int i = 0; i < 5; i++) { penPt(1, 700 + i * 10, 1500, 0.3 + i * 0.1, 0.5, -0.25); usleep(30000); }
    penPt(0, 750, 1500, 0, 0.5, -0.25); usleep(100000);
    uint8_t er[2] = {0, 1}; ctlSend(14, er, 2); usleep(50000); uint8_t e3[2] = {1, 3}; ctlSend(14, e3, 2); usleep(50000);
    uint8_t lv[2] = {0, 3}; ctlSend(14, lv, 2);
    fprintf(stderr, "[recv] 笔测试已发送\n");
}

#pragma mark - 无损收敛校验
static void verify(void) {
    __block int done = 0;
    NSDictionary *o = @{(__bridge id)kCGDisplayStreamShowCursor: @NO, (__bridge id)kCGDisplayStreamColorSpace: (__bridge_transfer id)CGColorSpaceCreateWithName(kCGColorSpaceDisplayP3)};
    CGDisplayStreamRef st = CGDisplayStreamCreateWithDispatchQueue(testDisp, W, H, 'BGRA', (__bridge CFDictionaryRef)o, dispatch_get_global_queue(0, 0),
      ^(CGDisplayStreamFrameStatus s, uint64_t t, IOSurfaceRef f, CGDisplayStreamUpdateRef u) {
        if (done || !f) return; done = 1;
        IOSurfaceLock(f, kIOSurfaceLockReadOnly, NULL); const uint8_t *q = IOSurfaceGetBaseAddress(f); size_t bpr = IOSurfaceGetBytesPerRow(f);
        pthread_mutex_lock(&cmu); long bad = 0; int bx0 = W, by0 = H, bx1 = -1, by1 = -1;
        for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) if (memcmp(q + (size_t)y * bpr + x * 4, canvas + ((size_t)y * W + x) * 4, 3)) { bad++; bx0 = MIN(bx0, x); by0 = MIN(by0, y); bx1 = MAX(bx1, x); by1 = MAX(by1, y); }
        pthread_mutex_unlock(&cmu); IOSurfaceUnlock(f, kIOSurfaceLockReadOnly, NULL);
        if (bad) {
            fprintf(stderr, "[recv] 收敛校验：%ld 个像素不一致（范围 %d,%d - %d,%d），归属 %dx%d@%d,%d\n", bad, bx0, by0, bx1, by1, oW, oH, oX, oY);
            fprintf(stderr, "[recv]   不一致的块（列,行:像素数）：");
            for (int ty = 0; ty < (H + T - 1) / T; ty++) for (int tx = 0; tx < COLS; tx++) { long nb = 0;
                for (int y = ty * T; y < MIN(H, ty * T + T); y++) for (int x = tx * T; x < MIN(W, tx * T + T); x++) nb += memcmp(q + (size_t)y * bpr + x * 4, canvas + ((size_t)y * W + x) * 4, 3) != 0;
                if (nb) fprintf(stderr, "%d,%d:%ld ", tx, ty, nb); }
            fprintf(stderr, "\n");
        }
        else fprintf(stderr, "[recv] 收敛校验：与真实屏幕逐像素完全一致 ✓\n");
    });
    CGDisplayStreamStart(st); for (int i = 0; i < 40 && !done; i++) usleep(50000); CGDisplayStreamStop(st); CFRelease(st);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        testDisp = argc > 1 ? atoi(argv[1]) : 0;
        canvas = calloc((size_t)W * H * 4, 1); snap = malloc((size_t)W * H * 4);
        q2[0] = [NSMutableArray new]; q2[1] = [NSMutableArray new]; cond = [NSCondition new];
        pthread_t t; pthread_create(&t, NULL, applier, NULL); pthread_create(&t, NULL, udpLoop, NULL);
        signal(SIGUSR1, SIG_IGN);
        dispatch_source_t sg = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGUSR1, 0, dispatch_get_global_queue(0, 0));
        dispatch_source_set_event_handler(sg, ^{ verify(); }); dispatch_resume(sg);
        if (getenv("GESTTEST")) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_global_queue(0, 0), ^{ gestTest(); });
        if (getenv("PENTEST")) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), dispatch_get_global_queue(0, 0), ^{ penTest(); });
        dispatch_source_t tm = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(0, 0));
        dispatch_source_set_timer(tm, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), NSEC_PER_SEC, 0);
        dispatch_source_set_event_handler(tm, ^{
            pthread_mutex_lock(&cmu);
            fprintf(stderr, "[recv] 无损帧 %llu/s  视频帧 %llu/s  最长停顿 %.0fms  平均间隔 %.1fms  视频包 %llu  纠错补回 %llu  丢帧 %llu  请求关键帧 %llu  归属 %dx%d\n",
                    sTileFrames, sVidFrames, maxGap * 1000, nGap ? sumGap / nGap * 1000 : 0, sVidPkts, sFec, sVidBroken, sKeyReq, oW, oH);
            sTileFrames = sVidFrames = sVidPkts = sFec = sVidBroken = sKeyReq = 0; maxGap = 0; sumGap = 0; nGap = 0;
            pthread_mutex_unlock(&cmu);
        });
        dispatch_resume(tm);
        int s = socket(AF_INET, SOCK_STREAM, 0), one = 1; setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
        struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons(7230)}; a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        if (bind(s, (void *)&a, sizeof a) || listen(s, 4)) { perror("bind"); return 1; }
        fprintf(stderr, "[recv] 就绪，等待测试台 PadHost\n");
        while (1) { int fd = accept(s, NULL, NULL); if (fd < 0) continue; setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
            pthread_create(&t, NULL, tcpConn, (void *)(intptr_t)fd); }
    }
}
