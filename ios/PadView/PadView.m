// PadView — 满分辨率无损 120Hz 随航（iPad 端，越狱安装）
// 接收 Mac 发来的变化块（LZ4 无损），写入 2732×2048 Metal 纹理，CADisplayLink 120Hz 呈现
#import <UIKit/UIKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <compression.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <os/log.h>
#import <stdatomic.h>
#import <os/lock.h>
#import <pthread.h>
#import <dns_sd.h>
#include <ifaddrs.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CoreVideo/CoreVideo.h>
#import <mach/mach.h>
#import <dlfcn.h>
#import <arm_acle.h>
#import <netinet6/in6.h>
#import <CommonCrypto/CommonCrypto.h>
#import <AVFoundation/AVFoundation.h>
#import <MediaPlayer/MediaPlayer.h>

// ── Mac 的声音（无线时）：收到的 PCM 进环形缓冲，先攒约 60ms 再播（流畅优先，网络抖一下不断音）；
//    真的断音了就把缓冲加 20ms（最多 250ms），15 秒没断过再慢慢减回去（最少 50ms）
#define PR_FRAMES 96000
static int16_t gPR[PR_FRAMES * 2];
static _Atomic uint64_t gPrW, gPrR;
static volatile double gPrLastPkt, gPrLastUnder;
static volatile uint32_t gPrTarget; static volatile int gPrBuffering = 1;
static volatile float gPrGain = 1;   // Mac 静音时为 0

// ── 密码键盘：Mac 锁屏时用 iPad 系统键盘输入密码。按键用两端共享的 32 字节密钥加密（AES‑256‑CTR + HMAC‑SHA256），
//    格式 [8 字节递增计数][密文][16 字节校验]；密钥文件 /var/jb/etc/padview.keypad（Mac 端 padlink/host/keypad.key）
static void kpDerive(const uint8_t *psk, const char *label, uint8_t out[32]) { CCHmac(kCCHmacAlgSHA256, psk, 32, label, strlen(label), out); }
static void kpCrypt(const uint8_t *psk, const uint8_t ctr[8], const uint8_t *in, uint8_t *out, size_t n) {
    uint8_t k[32], iv[16] = {0}; kpDerive(psk, "ipadbook-keypad-enc", k); memcpy(iv, ctr, 8);
    CCCryptorRef r; size_t mv;
    if (CCCryptorCreateWithMode(kCCEncrypt, kCCModeCTR, kCCAlgorithmAES, ccNoPadding, iv, k, 32, NULL, 0, 0, kCCModeOptionCTR_BE, &r) == kCCSuccess) { CCCryptorUpdate(r, in, n, out, n, &mv); CCCryptorRelease(r); }
    memset(k, 0, sizeof k); }
static void kpTag(const uint8_t *psk, const uint8_t *msg, size_t n, uint8_t out[32]) { uint8_t k[32]; kpDerive(psk, "ipadbook-keypad-mac", k); CCHmac(kCCHmacAlgSHA256, k, 32, msg, n, out); memset(k, 0, sizeof k); }

/// 密码输入框：永远保持空（字符一敲就加密发走），删除键在空框里也要能发出去
@interface KPField : UITextField
@property (copy) void (^onDelete)(void);
@end
@implementation KPField
- (void)deleteBackward { if (self.onDelete) self.onDelete(); }
@end

enum { W = 2732, H = 2048, T = 128, COLS = (W + T - 1) / T, ROWS = (H + T - 1) / T, NT = COLS * ROWS };
static os_log_t L;
// 实验开关：/var/jb/etc/padview.conf，每行 key=value（hud=0/1 opaque=0/1 drawables=2/3 presentnow=0/1）
static int CONF(const char *key, int def) {
    static NSDictionary *d;
    if (!d) {
        NSMutableDictionary *m = [NSMutableDictionary new];
        NSString *t = [NSString stringWithContentsOfFile:@"/var/jb/etc/padview.conf" encoding:NSUTF8StringEncoding error:nil];
        for (NSString *line in [t componentsSeparatedByString:@"\n"]) {
            NSArray *kv = [line componentsSeparatedByString:@"="];
            if (kv.count == 2) m[[kv[0] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]] = @([kv[1] intValue]);
        }
        d = m;
    }
    NSNumber *v = d[@(key)]; return v ? v.intValue : def;
}
static BOOL readAll(int fd, void *buf, size_t n);
static uint64_t frameHash(const uint8_t *buf, size_t bpr, int w, int h);

#pragma mark - 无线 UDP 接收（重组 + XOR 纠错 + 按序交付 + ACK/NACK）
enum { UC = 1380, UG = 4, UMAX = 64 };
typedef struct { uint32_t seq; uint32_t len; int nfrag, slot, got, done, maxIdx; uint8_t *buf, *have, *par, *parHave; double t0, lastNack, lastPkt; } UMsg;
static UMsg gU[UMAX];
// —— 运动层视频（UDP 7128）——
enum { VCH = 1384, VGP = 4 };
typedef struct { uint32_t seq; int nfrag, got; uint8_t *buf, *have, *par, *parHave; uint32_t len; double t0; uint32_t ts; } VFrag;   // ts = Mac 编码完成时刻（毫秒，低 24 位）
static VFrag gVF[64]; static uint32_t gVNext = 1, gVSess; static BOOL gVBroken = YES;
static VTDecompressionSessionRef gDec; static CMVideoFormatDescriptionRef gDecFmt; static CVMetalTextureCacheRef gTexCache;
static volatile int gOX, gOY, gOW, gOH; static volatile uint32_t gORegion; static volatile double gMotionSince;   // TCP 宣布的归属矩形：HEVC 像素只写在这里面
static uint64_t gVidFrames, gVidLost, gVidPkts2, gVDone, gVDecIn, gVKeyWait, gVDecErr, gVSkip; static int gVDecErrSt;   // 视频层各环节计数（排查用）
// ── 统一播放时钟（无线，流畅优先）：画面和声音都按「Mac 时间戳 + 固定延迟 D」播放。
//    D = 最近 3 秒网络抖动的 95 分位 + 12ms（30–150ms），升得快降得慢；Wi‑Fi 抖动被 D 吸收，帧间隔均匀，声画用同一个 D 自然对齐
typedef struct { int32_t mins[10]; int64_t minSec[10]; int16_t rec[256]; uint32_t recN; double lastT; } Jit;
static Jit gVJ, gAJ;
static volatile double gPlayD = 0.05, gPrExtra;   // 声音额外缓冲：真的断音时临时加，稳定后慢慢退
static uint32_t gPrUnderN, gVStall, gVLost2; static double gVLastShow; static uint16_t gVInt[64]; static uint32_t gVIntN;
static int32_t tsRel(uint32_t ts24, double nowS) {
    uint32_t nowMs = (uint32_t)(uint64_t)(nowS * 1000) & 0xFFFFFF; int32_t d = (int32_t)((nowMs - ts24) & 0xFFFFFF); if (d & 0x800000) d -= 0x1000000; return d; }
static int32_t jitAdd(Jit *j, int32_t rel, double nowS) {   // 返回这一包比「最快那包」晚了多少毫秒
    int64_t sec = (int64_t)nowS; int k = (int)(sec % 10);
    if (j->minSec[k] != sec) { j->minSec[k] = sec; j->mins[k] = rel; } else if (rel < j->mins[k]) j->mins[k] = rel;
    int32_t base = INT32_MAX; for (int i = 0; i < 10; i++) if (sec - j->minSec[i] < 10 && j->mins[i] < base) base = j->mins[i];
    int32_t jit = rel - base; if (jit < 0) jit = 0; j->rec[j->recN++ & 255] = (int16_t)MIN(jit, 32000); j->lastT = nowS; return jit; }
static int cmpI16(const void *a, const void *b) { return *(const int16_t *)a - *(const int16_t *)b; }
static int jitP95(Jit *j, double nowS) {
    if (!j->recN || nowS - j->lastT > 3) return -1;
    int n = (int)MIN(j->recN, 256u); int16_t v[256]; memcpy(v, j->rec, n * 2); qsort(v, n, 2, cmpI16); return v[n * 95 / 100]; }

static void vfFree(VFrag *f) { free(f->buf); free(f->have); free(f->par); free(f->parHave); memset(f, 0, sizeof *f); }
static double gUNackAt[UMAX];   // 每个序号上次请求重传的时间（限频，防止重传风暴）
static uint64_t gUFec, gUNackSent, gUPkts;
static pthread_mutex_t gUMu = PTHREAD_MUTEX_INITIALIZER;
static uint32_t gUNext = 1, gUHigh = 0, gUSess = 0;
static int gUfd = -1; static struct sockaddr_storage gUPeer; static socklen_t gUPeerLen;
static void uFree(UMsg *m) { free(m->buf); free(m->have); free(m->par); free(m->parHave); memset(m, 0, sizeof *m); }
static void uSendCtl(uint8_t kind, const uint8_t *extra, int n, int len) {
    if (gUfd < 0 || !gUPeerLen) return;
    uint8_t b[1500]; uint8_t *p = b; uint32_t a = gUNext - 1;
    *p++ = gUSess >> 24; *p++ = gUSess >> 16; *p++ = gUSess >> 8; *p++ = gUSess; *p++ = kind;
    *p++ = a >> 24; *p++ = a >> 16; *p++ = a >> 8; *p++ = a; *p++ = n >> 8; *p++ = n;
    if (len) memcpy(p, extra, len); p += len;
    sendto(gUfd, b, p - b, 0, (void *)&gUPeer, gUPeerLen);
}
static void uTryGroup(UMsg *m, int g) {   // 组内只缺 1 片且有校验片 → 补回
    int lo = g * UG, hi = MIN(m->nfrag, lo + UG), miss = -1, nm = 0;
    for (int i = lo; i < hi; i++) if (!m->have[i]) { miss = i; nm++; }
    if (nm != 1 || !m->parHave[g]) return;
    uint8_t rec[UC]; memcpy(rec, m->par + g * UC, UC);
    for (int i = lo; i < hi; i++) if (i != miss) { int off = i * UC, dl = MIN(UC, (int)m->len - off); for (int b = 0; b < dl; b++) rec[b] ^= m->buf[off + b]; }
    int off = miss * UC, dl = MIN(UC, (int)m->len - off); memcpy(m->buf + off, rec, dl);
    m->have[miss] = 1; m->got++; gUFec++;
}


@interface MetalView : UIView
@end
@implementation MetalView
+ (Class)layerClass { return CAMetalLayer.class; }
@end

@interface VC : UIViewController <UIPointerInteractionDelegate, UITextFieldDelegate>
@end

@implementation VC {
    id<MTLDevice> _dev;
    id<MTLCommandQueue> _q;
    id<MTLTexture> _canvas;
    CAMetalLayer *_ml;
    AVAudioEngine *_aEng; MPVolumeView *_volView; uint32_t _aRate; double _aOutLat;
    NSMutableArray *_avQ; NSCondition *_avCond; double _avDelay, _avLastDue; BOOL _avOn;   // 影音同步
    volatile uint32_t _aWantRate; NSTimer *_aIdle;   // Mac 的声音
    UIButton *_kbBtn; KPField *_kpField; NSData *_kpKey; uint64_t _kpCtr; BOOL _macLocked;   // 密码键盘
    CADisplayLink *_link; atomic_int _rticks;
    UILabel *_hud;
    NSMutableArray *_parts; NSCondition *_cond; NSMutableArray *_q2[2]; uint64_t _moves;
    uint32_t _session, _gen; volatile int _ctlFd; dispatch_queue_t _sendQ;
    CGPoint _panLast; CGPoint _scrollLast; CGPoint _vel; int _momentum;
    UIPinchGestureRecognizer *_pin2; UIRotationGestureRecognizer *_rot2; UIPanGestureRecognizer *_pan2;
    BOOL _pinching, _scrollSuppressed, _fired3, _fired4; CGFloat _lastScale, _lastRot, _spread0, _spread3; int _panMaxTouches;   // 多指手势状态
    BOOL _penDown, _penProx, _eraser; double _penUpT; int _penGen;   // Pencil：是否贴着屏幕 / 是否已告诉 Mac "笔在范围内" / 橡皮擦模式 / 抬笔时间
    atomic_int _dirty;
    os_unfair_lock _lock; id<MTLCommandBuffer> _lastCB; id<MTLTexture> _show;
    double _latSum, _latMax; int _latN; volatile double _showRecv;
    double _stA, _stB, _stC; int _stN; volatile double _showCopied;   // 分段：收到→写完画布，写完→复制完成，复制完成→上屏
    volatile BOOL _appActive; volatile int _tapFd; atomic_int _inflight;
    BOOL _fbOnly; id<MTLRenderPipelineState> _pso;
    volatile uint32_t _vFrame; volatile uint64_t _vHash; id<MTLBuffer> _readback; int _vOK, _vBad;
    id<MTLTexture> _tmp, _stage[2]; id<MTLCommandBuffer> _stageCB[2]; uint64_t _stageIdx;
    id<MTLRenderPipelineState> _vidPSO;
    uint64_t _cursorPresents; volatile double _curRecv; double _curLatSum; int _curLatN;
    id<MTLTexture> _curTex; int _curHX, _curHY; volatile int _curX, _curY; atomic_int _curDirty; id<MTLRenderPipelineState> _curPSO;
    id<MTLTexture> _shows[3]; BOOL _paced; atomic_uint _seqDone, _seqShown; double _recvAt[3];   // 节拍模式：两格队列，每次刷新只显示一帧
    atomic_uint _conns;
    uint64_t _frames, _ticks, _presents, _bytes; CFAbsoluteTime _t0;
}

- (void)loadView { self.view = [MetalView new]; self.view.backgroundColor = UIColor.blackColor; }
- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures { return UIRectEdgeAll; }

- (void)viewDidLoad {
    [super viewDidLoad];
    _dev = MTLCreateSystemDefaultDevice();
    _q = [_dev newCommandQueue];
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO];
    td.storageMode = MTLStorageModePrivate; td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;   // 画布只由 GPU 读写；运动层解码画面渲染进来
    _lock = OS_UNFAIR_LOCK_INIT;
    _canvas = [_dev newTextureWithDescriptor:td];
    MTLTextureDescriptor *pd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO];
    pd.storageMode = MTLStorageModePrivate; pd.usage = MTLTextureUsageShaderRead;
    _show = [_dev newTextureWithDescriptor:pd];
    _paced = CONF("paced", 0); _shows[0] = _show;
    if (_paced) { _shows[1] = [_dev newTextureWithDescriptor:pd]; _shows[2] = [_dev newTextureWithDescriptor:pd]; }   // 只有节拍模式才需要（省 44MB，减少被系统回收的风险）   // 呈现用：只由 GPU 写/读，和 CPU 写块完全隔开
    _ml = (CAMetalLayer *)self.view.layer;
    _ml.device = _dev; _ml.pixelFormat = MTLPixelFormatBGRA8Unorm;
    _fbOnly = CONF("fbonly", 0); _ml.framebufferOnly = _fbOnly;
    // 私有属性实验（越狱可用）：低延迟 / 独占 / 显示同步
    for (NSString *k in @[@"lowLatency", @"exclusiveMode", @"displaySyncEnabled", @"serverSyncEnabled"]) {
        int def = [k isEqual:@"lowLatency"] || [k isEqual:@"exclusiveMode"] ? 1 : -1;   // 实测：两者开启 → 上屏延迟 20ms→11ms
        int v = CONF(k.lowercaseString.UTF8String, def);
        if (v >= 0 && [_ml respondsToSelector:NSSelectorFromString(k)]) { [_ml setValue:@(v) forKey:k]; os_log(L, "CAMetalLayer.%{public}@ = %d", k, v); }
    }
    if (_fbOnly) {   // 用着色器画满屏三角形代替 blit，drawable 可保持 framebufferOnly（便于系统直出）
        NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\n"
            "struct V { float4 p [[position]]; };\n"
            "vertex V vs(uint i [[vertex_id]]) { float2 q = float2((i << 1) & 2, i & 2); V o; o.p = float4(q * 2.0 - 1.0, 0, 1); return o; }\n"
            "fragment half4 fs(V in [[stage_in]], texture2d<half> t [[texture(0)]]) { return t.read(uint2(in.p.xy)); }\n";
        NSError *err; id<MTLLibrary> lib = [_dev newLibraryWithSource:src options:nil error:&err];
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [lib newFunctionWithName:@"vs"]; pd.fragmentFunction = [lib newFunctionWithName:@"fs"];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        _pso = [_dev newRenderPipelineStateWithDescriptor:pd error:&err];
        if (!_pso) os_log(L, "pipeline failed %{public}@", err);
    }
    _ml.drawableSize = CGSizeMake(W, H); _ml.maximumDrawableCount = CONF("drawables", 2);   // 配合 lowLatency 双缓冲可稳 120（实测）
    _ml.opaque = CONF("opaque", 1);
    // 取屏幕缓冲最多等 4ms：拿不到就跳过这一帧（不用计数器，不会卡死；也不会长时间阻塞渲染线程）
    if ([_ml respondsToSelector:NSSelectorFromString(@"drawableTimeoutSeconds")]) [_ml setValue:@(0.004) forKey:@"drawableTimeoutSeconds"];
    _curX = -1; _curY = -1;
    {   // 本地光标：带预乘 alpha 混合的小方块
        NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\n"
            "struct V { float4 p [[position]]; float2 uv; };\n"
            "vertex V cvs(uint i [[vertex_id]], constant float4 &r [[buffer(0)]]) { float2 u = float2(i & 1, i >> 1); V o; o.uv = u; o.p = float4(mix(r.xy, r.zw, u), 0, 1); return o; }\n"
            "fragment half4 cfs(V in [[stage_in]], texture2d<half> t [[texture(0)]]) { constexpr sampler s(filter::linear); return t.sample(s, in.uv); }\n";
        NSError *err; id<MTLLibrary> lib = [_dev newLibraryWithSource:src options:nil error:&err];
        MTLRenderPipelineDescriptor *cd = [MTLRenderPipelineDescriptor new];
        cd.vertexFunction = [lib newFunctionWithName:@"cvs"]; cd.fragmentFunction = [lib newFunctionWithName:@"cfs"];
        MTLRenderPipelineColorAttachmentDescriptor *ca = cd.colorAttachments[0];
        ca.pixelFormat = MTLPixelFormatBGRA8Unorm; ca.blendingEnabled = YES;
        ca.sourceRGBBlendFactor = ca.sourceAlphaBlendFactor = MTLBlendFactorOne;
        ca.destinationRGBBlendFactor = ca.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        _curPSO = [_dev newRenderPipelineStateWithDescriptor:cd error:&err];
        // 运动层：解码画面（BGRA）按比例缩放画进画布的区域
        NSString *vsrc = @"#include <metal_stdlib>\nusing namespace metal;\n"
            "struct V { float4 p [[position]]; float2 uv; };\n"
            "vertex V vvs(uint i [[vertex_id]]) { float2 u = float2(i & 1, i >> 1); V o; o.uv = u; o.p = float4(u.x * 2 - 1, 1 - u.y * 2, 0, 1); return o; }\n"
            "fragment half4 vfs(V in [[stage_in]], texture2d<half> t [[texture(0)]], constant float2 &sc [[buffer(0)]]) { constexpr sampler s(filter::linear); return half4(t.sample(s, in.uv * sc).rgb, 1); }\n";
        id<MTLLibrary> vlib = [_dev newLibraryWithSource:vsrc options:nil error:&err];
        MTLRenderPipelineDescriptor *vd = [MTLRenderPipelineDescriptor new];
        vd.vertexFunction = [vlib newFunctionWithName:@"vvs"]; vd.fragmentFunction = [vlib newFunctionWithName:@"vfs"];
        vd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        _vidPSO = [_dev newRenderPipelineStateWithDescriptor:vd error:&err];
        if (!_vidPSO) os_log(L, "video pipeline failed %{public}@", err);
        CVMetalTextureCacheCreate(NULL, NULL, _dev, NULL, &gTexCache);
        if (!_curPSO) os_log(L, "cursor pipeline failed %{public}@", err);
    }
    _ml.contentsScale = UIScreen.mainScreen.nativeScale;
    if (CONF("colorspace", 1)) { CGColorSpaceRef p3 = CGColorSpaceCreateWithName(kCGColorSpaceDisplayP3); _ml.colorspace = p3; CGColorSpaceRelease(p3); }   // 像素按 Display P3 解释

    _hud = [[UILabel alloc] initWithFrame:CGRectMake(12, 12, 600, 22)];
    _hud.font = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightMedium];
    _hud.textColor = UIColor.greenColor; _hud.text = @"PadView 满分辨率模式 · 等待 Mac…";
    [self.view addSubview:_hud];
    _hud.hidden = !CONF("hud", 1);
    UITapGestureRecognizer *t = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(toggleHUD)];
    t.numberOfTouchesRequired = 3; t.allowedTouchTypes = @[@(UITouchTypeDirect)]; [self.view addGestureRecognizer:t];

    // 主线程：统计/HUD/惯性滚动；上屏放到专用渲染线程（主线程绝不等屏幕缓冲，避免回前台时死锁）
    _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
    _link.preferredFrameRateRange = CAFrameRateRangeMake(120, 120, 120);
    [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    NSThread *rt = [[NSThread alloc] initWithBlock:^{
        CADisplayLink *rl = [CADisplayLink displayLinkWithTarget:self selector:@selector(renderTick:)];
        rl.preferredFrameRateRange = CAFrameRateRangeMake(120, 120, 120);
        [rl addToRunLoop:NSRunLoop.currentRunLoop forMode:NSRunLoopCommonModes];
        [NSRunLoop.currentRunLoop run];
    }];
    rt.qualityOfService = NSQualityOfServiceUserInteractive; rt.name = @"render"; [rt start];
    _t0 = CFAbsoluteTimeGetCurrent();
    [NSThread detachNewThreadWithBlock:^{ [self serve]; }];
    [self setupInput];
    _tapFd = -1; _appActive = YES;
    // 只有真正退到后台才停止上屏。系统有时会把还显示在屏幕上的 PadView 临时标成"非活跃"
    // （例如拔掉 USB 线时的 keyboardSuppression），这时必须照常刷新，否则画面会冻住直到重新激活
    void (^fg)(NSNotification *) = ^(NSNotification *n) { atomic_store(&self->_inflight, 0); atomic_store(&self->_dirty, 1); self->_appActive = YES; uint8_t a = 1; [self send:30 bytes:&a len:1]; os_log(L, "app %{public}@", n.name); };
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:fg];
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:nil usingBlock:fg];
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil usingBlock:^(NSNotification *n) { self->_appActive = NO; uint8_t a = 0; [self send:30 bytes:&a len:1]; [self audioStop]; os_log(L, "app entered background"); }];
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:nil usingBlock:^(NSNotification *n) { os_log(L, "app resign active (keep rendering while visible)"); }];
    // 诊断：记录被结束/场景断开（"突然退回 iPad 桌面"时能看出是谁、为什么）
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationWillTerminateNotification object:nil queue:nil usingBlock:^(NSNotification *n) { os_log_fault(L, "EXITDIAG app will terminate"); }];
    [NSNotificationCenter.defaultCenter addObserverForName:UISceneDidDisconnectNotification object:nil queue:nil usingBlock:^(NSNotification *n) { os_log_fault(L, "EXITDIAG scene disconnected"); }];
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidReceiveMemoryWarningNotification object:nil queue:nil usingBlock:^(NSNotification *n) { os_log_fault(L, "EXITDIAG memory warning"); }];
    [NSThread detachNewThreadWithBlock:^{ [self keytapLoop]; }];
}

/// 在前台就连着 padctl（127.0.0.1:7123）：Mac 据此判断"iPad 正在显示 Mac" → 键盘触控板留给 Mac、启动 PadHost。
/// padctl 发来 "home" → 自己退到后台（iPad 模式）
- (void)keytapLoop {
    while (1) { @autoreleasepool {   // 每轮用完的临时对象立即释放（之前不释放：每帧的数据和 GPU 命令一直堆着，几分钟涨到 1GB+，被系统结束）
        BOOL want = _appActive;
        if (want && _tapFd < 0) {
            int fd = socket(AF_INET, SOCK_STREAM, 0);
            struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons(7123), .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
            if (connect(fd, (void *)&a, sizeof a) == 0) {
                _tapFd = fd; os_log(L, "padctl attached (front)");
                [NSThread detachNewThreadWithBlock:^{
                    char b[64];
                    ssize_t r;
                    while ((r = recv(fd, b, sizeof b - 1, 0)) > 0) {
                        b[r] = 0;
                        if (strstr(b, "home")) dispatch_async(dispatch_get_main_queue(), ^{
                            os_log_fault(L, "EXITDIAG padctl: home → suspend");
                            [UIApplication.sharedApplication performSelector:NSSelectorFromString(@"suspend")];
                        });
                    }
                    if (self->_tapFd == fd) self->_tapFd = -1;
                }];
            } else close(fd);
        } else if (!want && _tapFd >= 0) {
            int fd = _tapFd; _tapFd = -1; shutdown(fd, SHUT_RDWR); close(fd);
            os_log(L, "padctl released (background)");
        }
        usleep(50000);
    } }
}

- (void)viewDidLayoutSubviews { [super viewDidLayoutSubviews]; _hud.frame = CGRectMake(12, 12, 600, 22); }
- (void)toggleHUD { _hud.hidden = !_hud.hidden; }

- (void)tick:(CADisplayLink *)l {
    _ticks++;
    [self momentumTick];
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - _t0 >= 1) {
        double dt = now - _t0;
        if (atomic_load(&_conns))
            _hud.text = [NSString stringWithFormat:@"%d×%d 无损 P3 · 画面 %.0f fps · 屏幕 %.0f Hz · %.0f MB/s · 收到→上屏 %.1f ms",
                         W, H, _presents / dt, atomic_load(&_rticks) / dt, _bytes / dt / 1e6, _latN ? _latSum / _latN * 1000 : 0];
        os_log(L, "frames %.0f/s, present %.0f fps, display %.0f Hz, %.0f MB/s, moves %.0f/s, recv->onscreen %.1f ms (max %.1f)", _frames / dt, _presents / dt, atomic_load(&_rticks) / dt, _bytes / dt / 1e6, _moves / dt,
               _latN ? _latSum / _latN * 1000 : 0, _latMax * 1000);
        if (_stN) os_log(L, "stages: recv->applied %.1f ms, applied->copied %.1f ms, copied->onscreen %.1f ms", _stA / _stN * 1000, _stB / _stN * 1000, _latN ? _stC / _latN * 1000 : 0);
        _stA = _stB = _stC = 0; _stN = 0;
        if (gUPkts) { pthread_mutex_lock(&gUMu); UMsg *nx = &gU[gUNext % UMAX]; int nxs = nx->seq == gUNext && nx->buf, got = nxs ? nx->got : 0, nf = nxs ? nx->nfrag : 0; uint32_t nn = gUNext, hh = gUHigh; pthread_mutex_unlock(&gUMu);
            os_log(L, "udp pkts %.0f/s, fec-recovered %llu, nack-sent %llu, waiting seq %u (%d/%d frags) high %u", gUPkts / dt, gUFec, gUNackSent, nn, got, nf, hh); gUPkts = 0; gUFec = 0; gUNackSent = 0; }
        { double nowM = CACurrentMediaTime(); int pv = jitP95(&gVJ, nowM), pa = jitP95(&gAJ, nowM), p = MAX(pv, pa);
          if (p >= 0) { double want = MIN(0.15, MAX(0.03, (p + 12) / 1000.0)); gPlayD = want > gPlayD ? want : MAX(want, gPlayD - 0.003); }   // 升得快、降得慢
          if (gPrExtra > 0 && nowM - gPrLastUnder > 10) gPrExtra = MAX(0, gPrExtra - 0.005);
          if (_aRate) gPrTarget = (uint32_t)(_aRate * (gPlayD + gPrExtra));
          static int tk; if (++tk % 2 == 0) {   // [u16 卡顿次数][u16 抖动95分位ms][u16 丢帧][u16 断音][u16 D ms][u16 帧间隔95分位ms][u16 显示帧数/2s]
              int n = (int)MIN(gVIntN, 64u); uint16_t iv[64]; memcpy(iv, gVInt, n * 2); int ip = 0;
              if (n) { for (int i = 1; i < n; i++) for (int j = i; j > 0 && iv[j - 1] > iv[j]; j--) { uint16_t t2 = iv[j]; iv[j] = iv[j - 1]; iv[j - 1] = t2; } ip = iv[n * 95 / 100]; }
              uint16_t st[7] = {(uint16_t)gVStall, (uint16_t)MAX(p, 0), (uint16_t)gVLost2, (uint16_t)gPrUnderN, (uint16_t)((gPlayD + gPrExtra) * 1000), (uint16_t)ip, (uint16_t)MIN(gVIntN, 65535u)};
              [self send:32 bytes:(const uint8_t *)st len:sizeof st]; gVStall = gVLost2 = gPrUnderN = 0; gVIntN = 0; } }
        if (gVidPkts2) os_log(L, "video stages: complete %llu, decode-in %llu, wait-key %llu, dec-err %llu (st %d), draw-skip %llu, playD %.0fms", gVDone, gVDecIn, gVKeyWait, gVDecErr, gVDecErrSt, gVSkip, gPlayD * 1000);
        gVDone = gVDecIn = gVKeyWait = gVDecErr = gVSkip = 0;
        os_log(L, "motion layer: video %.0f fps, lost %llu, pkts %.0f/s, owned %dx%d", gVidFrames / dt, gVidLost, gVidPkts2 / dt, gOW, gOH); gVidFrames = 0; gVidLost = 0; gVidPkts2 = 0;
        os_log(L, "cursor-only presents %.0f/s, cursor recv->onscreen %.1f ms", _cursorPresents / dt, _curLatN ? _curLatSum / _curLatN * 1000 : 0); _cursorPresents = 0; _curLatSum = 0; _curLatN = 0;
        _frames = _ticks = _presents = _bytes = _moves = 0; atomic_store(&_rticks, 0); _latSum = 0; _latN = 0; _latMax = 0; _t0 = now;
    }
}

- (void)presentTex:(id<MTLTexture>)src recv:(double)t0 drawable:(id<CAMetalDrawable>)d {
    id<MTLCommandBuffer> cb = [_q commandBuffer];
    if (_fbOnly && _pso) {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = d.texture; rp.colorAttachments[0].loadAction = MTLLoadActionDontCare; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
        [re setRenderPipelineState:_pso]; [re setFragmentTexture:src atIndex:0];
        [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [re endEncoding];
    } else {
        id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
        [b copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, H, 1)
                 toTexture:d.texture destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [b endEncoding];
    }
    int cx = _curX, cy = _curY; id<MTLTexture> ct = _curTex;
    if (ct && _curPSO && cx >= 0) {   // 本地光标叠加
        float x0 = (cx - _curHX) / (float)W * 2 - 1, y0 = 1 - (cy - _curHY) / (float)H * 2;
        float x1 = x0 + ct.width / (float)W * 2, y1 = y0 - ct.height / (float)H * 2;
        float r[4] = {x0, y0, x1, y1};
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = d.texture; rp.colorAttachments[0].loadAction = MTLLoadActionLoad; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
        [re setRenderPipelineState:_curPSO]; [re setVertexBytes:r length:sizeof r atIndex:0]; [re setFragmentTexture:ct atIndex:0];
        [re drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4]; [re endEncoding];
    }
    __weak VC *ws = self;
    double cr = _curRecv; _curRecv = 0;
    if (cr > 0) [d addPresentedHandler:^(id<MTLDrawable> x) { VC *ss = ws; double l = x.presentedTime - cr;
        if (ss && x.presentedTime > 0 && l > 0 && l < 1) dispatch_async(dispatch_get_main_queue(), ^{ ss->_curLatSum += l; ss->_curLatN++; }); }];
    [d addPresentedHandler:^(id<MTLDrawable> x) {
        double lat = x.presentedTime - t0; VC *ss = ws;
        if (ss && t0 > 0 && x.presentedTime > 0 && lat > 0 && lat < 1) dispatch_async(dispatch_get_main_queue(), ^{ ss->_latSum += lat; ss->_latN++; if (lat > ss->_latMax) ss->_latMax = lat; });
    }];
    [cb presentDrawable:d];
    [cb commit];
    if (t0 > 0) _presents++; else _cursorPresents++;
}

- (void)renderTick:(CADisplayLink *)l { @autoreleasepool { [self renderTickBody:l]; } }   // 渲染线程每秒 120 次：每帧的 GPU 对象当帧释放
- (void)renderTickBody:(CADisplayLink *)l {
    atomic_fetch_add(&_rticks, 1);   // 屏幕实际刷新次数（统计里的 "display Hz"）
    if (!_appActive) return;
    id<MTLTexture> src = _show; double recv0 = _showRecv;
    if (_paced) {   // 每次刷新只推进一帧：落后两帧以上才跳到最新的前一帧
        uint32_t done = atomic_load(&_seqDone), shown = atomic_load(&_seqShown);
        if (done == shown) {   // 没有新帧但光标动了：重画当前帧
            if (atomic_exchange(&_curDirty, 0) && shown) { id<CAMetalDrawable> d1 = [_ml nextDrawable]; if (d1) [self presentTex:_shows[shown % 3] recv:0 drawable:d1]; else atomic_store(&_curDirty, 1); }
            return;
        }
        uint32_t next = done - shown >= 3 ? done - 1 : shown + 1;   // 三格队列：允许积压 1 帧不丢；落后 3 帧才跳
        id<CAMetalDrawable> d0 = [_ml nextDrawable]; if (!d0) return;
        atomic_store(&_seqShown, next); src = _shows[next % 3]; recv0 = _recvAt[next % 3];
        [self presentTex:src recv:recv0 drawable:d0];
        return;
    }
    BOOL cur = atomic_exchange(&_curDirty, 0), fr = atomic_exchange(&_dirty, 0);
    if (fr || cur) {
        id<CAMetalDrawable> d = [_ml nextDrawable];
        if (d) [self presentTex:_show recv:(fr ? _showRecv : 0) drawable:d];   // 只有光标动：不计入画面帧统计
        else { if (fr) atomic_store(&_dirty, 1); if (cur) atomic_store(&_curDirty, 1); }
    }
}

static BOOL readAll(int fd, void *buf, size_t n) {
    uint8_t *p = buf;
    while (n) { ssize_t r = recv(fd, p, n, 0); if (r <= 0) return NO; p += r; n -= r; }
    return YES;
}
static inline uint16_t g16(const uint8_t *p) { return (p[0] << 8) | p[1]; }
static inline uint32_t g32(const uint8_t *p) { return ((uint32_t)p[0] << 24) | (p[1] << 16) | (p[2] << 8) | p[3]; }

// —— 帧分片：每条连接每帧一份，两份到齐后按帧序应用 ——
typedef struct { uint32_t frame; NSData *data; } Part;

- (void)serve {
    _parts = [NSMutableArray new]; _cond = [NSCondition new]; _q2[0] = [NSMutableArray new]; _q2[1] = [NSMutableArray new];
    _ctlFd = -1; _sendQ = dispatch_queue_create("send", DISPATCH_QUEUE_SERIAL);
    [NSThread detachNewThreadWithBlock:^{ [self applier]; }];
    [NSThread detachNewThreadWithBlock:^{ [self udpServe]; }];
    [NSThread detachNewThreadWithBlock:^{ [self videoServe]; }];
    // IPv4+IPv6 双栈；SO_RECV_ANYIF 让 AWDL（awdl0，苹果点对点 Wi‑Fi）上的连接也能进来
    int s = socket(AF_INET6, SOCK_STREAM, 0), one = 1, zero = 0;
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    setsockopt(s, IPPROTO_IPV6, IPV6_V6ONLY, &zero, sizeof zero);
    setsockopt(s, SOL_SOCKET, 0x1104 /* SO_RECV_ANYIF */, &one, sizeof one); setsockopt(s, SOL_SOCKET, 0x1113 /* SO_AWDL_UNRESTRICTED：允许走 AWDL（需 awdl.restricted 授权）*/, &one, sizeof one);
    struct sockaddr_in6 a = {.sin6_len = sizeof a, .sin6_family = AF_INET6, .sin6_port = htons(7120), .sin6_addr = in6addr_any};
    if (bind(s, (void *)&a, sizeof a) || listen(s, 4)) { os_log(L, "bind failed %d", errno); return; }
    // 在点对点链路上广播 _padview._tcp（没有路由器时 Mac 靠它找到 iPad）。
    // 放在独立队列：App 切后台时与 mDNSResponder 的连接会断，库内部会 sleep(1) 重试——绝不能在主线程上
    [self bonjourRegister];
    [NSThread detachNewThreadWithBlock:^{ [self bonjourWatch]; }];
    [NSThread detachNewThreadWithBlock:^{   // 心跳：每 0.25 秒告诉 Mac "我还在"（type 24）；Mac 1.2 秒收不到就立刻换线路，不用等发送超时
        while (1) { @autoreleasepool { usleep(250000); if (self->_ctlFd >= 0) [self send:24 bytes:NULL len:0]; } }
    }];
    while (1) { @autoreleasepool {   // 每轮用完的临时对象立即释放（之前不释放：每帧的数据和 GPU 命令一直堆着，几分钟涨到 1GB+，被系统结束）
        int fd = accept(s, NULL, NULL);
        if (fd < 0) continue;
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
        int rb = 8 << 20; setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rb, sizeof rb);
        [NSThread detachNewThreadWithBlock:^{
            atomic_fetch_add(&self->_conns, 1);
            [self readLoop:fd];
            close(fd);
            atomic_fetch_sub(&self->_conns, 1);
        }];
    } }
}

/// 每条连接先收 hello [u8 slot][u32 session]；新会话会让旧连接全部作废
static DNSServiceRef gReg;
static dispatch_queue_t gDnsQ;
static void regCB(DNSServiceRef r, DNSServiceFlags f, DNSServiceErrorType e, const char *n, const char *t, const char *d, void *ctx) {
    if (e) {   // 守护连接断了：在后台队列上重新注册
        os_log(L, "bonjour error %d → re-register", e);
        VC *vc = (__bridge VC *)ctx;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), gDnsQ, ^{ [vc bonjourRegister]; });
    }
}
static BOOL gRegP2P;
/// iPad 是否连着 Wi‑Fi 网络（en0 有正常的 IPv4 地址）
static BOOL wifiJoined(void) {
    struct ifaddrs *ia; BOOL yes = NO; if (getifaddrs(&ia)) return YES;
    for (struct ifaddrs *p = ia; p; p = p->ifa_next) if (!strcmp(p->ifa_name, "en0") && p->ifa_addr && p->ifa_addr->sa_family == AF_INET) {
        uint32_t a = ntohl(((struct sockaddr_in *)p->ifa_addr)->sin_addr.s_addr); if ((a >> 16) != 0xA9FE) { yes = YES; break; } }   // 169.254 不算
    freeifaddrs(ia); return yes;
}
/// 点对点（AWDL）广播：p2p=1 总开、p2p=0 总关；默认（不设）= 没连 Wi‑Fi 网络时才开。
/// 连着路由器时关：AWDL 会让 Wi‑Fi 芯片分时跳频，实测让局域网成串丢包。
/// 必须同时带 IncludeAWDL：只带 IncludeP2P 时系统走的是蓝牙通道（iPad 日志 "D2DBluetoothTransport"），这是 AWDL 直连以前一直不通的原因
- (void)bonjourRegister {
    if (!gDnsQ) gDnsQ = dispatch_queue_create("bonjour", DISPATCH_QUEUE_SERIAL);
    dispatch_async(gDnsQ, ^{
        int c = CONF("p2p", -1); BOOL p2p = c == 1 || (c == -1 && !wifiJoined());
        if (gReg && p2p == gRegP2P) return;
        if (gReg) { DNSServiceRefDeallocate(gReg); gReg = NULL; }
        gRegP2P = p2p;
        DNSServiceErrorType e = DNSServiceRegister(&gReg, p2p ? (kDNSServiceFlagsIncludeP2P | kDNSServiceFlagsIncludeAWDL) : 0, kDNSServiceInterfaceIndexAny, "iPad", "_padview._tcp",
                                                   NULL, NULL, htons(7120), 0, NULL, regCB, (__bridge void *)self);
        if (!e) DNSServiceSetDispatchQueue(gReg, gDnsQ); else gReg = NULL;
        os_log(L, "bonjour register rc=%d awdl=%d", e, p2p);
    });
}
- (void)bonjourWatch {   // 每 2 秒看一眼 Wi‑Fi 网络状态，变了就重新广播（开/关 AWDL）
    while (1) { @autoreleasepool { sleep(2); int c = CONF("p2p", -1); BOOL p2p = c == 1 || (c == -1 && !wifiJoined()); if (p2p != gRegP2P) [self bonjourRegister]; } }
}


- (void)udpServe {
    int s = socket(AF_INET6, SOCK_DGRAM, 0), one = 1, zero = 0, rb = 8 << 20;
    setsockopt(s, IPPROTO_IPV6, IPV6_V6ONLY, &zero, sizeof zero);
    setsockopt(s, SOL_SOCKET, 0x1104 /* SO_RECV_ANYIF */, &one, sizeof one); setsockopt(s, SOL_SOCKET, 0x1113 /* SO_AWDL_UNRESTRICTED：允许走 AWDL（需 awdl.restricted 授权）*/, &one, sizeof one);
    setsockopt(s, SOL_SOCKET, SO_RCVBUF, &rb, sizeof rb);
    struct sockaddr_in6 a = {.sin6_len = sizeof a, .sin6_family = AF_INET6, .sin6_port = htons(7126), .sin6_addr = in6addr_any};
    if (bind(s, (void *)&a, sizeof a)) { os_log(L, "udp bind failed %d", errno); return; }
    gUfd = s;
    [NSThread detachNewThreadWithBlock:^{ [self udpNackLoop]; }];
    uint8_t b[2048];
    while (1) { @autoreleasepool {   // 每轮用完的临时对象立即释放（之前不释放：每帧的数据和 GPU 命令一直堆着，几分钟涨到 1GB+，被系统结束）
        struct sockaddr_storage from; socklen_t fl = sizeof from;
        ssize_t r = recvfrom(s, b, sizeof b, 0, (void *)&from, &fl); if (r < 20) continue;
        uint32_t sess = g32(b), seq = g32(b + 4), len = g32(b + 8); int idx = g16(b + 12), nfrag = g16(b + 14), slot = b[16] & 1, kind = b[17];
        if (sess != _session) continue;   // 只认当前 TCP 会话
        double now = CACurrentMediaTime();
        pthread_mutex_lock(&gUMu);
        gUPeer = from; gUPeerLen = fl; gUPkts++;
        if (sess != gUSess) { for (int i = 0; i < UMAX; i++) uFree(&gU[i]); gUSess = sess; gUNext = 1; gUHigh = 0; }
        if ((int32_t)(seq - gUNext) < 0) { pthread_mutex_unlock(&gUMu); uSendCtl(2, NULL, 0, 0); continue; }   // 已交付过：再 ACK 一次
        if ((int32_t)(seq - gUNext) >= UMAX || len > (64u << 20) || nfrag != (int)((len + UC - 1) / UC)) { pthread_mutex_unlock(&gUMu); continue; }
        UMsg *m = &gU[seq % UMAX];
        if (m->seq != seq || !m->buf) { uFree(m); m->seq = seq; m->len = len; m->nfrag = nfrag; m->slot = slot; m->t0 = now;
            int ng = (nfrag + UG - 1) / UG; m->buf = malloc(len ? len : 1); m->have = calloc(nfrag, 1); m->par = malloc((size_t)ng * UC); m->parHave = calloc(ng, 1); }
        if ((int32_t)(seq - gUHigh) > 0) gUHigh = seq;
        m->lastPkt = now; if (kind == 0 && idx > m->maxIdx) m->maxIdx = idx; if (kind == 1 && MIN(nfrag - 1, idx * UG + UG - 1) > m->maxIdx) m->maxIdx = MIN(nfrag - 1, idx * UG + UG - 1);
        if (kind == 0 && idx < nfrag && !m->have[idx]) { int off = idx * UC, dl = MIN(UC, (int)len - off); if (r - 20 >= dl) { memcpy(m->buf + off, b + 20, dl); m->have[idx] = 1; m->got++; } uTryGroup(m, idx / UG); }
        else if (kind == 1 && idx < (nfrag + UG - 1) / UG && !m->parHave[idx]) { memcpy(m->par + idx * UC, b + 20, MIN(UC, (int)r - 20)); m->parHave[idx] = 1; uTryGroup(m, idx); }
        if (m->got >= m->nfrag) m->done = 1;
        // 按序交付
        int delivered = 0;
        while (1) { UMsg *x = &gU[gUNext % UMAX]; if (x->seq != gUNext || !x->done) break;
            NSData *d = [NSData dataWithBytes:x->buf length:x->len]; int sl = x->slot; double t0 = x->t0; uFree(x); gUNext++; delivered++;
            _bytes += d.length;
            [_cond lock]; if (sess == _session) { [_q2[sl] addObject:@[d, @(t0)]]; [_cond broadcast]; } [_cond unlock]; }
        pthread_mutex_unlock(&gUMu);
        if (delivered) uSendCtl(2, NULL, 0, 0);
    } }
}
- (void)udpNackLoop {   // 每 3ms 看一下：缺片且已经等了一会（或后面的已经到了）→ 请求重传
    uint64_t lastPkts = 0; double lastSeen = 0;
    while (1) { @autoreleasepool {   // 每轮用完的临时对象立即释放（之前不释放：每帧的数据和 GPU 命令一直堆着，几分钟涨到 1GB+，被系统结束）
        // UDP 无损通道默认关：没有 UDP 数据时 0.2 秒才看一次。之前空转每秒唤醒 CPU 333 次，
        // 触发系统"唤醒过于频繁"的资源限制，PadView 约每 5 分钟被系统结束一次（表现为突然退回 iPad 桌面）
        double tn = CACurrentMediaTime();
        if (gUPkts != lastPkts) { lastPkts = gUPkts; lastSeen = tn; }
        usleep(tn - lastSeen < 1.0 ? 3000 : 200000);
        double now = CACurrentMediaTime(); uint8_t ex[1400]; int n = 0, len = 0;
        pthread_mutex_lock(&gUMu);
        for (uint32_t q = gUNext; (int32_t)(q - gUHigh) <= 0 && len + 6 <= (int)sizeof ex; q++) {
            UMsg *m = &gU[q % UMAX];
            BOOL present = m->seq == q && m->buf;
            if (present && m->done) continue;
            if (now - gUNackAt[q % UMAX] < 0.015) continue;          // 同一条至少隔 15ms 才再要
            double age = present ? now - m->t0 : 1;
            if (present && now - m->lastPkt < 0.003 && m->maxIdx < 1) continue;   // 刚开始收
            if (!present) { if (q == gUHigh) continue;                 // 整条没收到：只有后面的已经到了才算真丢
                gUNackAt[q % UMAX] = now;
                ex[len++] = q >> 24; ex[len++] = q >> 16; ex[len++] = q >> 8; ex[len++] = q; ex[len++] = 0xFF; ex[len++] = 0xFF; n++; continue; }
            int n0 = n;
            // 只要"修不回来的缺口"：一组 = 4 数据片 + 1 校验片。组"封闭"（校验片到了，或后一组的片已到 = 校验片也丢了，或整条 15ms 无新包）后，
            // 组内缺 1 片且有校验片 → 已被补回；否则才请求重传
            BOOL stale = now - m->lastPkt > 0.015;
            int ng = (m->nfrag + UG - 1) / UG;
            for (int g = 0; g < ng && len + 6 * UG <= (int)sizeof ex; g++) {
                int lo = g * UG, hi = MIN(m->nfrag, lo + UG), miss = 0; for (int k = lo; k < hi; k++) miss += !m->have[k];
                if (!miss) continue;
                BOOL closed = m->parHave[g] || m->maxIdx >= hi || stale;
                if (!closed) continue;
                if (miss == 1 && m->parHave[g]) continue;   // 校验片会补
                for (int k = lo; k < hi; k++) if (!m->have[k]) { ex[len++] = q >> 24; ex[len++] = q >> 16; ex[len++] = q >> 8; ex[len++] = q; ex[len++] = k >> 8; ex[len++] = k; n++; }
            }
            if (n > n0) gUNackAt[q % UMAX] = now;   // 真请求了才计时
        }
        pthread_mutex_unlock(&gUMu);
        if (n) { uSendCtl(3, ex, n, len); gUNackSent++; }
    } }
}

- (void)readLoop:(int)fd {
    uint8_t h[5], hello[5];
    if (!readAll(fd, h, 5) || h[4] != 9 || g32(h) != 6 || !readAll(fd, hello, 5)) return;
    int slot = hello[0] & 1; uint32_t sess = g32(hello + 1);
    [_cond lock];
    if (sess != _session) {
        _session = sess; _gen++;
        for (int k = 0; k < 2; k++) [_q2[k] removeAllObjects];
        [_cond broadcast];
    }
    uint32_t gen = _gen;
    if (slot == 0) { if (_ctlFd >= 0 && _ctlFd != fd) shutdown(_ctlFd, SHUT_RDWR); _ctlFd = fd; uint8_t a = _appActive; [self send:30 bytes:&a len:1]; }   // 告诉 Mac：PadView 在不在前台（决定声音给谁）
    [_cond unlock];
    os_log(L, "mac connected slot %d session %u", slot, sess);
    while (1) { @autoreleasepool {   // 每轮用完的临时对象立即释放（之前不释放：每帧的数据和 GPU 命令一直堆着，几分钟涨到 1GB+，被系统结束）
        if (!readAll(fd, h, 5)) break;
        double tr = CACurrentMediaTime();
        uint32_t len = g32(h) - 1;
        if (len > (64u << 20)) break;
        NSMutableData *d = [NSMutableData dataWithLength:len];
        if (!readAll(fd, d.mutableBytes, len)) break;
        _bytes += len + 5;
        if (h[4] == 28 && len >= 12) {   // Mac 的声音：[u32 采样率][u32 序号][int16 立体声…]
            const uint8_t *q = d.bytes; uint32_t rate = q[0] | q[1] << 8 | q[2] << 16 | (uint32_t)q[3] << 24, n = (len - 12) / 4;
            uint32_t ats = q[8] | q[9] << 8 | (uint32_t)q[10] << 16; if (len < 12) continue; jitAdd(&gAJ, tsRel(ats, CACurrentMediaTime()), CACurrentMediaTime());
            const int16_t *sm = (const int16_t *)(q + 12); uint64_t w = atomic_load(&gPrW);
            for (uint32_t i = 0; i < n; i++) { size_t k = (size_t)((w + i) % PR_FRAMES) * 2; gPR[k] = sm[2 * i]; gPR[k + 1] = sm[2 * i + 1]; }
            atomic_store(&gPrW, w + n); gPrLastPkt = CACurrentMediaTime();
            if (rate >= 8000 && rate != _aWantRate) { _aWantRate = rate; dispatch_async(dispatch_get_main_queue(), ^{ [self audioEnsure]; }); }
            continue; }
        if (h[4] == 31 && len >= 5) {   // Mac 的音量 / 静音：iPad 系统音量跟着变
            float v; memcpy(&v, d.bytes, 4); BOOL m = ((const uint8_t *)d.bytes)[4] != 0; gPrGain = m ? 0 : 1;
            if (v >= 0 && v <= 1) dispatch_async(dispatch_get_main_queue(), ^{ [self setSysVolume:v]; });
            continue; }
        if (h[4] == 26 && len >= 1) { BOOL L = ((const uint8_t *)d.bytes)[0] != 0; dispatch_async(dispatch_get_main_queue(), ^{ [self setMacLocked:L]; }); continue; }   // Mac 锁屏状态
        if (h[4] == 20 && len >= 4) { const uint8_t *q = d.bytes; int x = g16(q), y = g16(q + 2);
            _curX = x == 0xFFFF ? -1 : x; _curY = y; if (!_curRecv) _curRecv = CACurrentMediaTime(); atomic_store(&_curDirty, 1); continue; }
        if (h[4] == 21 && len >= 8) { const uint8_t *q = d.bytes; int hx = g16(q), hy = g16(q + 2), w = g16(q + 4), hh = g16(q + 6);
            if (w && hh && len >= 8 + (uint32_t)w * hh * 4) {
                MTLTextureDescriptor *cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:hh mipmapped:NO];
                cd.storageMode = MTLStorageModeShared; cd.usage = MTLTextureUsageShaderRead;
                id<MTLTexture> t = [_dev newTextureWithDescriptor:cd];
                [t replaceRegion:MTLRegionMake2D(0, 0, w, hh) mipmapLevel:0 withBytes:q + 8 bytesPerRow:w * 4];
                _curHX = hx; _curHY = hy; _curTex = t; atomic_store(&_curDirty, 1);
            }
            continue; }
        if (h[4] == 22 && len >= 12) { const uint8_t *q = d.bytes; _vHash = ((uint64_t)g32(q + 4) << 32) | g32(q + 8); _vFrame = g32(q); continue; }
        if (h[4] != 8) continue;
        [_cond lock];
        while (_q2[slot].count >= 1 && gen == _gen) [_cond wait];   // 背压：只排 1 帧，跟不上就让 Mac 跳帧合并
        BOOL stale = gen != _gen;
        if (!stale) { [_q2[slot] addObject:@[d, @(tr)]]; [_cond broadcast]; }
        [_cond unlock];
        if (stale) break;
    } }
    [_cond lock];
    if (_ctlFd == fd) _ctlFd = -1;
    [_cond unlock];
}


#pragma mark - 运动层视频：接收（重组 + 纠错，不重传）/ 硬件解码 / 画进画布归属区域
static void vTryGroup(VFrag *f, int g) {
    int lo = g * VGP, hi = MIN(f->nfrag, lo + VGP), miss = -1, nm = 0;
    for (int i = lo; i < hi; i++) if (!f->have[i]) { miss = i; nm++; }
    if (nm != 1 || !f->parHave[g]) return;
    uint8_t r[VCH]; memcpy(r, f->par + g * VCH, VCH);
    for (int i = lo; i < hi; i++) if (i != miss) { int off = i * VCH, dl = MIN(VCH, (int)f->len - off); for (int b = 0; b < dl; b++) r[b] ^= f->buf[off + b]; }
    int off = miss * VCH; memcpy(f->buf + off, r, MIN(VCH, (int)f->len - off)); f->have[miss] = 1; f->got++;
}
static void decodeOut(void *ref, void *src, OSStatus st, VTDecodeInfoFlags fl, CVImageBufferRef img, CMTime pts, CMTime dur) {
    NSData *meta = CFBridgingRelease(src);
    if (st || !img) { gVBroken = YES; gVDecErr++; gVDecErrSt = (int)st; return; }
    [(__bridge VC *)ref drawDecoded:img meta:meta];
}
- (void)videoServe {
    int s = socket(AF_INET6, SOCK_DGRAM, 0), one = 1, zero = 0, rb = 8 << 20;
    setsockopt(s, IPPROTO_IPV6, IPV6_V6ONLY, &zero, sizeof zero); setsockopt(s, SOL_SOCKET, 0x1104, &one, sizeof one); setsockopt(s, SOL_SOCKET, 0x1113, &one, sizeof one); setsockopt(s, SOL_SOCKET, SO_RCVBUF, &rb, sizeof rb);
    struct sockaddr_in6 a = {.sin6_len = sizeof a, .sin6_family = AF_INET6, .sin6_port = htons(7128), .sin6_addr = in6addr_any};
    if (bind(s, (void *)&a, sizeof a)) { os_log(L, "video bind failed %d", errno); return; }
    uint8_t b[2048];
    while (1) { @autoreleasepool {   // 每轮用完的临时对象立即释放（之前不释放：每帧的数据和 GPU 命令一直堆着，几分钟涨到 1GB+，被系统结束）
        ssize_t r = recv(s, b, sizeof b, 0); if (r < 16) continue;
        uint32_t sess = g32(b), seq = g32(b + 4); int idx = g16(b + 8), nfrag = g16(b + 10), kind = b[12];
        if (sess != _session) continue;
        gVidPkts2++;
        if (sess != gVSess) { for (int i = 0; i < 64; i++) vfFree(&gVF[i]); gVSess = sess; gVNext = seq; gVBroken = YES; }
        if ((int32_t)(seq - gVNext) < 0) continue;
        if ((int32_t)(seq - gVNext) >= 64) { for (int i = 0; i < 64; i++) vfFree(&gVF[i]); gVNext = seq; gVBroken = YES; }
        VFrag *f = &gVF[seq % 64];
        if (f->seq != seq || !f->buf) { vfFree(f); f->seq = seq; f->nfrag = nfrag; int ng = (nfrag + VGP - 1) / VGP;
            f->buf = calloc((size_t)nfrag * VCH, 1); f->have = calloc(nfrag, 1); f->par = malloc((size_t)ng * VCH); f->parHave = calloc(ng, 1); f->t0 = CACurrentMediaTime(); f->ts = (uint32_t)b[13] << 16 | b[14] << 8 | b[15]; f->len = (uint32_t)nfrag * VCH; }
        if (kind == 0 && idx < nfrag && !f->have[idx]) { memcpy(f->buf + idx * VCH, b + 16, r - 16); if (idx == nfrag - 1) f->len = idx * VCH + (uint32_t)(r - 16); f->have[idx] = 1; f->got++; vTryGroup(f, idx / VGP); }
        else if (kind == 1 && idx < (nfrag + VGP - 1) / VGP) { memcpy(f->par + idx * VCH, b + 16, MIN(VCH, (int)r - 16)); f->parHave[idx] = 1; vTryGroup(f, idx); }
        while (1) {   // 按序交付；前一帧缺而后面已有完整帧 → 判丢，等关键帧
            VFrag *x = &gVF[gVNext % 64];
            if (x->seq == gVNext && x->buf && x->got >= x->nfrag) { [self queueVideo:x->buf len:x->len ts:x->ts]; vfFree(x); gVNext++; continue; }
            BOOL later = NO; for (uint32_t k = gVNext + 1; k < gVNext + 64; k++) { VFrag *y = &gVF[k % 64]; if (y->seq == k && y->buf && y->got >= y->nfrag) { later = YES; break; } }
            if (later && (!(x->seq == gVNext && x->buf) || CACurrentMediaTime() - x->t0 > 0.03)) { vfFree(x); gVNext++; gVBroken = YES; gVidLost++; gVLost2++; continue; }
            break;
        }
    } }
}
/// 按播放时钟排期：这一帧在「Mac 时间戳 + D」时显示（声音在 iPad 上播时，再加上声音的额外缓冲和输出延迟，和声音同一时刻）
- (void)queueVideo:(const uint8_t *)m len:(uint32_t)len ts:(uint32_t)ts {
    gVDone++;
    double now = CACurrentMediaTime(), due = now;
    if (ts) { int32_t jit = jitAdd(&gVJ, tsRel(ts, now), now);
        double extra = (_aEng && now - gPrLastPkt < 0.5) ? gPrExtra + MAX(0, _aOutLat - 0.012) : 0;
        due = now + gPlayD + extra - jit / 1000.0; if (due < now) due = now; }
    due = MAX(due, _avLastDue); _avLastDue = due;   // 帧序不乱
    if (!_avQ) { _avQ = [NSMutableArray new]; _avCond = [NSCondition new];
        NSThread *t = [[NSThread alloc] initWithBlock:^{ [self avLoop]; }]; t.qualityOfService = NSQualityOfServiceUserInteractive; [t start]; }
    [_avCond lock]; [_avQ addObject:@[[NSData dataWithBytes:m length:len], @(due)]]; [_avCond signal]; [_avCond unlock];
}
- (void)avLoop {   // 所有视频帧都从这里按到期时间依次解码（不延后时到期时间就是现在，相当于直接解码）
    while (1) { @autoreleasepool {
        [_avCond lock];
        while (!_avQ.count) [_avCond wait];
        NSArray *it = _avQ.firstObject; double wait = [it[1] doubleValue] - CACurrentMediaTime();
        if (wait > 0.0005) { [_avCond waitUntilDate:[NSDate dateWithTimeIntervalSinceNow:wait]]; [_avCond unlock]; continue; }
        [_avQ removeObjectAtIndex:0]; [_avCond unlock];
        NSData *d = it[0]; [self decodeVideo:d.bytes len:(uint32_t)d.length];
    } }
}
- (void)requestKey:(uint32_t)region {
    static double last; double t = CACurrentMediaTime(); if (t - last < 0.1) return; last = t;
    uint8_t m[4] = {region >> 24, region >> 16, region >> 8, region}; [self send:23 bytes:m len:4];
}
/// 区域帧：[u32 regionId][u16 x][u16 y][u16 w][u16 h][u16 cw][u16 ch][u8 key][u8 nps]{[u16 len][ps]}[AVCC]
- (void)decodeVideo:(const uint8_t *)m len:(uint32_t)len {
    uint32_t region = g32(m); BOOL key = m[16]; int nps = m[17]; const uint8_t *q = m + 18; gVDecIn++;
    if (key && nps) {
        const uint8_t *ps[8]; size_t pl[8]; int n = MIN(nps, 8);
        for (int k = 0; k < nps; k++) { size_t l = g16(q); if (k < 8) { pl[k] = l; ps[k] = q + 2; } q += 2 + l; }
        CMVideoFormatDescriptionRef fd = NULL;
        if (!CMVideoFormatDescriptionCreateFromHEVCParameterSets(NULL, n, ps, pl, 4, NULL, &fd)) {
            if (!gDec || !gDecFmt || !CMFormatDescriptionEqual(fd, gDecFmt)) {
                if (gDec) { VTDecompressionSessionInvalidate(gDec); CFRelease(gDec); gDec = NULL; } if (gDecFmt) CFRelease(gDecFmt);
                gDecFmt = fd;
                NSDictionary *attr = @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA), (id)kCVPixelBufferMetalCompatibilityKey: @YES, (id)kCVPixelBufferIOSurfacePropertiesKey: @{}};
                VTDecompressionOutputCallbackRecord cb = {decodeOut, (__bridge void *)self};
                VTDecompressionSessionCreate(NULL, gDecFmt, NULL, (__bridge CFDictionaryRef)attr, &cb, &gDec);
            } else CFRelease(fd);
        }
        gVBroken = NO;
    } else if (key) gVBroken = NO;
    if (gVBroken || !gDec) { gVKeyWait++; [self requestKey:region]; return; }   // 缺参考帧硬解不了：等关键帧
    NSData *meta = [NSData dataWithBytes:m length:16];
    size_t dl = len - (q - m); CMBlockBufferRef bb = NULL; CMSampleBufferRef sb = NULL;
    CMBlockBufferCreateWithMemoryBlock(NULL, NULL, dl, NULL, NULL, 0, dl, 0, &bb); CMBlockBufferReplaceDataBytes(q, bb, 0, dl);
    size_t ss = dl; CMSampleBufferCreateReady(NULL, bb, gDecFmt, 1, 0, NULL, 1, &ss, &sb);
    void *ref = (void *)CFBridgingRetain(meta);
    OSStatus de = VTDecompressionSessionDecodeFrame(gDec, sb, 0, ref, NULL);
    if (de) { CFBridgingRelease(ref); gVDecErr++; gVDecErrSt = (int)de;   // 解码器失效（iPad 锁屏、切后台后系统会作废它）：丢掉重建，等关键帧
        VTDecompressionSessionInvalidate(gDec); CFRelease(gDec); gDec = NULL; if (gDecFmt) { CFRelease(gDecFmt); gDecFmt = NULL; } gVBroken = YES; [self requestKey:region];
        os_log(OS_LOG_DEFAULT, "视频解码器失效（%d），重建并请求关键帧", (int)de); }
    CFRelease(sb); CFRelease(bb);
}
/// 解码画面 → 按比例画进画布，裁到"这帧区域 ∩ TCP 宣布的归属矩形"；同队列复制到呈现纹理
- (void)drawDecoded:(CVImageBufferRef)img meta:(NSData *)meta {
    const uint8_t *m = meta.bytes; uint32_t region = g32(m);
    int x = g16(m + 4), y = g16(m + 6), w = g16(m + 8), h = g16(m + 10), cw = g16(m + 12), ch = g16(m + 14);
    if (region != gORegion || !gOW || !_vidPSO) { gVSkip++; return; }
    int x0 = MAX(x, gOX), y0 = MAX(y, gOY), x1 = MIN(MIN(x + w, gOX + gOW), W), y1 = MIN(MIN(y + h, gOY + gOH), H);
    if (x1 <= x0 || y1 <= y0) { gVSkip++; return; }
    CVMetalTextureRef ct = NULL;
    size_t tw = CVPixelBufferGetWidth(img), th = CVPixelBufferGetHeight(img);
    if (CVMetalTextureCacheCreateTextureFromImage(NULL, gTexCache, img, NULL, MTLPixelFormatBGRA8Unorm, tw, th, 0, &ct) || !ct) return;
    id<MTLTexture> tex = CVMetalTextureGetTexture(ct);
    id<MTLCommandBuffer> cb = [_q commandBuffer];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = _canvas; rp.colorAttachments[0].loadAction = MTLLoadActionLoad; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
    [re setViewport:(MTLViewport){x, y, w, h, 0, 1}];
    [re setScissorRect:(MTLScissorRect){(NSUInteger)x0, (NSUInteger)y0, (NSUInteger)(x1 - x0), (NSUInteger)(y1 - y0)}];
    float sc[2] = {(float)cw / tw, (float)ch / th};
    [re setRenderPipelineState:_vidPSO]; [re setFragmentTexture:tex atIndex:0]; [re setFragmentBytes:sc length:sizeof sc atIndex:0];
    [re drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4]; [re endEncoding];
    id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
    [be copyFromTexture:_canvas sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(x0, y0, 0) sourceSize:MTLSizeMake(x1 - x0, y1 - y0, 1)
              toTexture:_show destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(x0, y0, 0)];
    [be endEncoding];
    [cb addCompletedHandler:^(id<MTLCommandBuffer> c) { CFRelease(ct); }];
    [cb commit];
    _showRecv = CACurrentMediaTime(); gVidFrames++;
    { double t = _showRecv; if (gVLastShow && gMotionSince && t - gMotionSince > 0.3) { double iv = t - gVLastShow; if (iv < 0.5) { gVInt[gVIntN++ & 63] = (uint16_t)(iv * 1000); if (iv > 0.1) gVStall++; } } gVLastShow = t; }
    atomic_store(&_dirty, 1);
}

- (void)applier {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    _tmp = [_dev newTextureWithDescriptor:td];
    MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO];
    sd.storageMode = MTLStorageModeShared; sd.usage = MTLTextureUsageShaderRead; sd.allowGPUOptimizedContents = NO;
    _stage[0] = [_dev newTextureWithDescriptor:sd]; _stage[1] = [_dev newTextureWithDescriptor:sd];
    while (1) { @autoreleasepool {   // 每轮用完的临时对象立即释放（之前不释放：每帧的数据和 GPU 命令一直堆着，几分钟涨到 1GB+，被系统结束）
        NSData *a, *b; double tRecv = 0;
        [_cond lock];
        while (1) {
            if (_q2[0].count && _q2[1].count) {
                a = _q2[0][0][0]; b = _q2[1][0][0];
                uint32_t fa = g32(a.bytes), fb = g32(b.bytes);
                if (fa == fb) { tRecv = MIN([_q2[0][0][1] doubleValue], [_q2[1][0][1] doubleValue]); [_q2[0] removeObjectAtIndex:0]; [_q2[1] removeObjectAtIndex:0]; [_cond broadcast]; break; }
                [_q2[fa < fb ? 0 : 1] removeObjectAtIndex:0]; [_cond broadcast];   // 帧号对不上：丢掉旧的
                continue;
            }
            [_cond wait];
        }
        [_cond unlock];
        // CPU 只写"中转纹理"（两格轮换），平移 / 贴块 / 复制到呈现纹理全部交给 GPU 在同一个命令里按顺序做——CPU 不等 GPU
        int si = (int)(_stageIdx++ & 1);
        [_stageCB[si] waitUntilCompleted];          // 这一格上次被 GPU 读完（通常早就完成）
        id<MTLTexture> stage = _stage[si];
        // 1) 解析平移（只在连接 0 的分片里）
        const uint8_t *p = (const uint8_t *)a.bytes + 4;
        int nm = *p++; const uint8_t *mv = p;
        const uint8_t *cpy = mv + nm * 6; int ncp = g16(cpy); cpy += 2;   // 复制矩形（任意方向位移）
        // 2) 两份分片的变化块：多线程解压，写进中转纹理的同一位置
        // 每个分片的像素矩形数可能超过块数（一块拆成多个子矩形），按实际数量分配
        NSData *parts[2] = {a, b}; int counts[2] = {0, 0}; const uint8_t *starts[2];
        for (int k = 0; k < 2; k++) {
            const uint8_t *q2 = (const uint8_t *)parts[k].bytes + 4;
            int m = *q2++; q2 += m * 6;
            int ncopy = g16(q2); q2 += 2 + ncopy * 12;
            counts[k] = g16(q2); starts[k] = q2 + 2;
        }
        int total = counts[0] + counts[1], c0 = counts[0];
        const uint8_t **tl = malloc(sizeof(uint8_t *) * (total ? total : 1));
        for (int k = 0, o = 0; k < 2; k++) { const uint8_t *q2 = starts[k], *end = (const uint8_t *)parts[k].bytes + parts[k].length;
            for (int t = 0; t < counts[k]; t++) { if (q2 + 13 > end) { counts[k] = t; break; } tl[o++] = q2; q2 += 13 + g32(q2 + 9); }
            if (k == 0 && q2 + 12 <= end) { BOOL was = gOW != 0; gOX = g16(q2); gOY = g16(q2 + 2); gOW = g16(q2 + 4); gOH = g16(q2 + 6); gORegion = g32(q2 + 8); if (!gOW) gMotionSince = 0; else if (!was) gMotionSince = CACurrentMediaTime(); }   // 归属矩形
        }
        total = counts[0] + counts[1]; c0 = counts[0];
        uint8_t *okTile = calloc(total ? total : 1, 1);
        dispatch_apply(total, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^(size_t i) {
            const uint8_t *t = tl[i];
            int x = g16(t), y = g16(t + 2), w = g16(t + 4), hh = g16(t + 6), codec = t[8];
            uint32_t dl = g32(t + 9); const uint8_t *d = t + 13;
            size_t raw = (size_t)w * hh * 4;
            uint8_t buf[T * T * 4];
            const uint8_t *px = d;
            if (codec == 1 || codec == 2) { if (compression_decode_buffer(buf, raw, d, dl, NULL, codec == 2 ? COMPRESSION_LZFSE : COMPRESSION_LZ4_RAW) != raw) return; px = buf; }
            [stage replaceRegion:MTLRegionMake2D(x, y, w, hh) mipmapLevel:0 withBytes:px bytesPerRow:w * 4];
            okTile[i] = 1;
        });
        double tApplied = CACurrentMediaTime();
        id<MTLCommandBuffer> cb = [_q commandBuffer];
        if (nm) {   // 平移：画布 → tmp → 画布（分两个编码器，保证先后）
            id<MTLBlitCommandEncoder> e1 = [cb blitCommandEncoder];
            for (int k = 0; k < nm; k++) { const uint8_t *m6 = mv + k * 6; int x = g16(m6), w = g16(m6 + 2), dy = (int16_t)g16(m6 + 4);
                int sy = dy > 0 ? 0 : -dy, hgt = H - abs(dy), ty = dy > 0 ? dy : 0;
                [e1 copyFromTexture:_canvas sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(x, sy, 0) sourceSize:MTLSizeMake(w, hgt, 1)
                          toTexture:_tmp destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(x, ty, 0)]; }
            [e1 endEncoding];
            id<MTLBlitCommandEncoder> e2 = [cb blitCommandEncoder];
            for (int k = 0; k < nm; k++) { const uint8_t *m6 = mv + k * 6; int x = g16(m6), w = g16(m6 + 2), dy = (int16_t)g16(m6 + 4);
                int hgt = H - abs(dy), ty = dy > 0 ? dy : 0;
                [e2 copyFromTexture:_tmp sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(x, ty, 0) sourceSize:MTLSizeMake(w, hgt, 1)
                          toTexture:_canvas destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(x, ty, 0)]; }
            [e2 endEncoding];
            _moves++;
        }
        if (ncp) {   // 复制矩形：先把所有源区域拷到 tmp 的目标位置，再一起贴回画布（源/目标重叠也安全）
            id<MTLBlitCommandEncoder> e4 = [cb blitCommandEncoder];
            for (int k = 0; k < ncp; k++) { const uint8_t *c12 = cpy + k * 12;
                int x = g16(c12), y = g16(c12 + 2), w = g16(c12 + 4), hh = g16(c12 + 6), vx = (int16_t)g16(c12 + 8), vy = (int16_t)g16(c12 + 10);
                if (x - vx < 0 || y - vy < 0 || x - vx + w > W || y - vy + hh > H) continue;
                [e4 copyFromTexture:_canvas sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(x - vx, y - vy, 0) sourceSize:MTLSizeMake(w, hh, 1)
                          toTexture:_tmp destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(x, y, 0)]; }
            [e4 endEncoding];
            id<MTLBlitCommandEncoder> e5 = [cb blitCommandEncoder];
            for (int k = 0; k < ncp; k++) { const uint8_t *c12 = cpy + k * 12;
                int x = g16(c12), y = g16(c12 + 2), w = g16(c12 + 4), hh = g16(c12 + 6), vx = (int16_t)g16(c12 + 8), vy = (int16_t)g16(c12 + 10);
                if (x - vx < 0 || y - vy < 0 || x - vx + w > W || y - vy + hh > H) continue;
                [e5 copyFromTexture:_tmp sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(x, y, 0) sourceSize:MTLSizeMake(w, hh, 1)
                          toTexture:_canvas destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(x, y, 0)]; }
            [e5 endEncoding];
        }
        if (total) {   // 贴块：中转纹理 → 画布
            id<MTLBlitCommandEncoder> e3 = [cb blitCommandEncoder];
            for (int i = 0; i < total; i++) { if (!okTile[i]) continue;
                const uint8_t *t = tl[i]; int x = g16(t), y = g16(t + 2), w = g16(t + 4), hh = g16(t + 6);
                [e3 copyFromTexture:stage sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(x, y, 0) sourceSize:MTLSizeMake(w, hh, 1)
                          toTexture:_canvas destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(x, y, 0)]; }
            [e3 endEncoding];
        }
        free(tl); free(okTile);
        // 画布 → 呈现纹理（和 vsync 上屏同一个队列，GPU 按顺序执行）
        id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
        uint32_t seq = atomic_load(&_seqDone) + 1;
        id<MTLTexture> dst = _paced ? _shows[seq % 3] : _show;
        [be copyFromTexture:_canvas sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, H, 1)
                  toTexture:dst destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [be endEncoding];
        _stageCB[si] = cb;
        uint32_t thisFrame = g32(a.bytes);
        if (_vFrame && thisFrame == _vFrame) {   // 无损验证：把画布读回 CPU，算同样的校验和
            if (!_readback) _readback = [_dev newBufferWithLength:(size_t)W * H * 4 options:MTLResourceStorageModeShared];
            id<MTLBlitCommandEncoder> rb = [cb blitCommandEncoder];
            [rb copyFromTexture:_canvas sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, H, 1)
                       toBuffer:_readback destinationOffset:0 destinationBytesPerRow:W * 4 destinationBytesPerImage:(NSUInteger)W * H * 4];
            [rb endEncoding];
            uint64_t want = _vHash; _vFrame = 0;
            [cb addCompletedHandler:^(id<MTLCommandBuffer> c) {
                uint64_t got = frameHash(self->_readback.contents, (size_t)W * 4, W, H);
                if (got == want) self->_vOK++; else self->_vBad++;
                os_log(L, "VERIFY frame %u %{public}s (ok %d, bad %d)", thisFrame, got == want ? "MATCH" : "MISMATCH", self->_vOK, self->_vBad);
            }];
        }
        double tr0 = tRecv;
        [cb addCompletedHandler:^(id<MTLCommandBuffer> c) {
            double tc = CACurrentMediaTime(); self->_showCopied = tc;
            dispatch_async(dispatch_get_main_queue(), ^{ self->_stA += tApplied - tr0; self->_stB += tc - tApplied; self->_stN++; });
        }];
        _recvAt[seq % 3] = tRecv;
        if (_paced) [cb addCompletedHandler:^(id<MTLCommandBuffer> c) { atomic_store(&self->_seqDone, seq); }];
        else atomic_store(&_seqDone, seq);
        [cb commit]; _lastCB = cb;
        _showRecv = tRecv;
        _frames++;
        atomic_store(&_dirty, 1);
        if (CONF("presentnow", 0)) [self renderTick:nil];   // 不等 vsync 回调，帧好了就提交（系统在下一次刷新时显示）
    } }
}

#pragma mark - 输入回传（iPad → Mac）
// type 10 指针: [u8 src 0手指 1Pencil 2妙控板][u8 buttons][u16 x][u16 y][u16 pressure]   坐标为 2732×2048 像素
// type 11 滚动: [i16 dx][i16 dy][u8 phase 1开始 2进行 3结束 6惯性开始 4惯性 5惯性结束]
// type 12 按键: [u8 down][u16 HID usage]
// type 10 来自 Pencil 时多 4 字节: [i16 tiltX][i16 tiltY]（-32767..32767，对应 -1..1）
// type 14 笔进出范围: [u8 1进入 0离开][u8 1笔尖 3橡皮擦]
// type 15 多指手势: [u8 手势][u8 阶段 0单次 1开始 2进行 3结束][i32 数值×10000]  手势: 1双指捏合 2双指轻点两下 3双指右扫 4双指左扫
//         5三指上推 6三指下推 7三指左扫 8三指右扫 9四指捏合 10四指张开 11双指旋转 12三指捏合 13三指张开（Mac 按"系统设置 → iPadBook → 触控"里的设置执行）
// ── Mac 的声音 ──
- (void)audioEnsure {
    uint32_t rate = _aWantRate;
    if (_aEng.isRunning && _aRate == rate) return;
    [self audioStop];
    AVAudioSession *ss = AVAudioSession.sharedInstance; NSError *err = nil;
    [ss setCategory:AVAudioSessionCategoryPlayback mode:AVAudioSessionModeDefault options:AVAudioSessionCategoryOptionMixWithOthers error:&err];
    [ss setPreferredIOBufferDuration:0.005 error:nil]; [ss setActive:YES error:&err];
    AVAudioFormat *fmt = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:rate channels:2];
    gPrTarget = (uint32_t)(rate * (gPlayD + gPrExtra)); gPrBuffering = 1; gPrLastUnder = CACurrentMediaTime();
    const double fr = rate;
    AVAudioSourceNode *src = [[AVAudioSourceNode alloc] initWithFormat:fmt renderBlock:^OSStatus(BOOL *silence, const AudioTimeStamp *ts, AVAudioFrameCount n, AudioBufferList *o) {
        float *Lc = o->mBuffers[0].mData, *Rc = o->mNumberBuffers > 1 ? o->mBuffers[1].mData : NULL;
        uint64_t w = atomic_load(&gPrW), r = atomic_load(&gPrR), avail = w - r; uint32_t tgt = gPrTarget;
        if (avail > PR_FRAMES / 2 || avail > tgt + fr * 0.12) { r = w - tgt; avail = tgt; }   // 积压太多（时钟漂移、网络一下子涌来）：直接追到目标缓冲
        double now = CACurrentMediaTime();
        if (gPrBuffering) {
            if (avail >= tgt || (avail && now - gPrLastPkt > 0.05)) gPrBuffering = 0;   // 攒够了，或者声音已经停了（剩下的直接播完）
            else { memset(Lc, 0, n * 4); if (Rc) memset(Rc, 0, n * 4); *silence = YES; return noErr; }
        }
        uint32_t k = (uint32_t)MIN(avail, (uint64_t)n);
        for (uint32_t i = 0; i < k; i++) { size_t j = (size_t)((r + i) % PR_FRAMES) * 2; Lc[i] = gPR[j] * gPrGain / 32768.f; if (Rc) Rc[i] = gPR[j + 1] * gPrGain / 32768.f; }
        if (k < n) { memset(Lc + k, 0, (n - k) * 4); if (Rc) memset(Rc + k, 0, (n - k) * 4); gPrBuffering = 1;
            if (now - gPrLastPkt < 0.03) { gPrExtra = MIN(gPrExtra + 0.02, 0.2); gPrLastUnder = now; gPrUnderN++; } }   // 包还在来却播空了 = 网络抖动：临时加缓冲（画面跟着加，保持同步）
        atomic_store(&gPrR, r + k);
        return noErr;
    }];
    AVAudioEngine *e = [AVAudioEngine new]; [e attachNode:src]; [e connect:src to:e.mainMixerNode format:fmt];
    atomic_store(&gPrR, atomic_load(&gPrW));
    if (![e startAndReturnError:&err]) { os_log(OS_LOG_DEFAULT, "Mac 声音：播放启动失败 %{public}@", err); return; }
    _aEng = e; _aRate = rate; _aOutLat = ss.outputLatency + ss.IOBufferDuration; os_log(OS_LOG_DEFAULT, "Mac 声音：开始播放 %u Hz", rate);
    if (!_aIdle) _aIdle = [NSTimer scheduledTimerWithTimeInterval:2 repeats:YES block:^(NSTimer *t) {   // 5 秒没声音就关掉播放，不占着 iPad 的音频
        if (self->_aEng && CACurrentMediaTime() - gPrLastPkt > 5) [self audioStop]; }];
}
/// 设 iPad 系统音量：用系统音量控件（放在屏幕外，iPad 不再另弹音量提示——Mac 的音量提示已经显示在画面上）
- (void)setSysVolume:(float)v {
    UIWindow *w = self.view.window; if (!w) return;
    if (!_volView) { _volView = [[MPVolumeView alloc] initWithFrame:CGRectMake(-1000, -1000, 200, 40)]; _volView.alpha = 0.01; [w addSubview:_volView]; }
    UISlider *sl = nil; for (UIView *x in _volView.subviews) if ([x isKindOfClass:UISlider.class]) sl = (UISlider *)x;
    if (!sl) { os_log(OS_LOG_DEFAULT, "Mac 音量：找不到系统音量控件"); return; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        [sl setValue:v animated:NO]; [sl sendActionsForControlEvents:UIControlEventValueChanged];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            os_log(OS_LOG_DEFAULT, "Mac 音量：要 %.2f，iPad 现在 %.2f", v, AVAudioSession.sharedInstance.outputVolume); }); });
}
- (void)audioStop {
    if (!_aEng) return;
    [_aEng stop]; _aEng = nil; _aRate = 0; _aWantRate = 0;
    [AVAudioSession.sharedInstance setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:nil];
    os_log(OS_LOG_DEFAULT, "Mac 声音：停止播放");
}

// ── 密码键盘 ──
- (void)setMacLocked:(BOOL)locked {
    _macLocked = locked;
    if (!_kpKey) { NSData *k = [NSData dataWithContentsOfFile:@"/var/jb/etc/padview.keypad"]; if (k.length == 32) _kpKey = k; }
    UIWindow *w = self.view.window;
    if (!_kbBtn && w && _kpKey) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        [b setImage:[UIImage systemImageNamed:@"keyboard" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:30]] forState:UIControlStateNormal];
        b.tintColor = UIColor.whiteColor; b.backgroundColor = [UIColor colorWithWhite:0.1 alpha:0.6]; b.layer.cornerRadius = 38;
        b.frame = CGRectMake(w.bounds.size.width - 76 - 32, w.bounds.size.height - 76 - 32, 76, 76);
        b.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin;
        [b addTarget:self action:@selector(kpTap) forControlEvents:UIControlEventTouchUpInside];
        [w addSubview:b]; _kbBtn = b;   // 放在窗口上、不放在画面视图里：点按钮不会被当成触摸发给 Mac
        KPField *f = [[KPField alloc] initWithFrame:CGRectMake(-200, -200, 10, 10)];
        f.secureTextEntry = YES; f.keyboardType = UIKeyboardTypeASCIICapable; f.returnKeyType = UIReturnKeyGo;
        f.autocorrectionType = UITextAutocorrectionTypeNo; f.autocapitalizationType = UITextAutocapitalizationTypeNone; f.spellCheckingType = UITextSpellCheckingTypeNo;
        f.smartQuotesType = UITextSmartQuotesTypeNo; f.smartDashesType = UITextSmartDashesTypeNo; f.smartInsertDeleteType = UITextSmartInsertDeleteTypeNo;
        f.delegate = self; __weak VC *ws = self; f.onDelete = ^{ [ws kpSeal:2 bytes:NULL len:0]; };
        [w addSubview:f]; _kpField = f;
        [NSNotificationCenter.defaultCenter addObserverForName:UIKeyboardDidHideNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) { [ws kpKeyboardHidden]; }];
        os_log(OS_LOG_DEFAULT, "密码键盘就绪");
    }
    if (!locked && _kpField.isFirstResponder) { [_kpField resignFirstResponder]; [self becomeFirstResponder]; }
    _kbBtn.hidden = !locked || _kpField.isFirstResponder;
    if (_kbBtn) [_kbBtn.superview bringSubviewToFront:_kbBtn];
}
- (void)kpTap { [_kpField becomeFirstResponder]; _kbBtn.hidden = YES; }
- (void)kpKeyboardHidden { _kbBtn.hidden = !_macLocked; if (!_kpField.isFirstResponder) [self becomeFirstResponder]; }
- (BOOL)textField:(UITextField *)f shouldChangeCharactersInRange:(NSRange)r replacementString:(NSString *)str {
    if (f != _kpField) return YES;
    if (!str.length) { [self kpSeal:2 bytes:NULL len:0]; return NO; }
    __block NSMutableData *chunk = [NSMutableData new];
    [str enumerateSubstringsInRange:NSMakeRange(0, str.length) options:NSStringEnumerationByComposedCharacterSequences usingBlock:^(NSString *c, NSRange a, NSRange b, BOOL *stop) {
        NSData *u = [c dataUsingEncoding:NSUTF8StringEncoding];
        if (chunk.length + u.length > 30) { [self kpSeal:1 bytes:chunk.bytes len:chunk.length]; chunk = [NSMutableData new]; }
        [chunk appendData:u]; }];
    if (chunk.length) [self kpSeal:1 bytes:chunk.bytes len:chunk.length];
    return NO;   // 输入框保持空，不在 iPad 上留下任何字符
}
- (BOOL)textFieldShouldReturn:(UITextField *)f { if (f == _kpField) [self kpSeal:3 bytes:NULL len:0]; return NO; }
/// kind 1 = 文字（UTF‑8）, 2 = 删除, 3 = 回车
- (void)kpSeal:(uint8_t)kind bytes:(const void *)b len:(size_t)n {
    if (!_kpKey || n > 34) return;
    uint8_t pt[40], m[8 + 40 + 32]; pt[0] = kind; if (n) memcpy(pt + 1, b, n); size_t L = 1 + n;
    uint64_t now = (uint64_t)(NSDate.date.timeIntervalSince1970 * 1e6); _kpCtr = MAX(_kpCtr + 1, now);   // 只增不减：Mac 端拒收重放
    for (int i = 0; i < 8; i++) m[i] = (uint8_t)(_kpCtr >> (56 - 8 * i));
    kpCrypt(_kpKey.bytes, m, pt, m + 8, L);
    uint8_t tag[32]; kpTag(_kpKey.bytes, m, 8 + L, tag); memcpy(m + 8 + L, tag, 16);
    [self send:27 bytes:m len:(int)(8 + L + 16)];
    memset(pt, 0, sizeof pt);
}

- (void)send:(uint8_t)type bytes:(const uint8_t *)b len:(int)n {
    NSData *d = [NSData dataWithBytes:b length:n];
    dispatch_async(_sendQ, ^{
        int fd = self->_ctlFd; if (fd < 0) return;
        uint8_t m[64]; uint32_t L2 = (uint32_t)d.length + 1;
        m[0] = L2 >> 24; m[1] = L2 >> 16; m[2] = L2 >> 8; m[3] = L2; m[4] = type;
        memcpy(m + 5, d.bytes, d.length);
        send(fd, m, 5 + d.length, 0);
    });
}
- (void)pointer:(int)src buttons:(int)btn at:(CGPoint)pt pressure:(double)pr { [self pointer:src buttons:btn at:pt pressure:pr tiltX:0 tiltY:0]; }
- (void)pointer:(int)src buttons:(int)btn at:(CGPoint)pt pressure:(double)pr tiltX:(double)tx tiltY:(double)ty {
    CGSize v = self.view.bounds.size;
    int x = MAX(0, MIN(W - 1, (int)lround(pt.x * W / v.width))), y = MAX(0, MIN(H - 1, (int)lround(pt.y * H / v.height)));
    int p = (int)lround(MAX(0, MIN(1, pr)) * 65535);
    int16_t a = (int16_t)lround(MAX(-1, MIN(1, tx)) * 32767), c = (int16_t)lround(MAX(-1, MIN(1, ty)) * 32767);
    uint8_t b[12] = {src, btn, x >> 8, x, y >> 8, y, p >> 8, p, (uint16_t)a >> 8, (uint8_t)a, (uint16_t)c >> 8, (uint8_t)c};
    [self send:10 bytes:b len:src == 1 ? 12 : 8];
    if (src != 0) { _curX = x; _curY = y; atomic_store(&_curDirty, 1); }   // Pencil/妙控板：光标立即在本地跟手
}
- (void)scrollDX:(double)dx dy:(double)dy phase:(int)ph {
    CGSize v = self.view.bounds.size;
    int x = (int)lround(dx * W / v.width), y = (int)lround(dy * H / v.height);
    x = MAX(-32768, MIN(32767, x)); y = MAX(-32768, MIN(32767, y));
    uint8_t b[5] = {(uint16_t)x >> 8, (uint8_t)x, (uint16_t)y >> 8, (uint8_t)y, ph};
    [self send:11 bytes:b len:5];
}

- (void)setupInput {
    UIView *v = self.view; v.multipleTouchEnabled = YES;
    NSArray *direct = @[@(UITouchTypeDirect)];
    UITapGestureRecognizer *t1 = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(tap1:)];
    t1.allowedTouchTypes = direct; t1.delegate = (id)self; [v addGestureRecognizer:t1];
    UITapGestureRecognizer *t2 = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(tap2:)];
    t2.numberOfTouchesRequired = 2; t2.allowedTouchTypes = direct; t2.delegate = (id)self; [v addGestureRecognizer:t2];
    if (CONF("gestures", 1)) {   // 多指手势（具体做什么由 Mac 端设置决定）
        UITapGestureRecognizer *dt2 = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(dtap2:)];
        dt2.numberOfTouchesRequired = 2; dt2.numberOfTapsRequired = 2; dt2.allowedTouchTypes = direct; dt2.delegate = (id)self; [v addGestureRecognizer:dt2];
        [t2 requireGestureRecognizerToFail:dt2];   // 双指轻点一下 = 右键；轻点两下 = 智能缩放
        _pin2 = [[UIPinchGestureRecognizer alloc] initWithTarget:self action:@selector(pinch2:)]; _pin2.delegate = (id)self; [v addGestureRecognizer:_pin2];
        _rot2 = [[UIRotationGestureRecognizer alloc] initWithTarget:self action:@selector(rotate2:)]; _rot2.delegate = (id)self; [v addGestureRecognizer:_rot2];
        UIPanGestureRecognizer *p3 = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(pan3:)];
        p3.minimumNumberOfTouches = 3; p3.maximumNumberOfTouches = 3; p3.allowedTouchTypes = direct; p3.delegate = (id)self; [v addGestureRecognizer:p3];
        UIPanGestureRecognizer *p4 = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(pan4:)];
        p4.minimumNumberOfTouches = 4; p4.maximumNumberOfTouches = 5; p4.allowedTouchTypes = direct; p4.delegate = (id)self; [v addGestureRecognizer:p4];
    }
    // 单指按住约 0.3 秒再移动 = 按下左键拖动（拖图标/窗口/框选）；不停顿直接滑 = 滚动
    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(pressDrag:)];
    lp.minimumPressDuration = CONF("holdms", 300) / 1000.0; lp.allowableMovement = 12; lp.allowedTouchTypes = direct; lp.delegate = (id)self;
    [v addGestureRecognizer:lp];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(fingerPan:)];
    pan.allowedTouchTypes = direct; pan.maximumNumberOfTouches = 2; pan.delegate = (id)self; [v addGestureRecognizer:pan]; _pan2 = pan;
    UIPanGestureRecognizer *sc = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(trackpadScroll:)];
    sc.allowedTouchTypes = @[]; sc.allowedScrollTypesMask = UIScrollTypeMaskAll; [v addGestureRecognizer:sc];
    UIHoverGestureRecognizer *hv = [[UIHoverGestureRecognizer alloc] initWithTarget:self action:@selector(hover:)];
    [v addGestureRecognizer:hv];
    [v addInteraction:[[UIPointerInteraction alloc] initWithDelegate:(id)self]];
    UIPencilInteraction *pi = [UIPencilInteraction new]; pi.delegate = (id)self; [v addInteraction:pi];   // 双击笔身
}
/// 防误触：笔贴着屏幕、或刚抬笔不到 0.6 秒时，手指和手掌都不算操作；接触面很大的（手掌）任何时候都不算
#pragma mark - 多指手势
- (void)sendGesture:(int)gid phase:(int)ph value:(double)v {
    int32_t x = (int32_t)lround(v * 10000);
    uint8_t b[6] = {gid, ph, (uint32_t)x >> 24, (uint32_t)x >> 16, (uint32_t)x >> 8, (uint32_t)x};
    [self send:15 bytes:b len:6];
}
/// 捏合/旋转/滚动可以同时识别（和触控板一样）；三、四指手势也要能在双指滚动已经开始后接手
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)a shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)b {
    NSArray *multi = @[[UIPinchGestureRecognizer class], [UIRotationGestureRecognizer class], [UIPanGestureRecognizer class]];
    BOOL ma = NO, mb = NO; for (Class c in multi) { ma |= [a isKindOfClass:c]; mb |= [b isKindOfClass:c]; }
    return ma && mb;
}
- (void)stopScrollForGesture {   // 多指手势一开始，双指滚动就停（避免一边缩放一边乱滚）
    if (!_scrollSuppressed && _pan2.state == UIGestureRecognizerStateChanged) [self scrollDX:0 dy:0 phase:3];
    _scrollSuppressed = YES; _momentum = 0;
}
- (void)pinch2:(UIPinchGestureRecognizer *)g {
    if (g.state == UIGestureRecognizerStateBegan) {
        _lastScale = 1; _pinching = NO;
    } else if (g.state == UIGestureRecognizerStateChanged) {
        if (!_pinching && fabs(g.scale - 1) < 0.04) return;   // 小于 4% 的变化当成滚动，不算捏合
        if (!_pinching) { _pinching = YES; [self stopScrollForGesture];
            [self pointer:0 buttons:0 at:[g locationInView:self.view] pressure:0];   // 光标移到两指中间：缩放以这里为中心
            [self sendGesture:1 phase:1 value:0]; _lastScale = g.scale; return; }
        [self sendGesture:1 phase:2 value:g.scale / _lastScale - 1]; _lastScale = g.scale;
    } else if (_pinching) { [self sendGesture:1 phase:3 value:0]; _pinching = NO; }
}
- (void)rotate2:(UIRotationGestureRecognizer *)g {
    if (g.state == UIGestureRecognizerStateBegan) _lastRot = 0;
    else if (g.state == UIGestureRecognizerStateChanged) {
        if (fabs(g.rotation) < 0.15 && _lastRot == 0) return;   // 转过约 9° 才算旋转
        if (_lastRot == 0) { [self stopScrollForGesture]; [self sendGesture:11 phase:1 value:0]; _lastRot = g.rotation; return; }
        [self sendGesture:11 phase:2 value:g.rotation - _lastRot]; _lastRot = g.rotation;
    } else if (_lastRot != 0) { [self sendGesture:11 phase:3 value:0]; _lastRot = 0; }
}
- (void)dtap2:(UITapGestureRecognizer *)g {
    [self pointer:0 buttons:0 at:[g locationInView:self.view] pressure:0];
    [self sendGesture:2 phase:0 value:0];
}
static CGFloat touchSpread(UIPanGestureRecognizer *g, UIView *v) {   // 各手指到中心的平均距离
    NSUInteger n = g.numberOfTouches; if (!n) return 0;
    CGPoint c = CGPointZero; for (NSUInteger i = 0; i < n; i++) { CGPoint p = [g locationOfTouch:i inView:v]; c.x += p.x / n; c.y += p.y / n; }
    CGFloat d = 0; for (NSUInteger i = 0; i < n; i++) { CGPoint p = [g locationOfTouch:i inView:v]; d += hypot(p.x - c.x, p.y - c.y) / n; }
    return d;
}
- (void)pan3:(UIPanGestureRecognizer *)g {   // 三指：整体移动超过 80pt = 推/扫；手指间距缩到 75% / 张到 135% = 捏合/张开。哪个先到算哪个，每次只触发一个
    if (g.state == UIGestureRecognizerStateBegan) { _fired3 = NO; _spread3 = touchSpread(g, self.view); [self stopScrollForGesture]; return; }
    if (g.state != UIGestureRecognizerStateChanged || _fired3 || g.numberOfTouches < 3) return;
    CGFloat d = touchSpread(g, self.view);
    if (_spread3 > 0 && d / _spread3 < 0.75) { [self sendGesture:12 phase:0 value:0]; _fired3 = YES; return; }
    if (_spread3 > 0 && d / _spread3 > 1.35) { [self sendGesture:13 phase:0 value:0]; _fired3 = YES; return; }
    CGPoint t = [g translationInView:self.view];
    if (hypot(t.x, t.y) < 80) return;
    int gid = fabs(t.y) > fabs(t.x) ? (t.y < 0 ? 5 : 6) : (t.x < 0 ? 7 : 8);
    [self sendGesture:gid phase:0 value:0]; _fired3 = YES;
}
- (void)pan4:(UIPanGestureRecognizer *)g {   // 四指：手指间距缩小到 75% = 捏合，张开到 135% = 张开
    NSUInteger n = g.numberOfTouches; if (n < 4) { if (g.state >= UIGestureRecognizerStateEnded) _fired4 = NO; return; }
    CGPoint c = CGPointZero; for (NSUInteger i = 0; i < n; i++) { CGPoint p = [g locationOfTouch:i inView:self.view]; c.x += p.x / n; c.y += p.y / n; }
    CGFloat d = 0; for (NSUInteger i = 0; i < n; i++) { CGPoint p = [g locationOfTouch:i inView:self.view]; d += hypot(p.x - c.x, p.y - c.y) / n; }
    if (g.state == UIGestureRecognizerStateBegan) { _spread0 = d; _fired4 = NO; [self stopScrollForGesture]; return; }
    if (_fired4 || _spread0 <= 0) return;
    if (d / _spread0 < 0.75) { [self sendGesture:9 phase:0 value:0]; _fired4 = YES; }
    else if (d / _spread0 > 1.35) { [self sendGesture:10 phase:0 value:0]; _fired4 = YES; }
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldReceiveTouch:(UITouch *)t {
    if (t.type != UITouchTypeDirect) return YES;
    if (CONF("palm", 1) == 0) return YES;
    if (_penDown || CACurrentMediaTime() - _penUpT < 0.6) return NO;
    if (t.majorRadius > CONF("palmradius", 35)) return NO;
    return YES;
}
/// 双击笔身：跟随 iPad 设置里 Apple Pencil 的"双击"选项——"切换到橡皮擦"就切笔尖/橡皮擦，其他选项当作撤销（⌘Z），"关闭"就不做事
- (void)pencilInteractionDidTap:(UIPencilInteraction *)i {
    int mode = CONF("pencildoubletap", 0);   // 0 跟随系统，1 橡皮擦，2 撤销，3 关闭
    if (!mode) { UIPencilPreferredAction a = UIPencilInteraction.preferredTapAction;
        mode = a == UIPencilPreferredActionSwitchEraser ? 1 : a == UIPencilPreferredActionIgnore ? 3 : 2; }
    if (mode == 1) {
        _eraser = !_eraser;
        if (_penProx) { uint8_t lv[2] = {0, _eraser ? 1 : 3}; [self send:14 bytes:lv len:2]; uint8_t en[2] = {1, _eraser ? 3 : 1}; [self send:14 bytes:en len:2]; }
        os_log(L, "pencil double-tap: %{public}s", _eraser ? "eraser" : "pen");
    } else if (mode == 2) {
        uint8_t k[4][3] = {{1, 0, 0xE3}, {1, 0, 0x1D}, {0, 0, 0x1D}, {0, 0, 0xE3}};   // ⌘ 按下、Z 按下、Z 抬起、⌘ 抬起
        for (int j = 0; j < 4; j++) [self send:12 bytes:k[j] len:3];
    }
}
- (UIPointerStyle *)pointerInteraction:(UIPointerInteraction *)i styleForRegion:(UIPointerRegion *)r { return [UIPointerStyle hiddenPointerStyle]; }

- (void)tap1:(UITapGestureRecognizer *)g {
    CGPoint p = [g locationInView:self.view];
    [self pointer:0 buttons:0 at:p pressure:0]; [self pointer:0 buttons:1 at:p pressure:1]; [self pointer:0 buttons:0 at:p pressure:0];
}
- (void)pressDrag:(UILongPressGestureRecognizer *)g {
    CGPoint p = [g locationInView:self.view];
    switch (g.state) {
        case UIGestureRecognizerStateBegan:     // 先把光标移过去，再按下
            [self pointer:0 buttons:0 at:p pressure:0]; [self pointer:0 buttons:1 at:p pressure:1];
            [self localCursorAt:p]; break;
        case UIGestureRecognizerStateChanged:
            [self pointer:0 buttons:1 at:p pressure:1]; [self localCursorAt:p]; break;
        default:                                 // 松手 / 被打断：一定要抬起，避免卡住按键
            [self pointer:0 buttons:0 at:p pressure:0]; break;
    }
}
- (void)localCursorAt:(CGPoint)pt {   // 光标立刻在本地跟到手指下（看得到"抓住了"）
    CGSize v = self.view.bounds.size;
    _curX = MAX(0, MIN(W - 1, (int)lround(pt.x * W / v.width))); _curY = MAX(0, MIN(H - 1, (int)lround(pt.y * H / v.height)));
    atomic_store(&_curDirty, 1);
}
- (void)tap2:(UITapGestureRecognizer *)g {
    CGPoint p = [g locationInView:self.view];
    [self pointer:0 buttons:0 at:p pressure:0]; [self pointer:0 buttons:2 at:p pressure:1]; [self pointer:0 buttons:0 at:p pressure:0];
}
- (void)hover:(UIHoverGestureRecognizer *)g {
    if (g.state == UIGestureRecognizerStateBegan || g.state == UIGestureRecognizerStateChanged)
        [self pointer:2 buttons:0 at:[g locationInView:self.view] pressure:0];
}
- (void)handlePan:(UIPanGestureRecognizer *)g last:(CGPoint *)last {
    CGPoint t = [g translationInView:self.view];
    if (g.state == UIGestureRecognizerStateBegan) {
        _momentum = 0; *last = CGPointZero;
        if (g.allowedTouchTypes.count) [self pointer:0 buttons:0 at:[g locationInView:self.view] pressure:0];
        [self scrollDX:t.x dy:t.y phase:1]; *last = t;
    } else if (g.state == UIGestureRecognizerStateChanged) {
        [self scrollDX:t.x - last->x dy:t.y - last->y phase:2]; *last = t;
    } else {
        [self scrollDX:0 dy:0 phase:3];
        CGPoint v = [g velocityInView:self.view];
        if (hypot(v.x, v.y) > 150) { _vel = CGPointMake(v.x / 120, v.y / 120); _momentum = 1; }
    }
}
- (void)fingerPan:(UIPanGestureRecognizer *)g {
    if (g.state == UIGestureRecognizerStateBegan) { _scrollSuppressed = NO; _panMaxTouches = 0; }
    _panMaxTouches = MAX(_panMaxTouches, (int)g.numberOfTouches);
    if (g.numberOfTouches > 2) [self stopScrollForGesture];
    if (_scrollSuppressed) { if (g.state >= UIGestureRecognizerStateEnded) _scrollSuppressed = NO; return; }
    if (g.state == UIGestureRecognizerStateEnded && _panMaxTouches == 2 && CONF("gestures", 1)) {   // 双指快速横扫（大半屏、很快、基本水平）= 后退 / 前进
        CGPoint t = [g translationInView:self.view], v = [g velocityInView:self.view];
        if (fabs(t.x) > self.view.bounds.size.width * 0.25 && fabs(t.y) < fabs(t.x) * 0.35 && fabs(v.x) > 700) {
            [self handlePan:g last:&_panLast]; _momentum = 0; [self sendGesture:t.x > 0 ? 3 : 4 phase:0 value:0]; return;
        }
    }
    [self handlePan:g last:&_panLast];
}
- (void)trackpadScroll:(UIPanGestureRecognizer *)g { [self handlePan:g last:&_scrollLast]; }
- (void)momentumTick {   // 在 120Hz displaylink 里模拟惯性
    if (!_momentum) return;
    [self scrollDX:_vel.x dy:_vel.y phase:_momentum == 1 ? 6 : 4];
    _momentum = 2;
    _vel.x *= 0.95; _vel.y *= 0.95;
    if (hypot(_vel.x, _vel.y) < 0.5) { [self scrollDX:0 dy:0 phase:5]; _momentum = 0; }
}

// Pencil 和妙控板点击走 touches（手势只认手指）
- (void)touchesFor:(NSSet<UITouch *> *)ts event:(UIEvent *)e ended:(BOOL)ended {
    for (UITouch *t in ts) {
        if (t.type == UITouchTypePencil) {
            if (!ended && !_penProx) { uint8_t en[2] = {1, _eraser ? 3 : 1}; [self send:14 bytes:en len:2]; _penProx = YES; }   // 告诉 Mac：数位笔进入范围
            _penDown = !ended; if (ended) _penUpT = CACurrentMediaTime();
            NSArray *co = ended ? @[t] : [e coalescedTouchesForTouch:t] ?: @[t];
            for (UITouch *c in co) {
                double m = cos(c.altitudeAngle), az = [c azimuthAngleInView:self.view];   // 倾斜程度（竖直 0，平躺 1）和方向
                [self pointer:1 buttons:ended ? 0 : 1 at:[c locationInView:self.view]
                     pressure:ended ? 0 : (c.maximumPossibleForce > 0 ? c.force / c.maximumPossibleForce : 1) tiltX:m * cos(az) tiltY:m * sin(az)];
            }
            if (ended) {   // 抬笔 1 秒内没再落笔 → 告诉 Mac 笔离开范围
                int g = ++_penGen;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1e9)), dispatch_get_main_queue(), ^{
                    if (g != self->_penGen || self->_penDown || !self->_penProx) return;
                    uint8_t lv[2] = {0, self->_eraser ? 3 : 1}; [self send:14 bytes:lv len:2]; self->_penProx = NO;
                });
            }
        } else if (t.type == UITouchTypeIndirectPointer) {
            int b = 0;
            if (!ended) { UIEventButtonMask m = e.buttonMask; b = (m & UIEventButtonMaskPrimary ? 1 : 0) | (m & UIEventButtonMaskSecondary ? 2 : 0); if (!b) b = 1; }
            [self pointer:2 buttons:b at:[t locationInView:self.view] pressure:b ? 1 : 0];
        }
    }
}
- (void)touchesBegan:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e { [self touchesFor:t event:e ended:NO]; }
- (void)touchesMoved:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e { [self touchesFor:t event:e ended:NO]; }
- (void)touchesEnded:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e { [self touchesFor:t event:e ended:YES]; }
- (void)touchesCancelled:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e { [self touchesFor:t event:e ended:YES]; }

// 键盘：原样转发 HID usage
- (BOOL)canBecomeFirstResponder { return YES; }
- (void)viewDidAppear:(BOOL)a { [super viewDidAppear:a]; [self becomeFirstResponder]; }
- (void)keys:(NSSet<UIPress *> *)ps down:(BOOL)down {
    for (UIPress *p in ps) if (p.key) { uint16_t u = (uint16_t)p.key.keyCode; uint8_t b[3] = {down, u >> 8, u}; [self send:12 bytes:b len:3]; }
}
- (void)pressesBegan:(NSSet<UIPress *> *)p withEvent:(UIPressesEvent *)e { [self keys:p down:YES]; }
- (void)pressesEnded:(NSSet<UIPress *> *)p withEvent:(UIPressesEvent *)e { [self keys:p down:NO]; }
- (void)pressesCancelled:(NSSet<UIPress *> *)p withEvent:(UIPressesEvent *)e { [self keys:p down:NO]; }
@end


@interface App : UIResponder <UIApplicationDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
// 主线程看门狗：主线程 >300ms 无响应时，沿帧指针链打印它的调用栈（定位卡死）
static uint64_t frameHash(const uint8_t *buf, size_t bpr, int w, int h) {
    uint64_t acc = 0;
    for (int y = 0; y < h; y++) { const uint64_t *q = (const uint64_t *)(buf + (size_t)y * bpr); uint32_t a = y, b = ~y;
        for (int i = 0; i < w / 2; i += 2) { a = __crc32cd(a, q[i]); b = __crc32cd(b, q[i + 1]); }
        acc = acc * 0x100000001B3ull ^ (((uint64_t)a << 32) | b); }
    return acc;
}
static mach_port_t gMainThread;
static void dumpMainStack(void) {
    thread_suspend(gMainThread);
    arm_thread_state64_t st; mach_msg_type_number_t cnt = ARM_THREAD_STATE64_COUNT;
    if (thread_get_state(gMainThread, ARM_THREAD_STATE64, (thread_state_t)&st, &cnt) == KERN_SUCCESS) {
        uintptr_t pcs[24]; int n = 0;
        pcs[n++] = (uintptr_t)__darwin_arm_thread_state64_get_pc(st);
        pcs[n++] = (uintptr_t)__darwin_arm_thread_state64_get_lr(st);
        uintptr_t *fp = (uintptr_t *)__darwin_arm_thread_state64_get_fp(st);
        while (fp && n < 24) { uintptr_t ret = fp[1]; if (!ret) break; pcs[n++] = ret & 0x0000000FFFFFFFFFull; fp = (uintptr_t *)fp[0]; }
        thread_resume(gMainThread);
        for (int i = 0; i < n; i++) { Dl_info di; const char *sym = "?", *img = "?";
            if (dladdr((void *)(pcs[i] & 0x0000000FFFFFFFFFull), &di)) { sym = di.dli_sname ?: "?"; img = di.dli_fname ? strrchr(di.dli_fname, '/') + 1 : "?"; }
            os_log(L, "MAINSTACK %d %{public}s %{public}s", i, img, sym); }
    } else thread_resume(gMainThread);
}
// 崩溃记录：致命信号时把信号和当前线程调用栈写进系统日志
#include <execinfo.h>
static void fatalHandler(int sig, siginfo_t *info, void *uc) {
    void *bt[32]; int n = backtrace(bt, 32);
    os_log_fault(L, "FATAL signal %d addr %p", sig, info ? info->si_addr : NULL);
    for (int i = 0; i < n; i++) { Dl_info di; const char *sym = "?", *img = "?";
        if (dladdr(bt[i], &di)) { sym = di.dli_sname ?: "?"; img = di.dli_fname ? strrchr(di.dli_fname, '/') + 1 : "?"; }
        os_log_fault(L, "FATALSTACK %d %{public}s %{public}s", i, img, sym); }
    signal(sig, SIG_DFL); raise(sig);
}
static void installCrashLogger(void) {
    struct sigaction sa = {0}; sa.sa_sigaction = fatalHandler; sa.sa_flags = SA_SIGINFO;
    int sigs[] = {SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGABRT, SIGTRAP, SIGPIPE};
    for (unsigned i = 0; i < sizeof sigs / sizeof *sigs; i++) sigaction(sigs[i], &sa, NULL);
}
static void startMainWatchdog(void) {
    gMainThread = mach_thread_self();
    [NSThread detachNewThreadWithBlock:^{
        while (1) { @autoreleasepool {   // 每轮用完的临时对象立即释放（之前不释放：每帧的数据和 GPU 命令一直堆着，几分钟涨到 1GB+，被系统结束）
            __block volatile int pong = 0;
            dispatch_async(dispatch_get_main_queue(), ^{ pong = 1; });
            usleep(300000);
            if (!pong) { os_log(L, "MAIN STALL >300ms"); dumpMainStack(); while (!pong) usleep(50000); }
        } }
    }];
}

@implementation App
- (BOOL)application:(UIApplication *)a didFinishLaunchingWithOptions:(NSDictionary *)o {
    L = os_log_create("com.ipadbook.padview", "main");
    {   // 关掉系统对本进程的"CPU 唤醒次数"监控（120Hz 上屏 + 网络线程本来就会频繁唤醒；越狱下以 root 能力生效）
        struct { uint32_t wm_flags; int32_t wm_rate; } wm = {0x02 /* WAKEMON_DISABLE */, 0};
        extern int proc_rlimit_control(pid_t pid, int flavor, void *arg);
        int r = proc_rlimit_control(getpid(), 0x1 /* RLIMIT_WAKEUPS_MONITOR */, &wm);
        os_log(L, "wakeups monitor disable: %d", r);
    }
    startMainWatchdog();
    installCrashLogger();
    a.idleTimerDisabled = YES;
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.rootViewController = [VC new];
    [self.window makeKeyAndVisible];
    return YES;
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(App.class)); }
}
