# iPadBook

把内屏坏掉的 MacBook 变成"无头主机"，让越狱的 iPad Pro 当它的屏幕；MacBook 自带的键盘和触控板同时充当 iPad 的硬件键鼠。iPad 上打开 PadView 就是 Mac，切到别的 App 就是 iPad，全程自动切换。

> 个人项目，与 Apple 无关。用到了 macOS 未公开的接口和越狱的 iPad，仅供学习和自用。

## 效果

| 连接 | 画面 | 帧率上限 | 说明 |
|---|---|---|---|
| USB 有线 | 无损（逐像素一致，Display P3） | 80 fps | 稳定流畅 |
| Wi‑Fi 无线 | 静止/小变化无损；拖窗口、滚动时整屏 HEVC 视频，停下后补回无损 | 60 fps | 可用；延迟受 Wi‑Fi 抖动影响 |

iPad 屏幕始终 120Hz 刷新，光标在 iPad 本地绘制，不受网络延迟影响。

## 硬件与系统

- Mac：Apple Silicon MacBook（开发用 M1 MacBook Air，macOS 14）
- iPad：iPad Pro 12.9 第 3 代，iPadOS 16.3.1，Dopamine 越狱（rootless，`/var/jb`）
- Mac 能通过 SSH 免密登录 iPad 的 root

## 组成

```
mac/
  host/       PadHost：虚拟显示器（2732×2048 @120Hz）+ 截屏 + 压缩发送 + 接收 iPad 输入
  mackbd/     MacKBD：键鼠切换；跟随 iPad 前台 App 自动切 Mac / iPad 模式；⌃⌥⌘I 手动切换
  watchdog/   看门狗：PadHost 卡死或连续崩溃时重启、回滚
  headless/   dispctl：断开坏掉的内屏、不休眠
  launchagents/  上面几个的开机自启配置（把 /Users/YOU 换成自己的路径）
ios/
  PadView/    iPad 端 App：Metal 合成画面、硬件解码视频、本地光标、触摸/长按拖动
  padctl/     iPad 守护进程：上报前台 App，PadView 被系统杀掉后自动拉起
  keytap/     PadView 在前台时接管 iPad 实体键盘（含 Cmd+Tab 等），转给 Mac
testbench/    测试台：在 Mac 上模拟 iPad 接收端和弱 Wi‑Fi，校验逐像素还原与色差
branding/     图标与 logo（SVG 源文件、.icns、菜单栏模板图标）
docs/         设计文档（分层感知同步）
```

## 多指手势与系统设置

- 系统设置侧栏底部多一行"iPadBook"（`build/iPadBook.prefPane` 拷到 `~/Library/PreferencePanes`），"触控"页列出全部手势，每个可选动作：缩放、智能缩放、旋转、后退/前进、调度中心、应用窗口、左右切换桌面、显示桌面、启动台、自定义快捷键、打开应用、不执行；改完立即生效。
- 支持：双指捏合/旋转/轻点两下/快速左右扫，三指上下左右推、三指捏合/张开，四指捏合/张开。
- 缩放、旋转、智能缩放用未公开的 CGEvent 手势事件模拟触控板（只在主显示器上生效），浏览器、照片、地图都能用。
- iPad 的四/五指系统手势会抢走四指捏合：padctl 在 PadView 前台（Mac 模式）时把 SpringBoard 的 `SBUseSystemGestures` 关掉，离开时恢复用户原来的设置。

## Apple Pencil

- 压感、倾斜角都会传给 Mac，按数位板笔处理（Krita、Photoshop、Affinity 等能用压感和倾斜笔刷）。
- 落笔时向 Mac 报告"数位笔进入范围"，抬笔 1 秒后报告离开；绘画软件据此识别笔尖和橡皮擦。
- 双击笔身跟随 iPad 设置里 Apple Pencil 的"双击"选项：切换到橡皮擦 → 笔尖/橡皮擦切换；其他 → 撤销（⌘Z）；关闭 → 不处理。可在 `padview.conf` 用 `pencildoubletap=1/2/3` 固定为橡皮擦/撤销/关闭。
- 防误触：笔贴着屏幕或抬笔 0.6 秒内忽略手指；接触面大于 35pt 的触碰（手掌）一律忽略（`palm=0` 关闭，`palmradius=` 调阈值）。

## 工作原理（简述）

- **画面**：PadHost 用私有的 `CGVirtualDisplay` 建一块虚拟屏，`CGDisplayStream` 截屏；按 128px 分块，只发变了的块（LZ4 / 无线下 LZFSE），能识别滚动和窗口移动，直接让 iPad 挪已有像素。
- **无线运动层**：大面积持续变化时整屏用 M1 硬件 HEVC 编码，走 UDP（异或纠错，不重传，丢了就要关键帧）；停下后按块补回无损。小动画（打字、文字刷新）一直走无损。
- **线路**：自动选择 USB 网卡 > usbmux > 局域网 > AWDL，每 5 秒检查是否有更好的线路。
- **输入**：iPad 的触摸 → Mac 虚拟屏上的鼠标事件；Mac 的键鼠 → iPad 上的虚拟 HID 键盘鼠标。

## 编译

```bash
./build.sh                                        # 只编 Mac 部分
IOS_SDK=/path/to/iPhoneOS16.5.sdk ./build.sh      # 连 iPad 部分一起编
```

iPhoneOS SDK 需自行从 Xcode 获取（不随仓库分发）。

## 安装（概要）

**现成的 iPad 安装包**：在 [Releases](https://github.com/yaozongg/iPadBook/releases) 下载 `PadView.ipa`（已用 `ldid` 带权限签名，需越狱或 TrollStore 安装，iPadOS 15+；画面固定为 2732×2048，只适用于 12.9 寸 iPad Pro 第 3 代及以后）。


1. Mac：把 `build/PadHost`、`build/MacKBD`、`build/dispctl` 放到固定位置，按 `mac/launchagents/` 里的配置装到 `~/Library/LaunchAgents/` 并加载；给 PadHost 屏幕录制权限，给 MacKBD 辅助功能权限。
2. iPad：把 `PadView.app` 拷到 `/var/jb/Applications/`，用 `ldid -SPadView.ent` 签名后 `uicache`；padctl、keytap 按各自的 plist 装成 LaunchDaemon。
3. 局域网里告诉 Mac iPad 的地址（默认找 `iPad.local`）：

```bash
defaults write com.ipadbook.padhost ipadHost 192.168.1.20
```

```bash
defaults write com.ipadbook.mackbd hosts -array 192.168.1.20
```

## 可调参数（`defaults write com.ipadbook.padhost …`）

| 键 | 默认 | 作用 |
|---|---|---|
| `ipadHost` | `iPad.local` | 局域网里 iPad 的地址 |
| `ipadUDID` | 空 | 只连这台 iPad（USB）；空 = USB 上第一台 |
| `fpsWifi` / `fpsUsb` | 60 / 80 | 无线 / 有线画面帧率上限 |
| `fullVideo` | YES | 无线大动作时整屏走视频 |
| `vidMbps` | 40 | 无线视频码率（Mbps）；实测降到 24 延迟无明显改善，画质变差 |
| `wifiSndKB` | 512 | 无线 TCP 发送缓冲（KB） |
| `verify` | NO | 无损校验模式（调试用） |

iPad 端配置在 `/var/jb/etc/padview.conf`（如 `hud=1` 显示帧率）。

## 测试台

```bash
testbench/run.sh
```

开一块测试用虚拟屏和本机模拟接收端，模拟 25MB/s、周期性断流和丢包的 Wi‑Fi，自动拖动窗口，最后逐像素比对接收端画面和真实屏幕，并报告视频画面的色差。

## 有线 / 无线自动切换

- 拔线：Mac 每 0.2 秒查看 USB 网卡的链路状态，断开后约 0.1 秒改走无线；iPad 端在系统临时把 PadView 标成"非活跃"时照常刷新，不冻屏。
- 插线：等 USB 网卡就绪（不抢先用较慢的 usbmux），在无线还在用时把两条 USB 连接预先建好，再瞬间切换（停顿约 0–10ms）。
- 不动手测试：iPad 上用 `testbench/ifctl.c` 开关 USB 网卡模拟插拔。

## 无线：流畅优先（统一播放时钟）

无线时不追求最高帧率和无损，优先保证画面匀、声音不断、声画同步：

- **统一播放时钟**：Mac 给每帧视频、每包声音打时间戳，iPad 统一在「时间戳 + 播放延迟」时播放。播放延迟按最近 3 秒网络抖动的 95 分位自动调整（30–150ms，升得快降得慢），Wi‑Fi 抖动被它吸收，帧间隔均匀，声画用同一个时钟自然对齐。代价是无线下画面整体晚这一点；光标由 iPad 本地绘制，不受影响。
- **自动档位**：iPad 每 2 秒回报卡顿、丢帧、断音和帧间隔，Mac 在 60 帧 / 40Mbps、45 / 28、30 / 18、30 / 10 四档之间调整：变差立刻降一档，连续 10 秒稳定才升一档。`padhost.log` 里的「无线状况」「无线档位」行可以看到。
- **平滑发包**：视频分片按码率的 5 倍匀速发出；整屏关键帧间隔 3 秒（丢包时 iPad 会主动请求关键帧）。
- **解码器自愈**：iPad 锁屏、切后台后系统会作废硬件解码器，发现解码失败就重建并请求关键帧（之前会一直不出视频层）。

## 断线与 AWDL 直连

- iPad 每 0.25 秒发一次心跳，Mac 1.2 秒收不到就换线路（USB → 家里网络 → AWDL），约 3 秒恢复画面。
- 两边都离开路由器时走 AWDL 直连：画面经 Network.framework；键鼠和模式切换经 iPad 上的 `awdlrelay` 中转（Mac 端 `awdlpipe`）。家里网络恢复后自动换回。
- iPad 在家里网络上的地址按名字（`iPad.local`）自动查找，地址变了也能连上。

## 声音、音量、锁屏密码

- **声音**：无线 + Mac 模式时，PadHost 截取 Mac 全部系统声音（macOS 14.2+ 的系统音频截取，无需驱动）并让 Mac 喇叭静音，由 iPad 播放；插 USB 线时用 Mac 喇叭；切到 iPad 模式时 Mac 喇叭静音，只听 iPad 自己的声音。系统设置「iPadBook → 声音」可关闭。
- **音量**：Mac 的音量键照常用，iPad 的系统音量自动跟着 Mac 音量（含静音）变。
- **锁屏密码键盘**：Mac 锁屏时 iPad 右下角出现键盘按钮，用 iPad 系统键盘输入密码；按键用两端共享密钥加密（AES‑256‑CTR + HMAC），防篡改、防重放。密钥需自己生成：`head -c 32 /dev/urandom > padlink/host/keypad.key`，再复制到 iPad 的 `/var/jb/etc/padview.keypad`（属主 mobile，权限 600）。
- PadHost 以 `PadHost.app` 运行：首次需在「隐私与安全性」里给它屏幕录制、辅助功能和系统录音权限。

## iPad 端排查工具（`ios/tools`、`ios/killwatch`）

- `memtop`：按实际内存占用列出进程（曾借此查出 PadView 每帧对象不释放、几分钟涨到 1GB 被系统结束的问题）。
- `sbgest get|on|off`：查看/开关 iPad 的多指系统手势。
- `killwatch`：常驻记录与本项目进程相关的退出、强杀、内存回收日志（含详细级别）。

## 已知问题

- 无线延迟主要来自 Wi‑Fi 本身：macOS 开着 AWDL（隔空投送、通用控制等）时，Wi‑Fi 约每半秒跳一次信道，带来 20–95ms 的延迟尖峰。
- 无线下一次性大面积变化（切换应用、开关大窗口）会卡约半秒到一秒。
- AWDL 点对点直连（没有路由器时）尚未走通：两台设备互相发现不了。
- iPad 端的 killwatch（记录 App 被杀原因）直接部署在设备上，未收录。

## 许可

尚未选定。
