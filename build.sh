#!/bin/zsh
# 编译全部组件到 build/。iOS 部分需要 iPhoneOS SDK：IOS_SDK=/path/to/iPhoneOS16.5.sdk ./build.sh
set -e
cd ${0:A:h}; mkdir -p build
SIGN() { codesign -s - -f -i $1 -r="designated => identifier \"$1\"" $2 2>/dev/null; }   # 固定身份签名：重编后屏幕录制/辅助功能权限不丢

echo "== Mac"
# PadHost 以 App 包运行（Info.plist 里有「录制系统音频」说明）：不要把 Info.plist 嵌进单独的可执行文件，那样会让已有的屏幕录制授权失效
mkdir -p build/PadHost.app/Contents/MacOS; cp mac/host/Info.plist build/PadHost.app/Contents/
clang -mmacosx-version-min=14.2 -fobjc-arc -O3 -Wno-deprecated-declarations -Wno-four-char-constants -framework Foundation -framework AppKit -framework CoreGraphics -framework IOSurface \
  -framework ApplicationServices -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework Accelerate -framework Network -framework CoreAudio -lcompression \
  mac/host/PadTile.m -o build/PadHost.app/Contents/MacOS/PadHost && SIGN com.ipadbook.padhost build/PadHost.app
swiftc -O mac/mackbd/MacKBD.swift -o build/MacKBD && SIGN com.ipadbook.mackbd build/MacKBD
clang -fobjc-arc -O2 -framework Foundation -framework Network mac/mackbd/awdlpipe.m -o build/awdlpipe   # 没有 USB、也没有家里网络时，键鼠/控制通道经 AWDL 直连
clang -fobjc-arc -O2 -framework Foundation -framework AppKit -framework CoreGraphics -framework IOKit mac/headless/dispctl.m -o build/dispctl
# 系统设置面板：装到 ~/Library/PreferencePanes 后，系统设置侧栏底部出现"iPadBook"（触控页：多指手势自定义）
mkdir -p build/iPadBook.prefPane/Contents/{MacOS,Resources}
cp mac/prefpane/Info.plist build/iPadBook.prefPane/Contents/; cp branding/iPadBook.icns build/iPadBook.prefPane/Contents/Resources/
clang -fobjc-arc -bundle -Wno-deprecated-declarations -framework PreferencePanes -framework AppKit mac/prefpane/iPadBookPane.m -o build/iPadBook.prefPane/Contents/MacOS/iPadBook && codesign -s - -f --deep build/iPadBook.prefPane 2>/dev/null
clang -fobjc-arc -O2 -framework Foundation -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework CoreGraphics \
  -framework IOSurface -framework Accelerate -lcompression testbench/PadRecv.m -o build/PadRecv

if [[ -n "$IOS_SDK" ]]; then
  echo "== iPad"
  IOS=(-target arm64-apple-ios15.0 -isysroot $IOS_SDK)
  mkdir -p build/PadView.app
  clang $IOS -mcpu=apple-a12 -fobjc-arc -O3 -framework UIKit -framework Metal -framework QuartzCore -framework CoreGraphics \
    -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework AVFoundation -framework MediaPlayer -lcompression ios/PadView/PadView.m -o build/PadView.app/PadView
  cp ios/PadView/Info.plist ios/PadView/icons/*.png build/PadView.app/
  clang $IOS -O2 ios/padctl/padctl.c -framework CoreFoundation -o build/padctl
  clang $IOS -O2 ios/awdlrelay/awdlrelay.c -o build/awdlrelay   # iPad 上的 AWDL 中转（ldid -Sios/awdlrelay/awdlrelay.ent）
  clang $IOS -O2 ios/tools/memtop.c -o build/memtop
  clang $IOS -O2 ios/tools/sbgest.c -framework CoreFoundation -o build/sbgest
  clang $IOS -O2 ios/keytap/keytap.c -framework IOKit -framework CoreFoundation -o build/keytap
  echo "（在 iPad 上用 ldid -S<ent> 签名后安装，见 README）"
else
  echo "== 跳过 iPad 部分（未设置 IOS_SDK）"
fi
ls build
