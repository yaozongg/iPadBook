#!/bin/zsh
# 测试台：独立测试虚拟屏 + 本机模拟接收端 + 弱网模拟；拖窗口 N 秒后做无损收敛校验
TB=~/Documents/Scripts/padlink/testbench; HOSTBIN=~/Documents/Scripts/padlink/host/PadTile.layer; S=/private/tmp/claude-501/s/188639818666/scratchpad
SECS=${SECS:-10}
pkill -f "PadTile.layer" 2>/dev/null; pkill -x PadRecv 2>/dev/null; sleep 1
NOAUDIO=1 PADTEST=1 GOP=${GOP:-12} $HOSTBIN > $TB/host.log 2>&1 &
HP=$!; sleep 4
D=$(grep -oE 'virtual display [0-9]+' $TB/host.log | head -1 | grep -oE '[0-9]+$'); print "测试虚拟屏 $D"
$TB/PadRecv $D > $TB/recv.log 2>&1 &
RP=$!; sleep 4
grep -E "link up" $TB/host.log | tail -1 | cut -c20-
(NOCURSOR=1 HOLD=8 swift $S/drag.swift $D $SECS >/dev/null 2>&1 &)
sleep $((SECS + 1 + 2)); kill -USR1 $RP; sleep 3; kill -USR1 $RP; sleep 3   # 停下 2 秒、5 秒各校验一次
print "== 发送端（测试 PadHost）"; grep -E "captured|运动区域|区域编码器" $TB/host.log | tail -6 | cut -c20-260
print "== 接收端"; grep -E "^\[recv\] 无损帧" $TB/recv.log | head -$((SECS + 6)) | tail -$((SECS + 1)) | cut -c8-200
grep -E "收敛校验|不一致的块" $TB/recv.log | tail -4 | cut -c1-400
print "== 发送端运动区域日志"; grep -E "运动区域结束|区域编码器" $TB/host.log | tail -4
kill $HP $RP 2>/dev/null
