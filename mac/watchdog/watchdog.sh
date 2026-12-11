#!/bin/zsh
# watchdog — 每 20 秒巡检一次（LaunchAgent），卡死就重启，新版本连续崩溃就回滚到 padlink/good 里的可用版本
U=$(id -u); S=$HOME/Documents/Scripts
LOG=$S/watchdog/watchdog.log; ST=$S/watchdog/state; mkdir -p $ST
log() { print -r -- "$(date '+%m-%d %H:%M:%S') $*" >> $LOG; }
[[ -f $LOG && $(stat -f %z $LOG) -gt 1000000 ]] && mv $LOG $LOG.1
age() { [[ -e $1 ]] && echo $(( $(date +%s) - $(stat -f %m $1) )) || echo 99999; }
IPADSSH=(ssh -i $HOME/.ssh/jb_ed25519 -o BatchMode=yes -o ConnectTimeout=3 -o HostKeyAlias=ipadbook-ipad
         -o ProxyCommand="python3 -I $S/mackbd/usbmux_proxy.py ${IPADBOOK_UDID:-any} 22" root@usb)

# 1) MacKBD：state 每 2 秒写一次
if (( $(age $S/mackbd/state) > 20 )); then
  log "MacKBD 状态 $(age $S/mackbd/state)s 未更新 → 重启"; launchctl kickstart -k gui/$U/com.ipadbook.mackbd
fi

# 2) 内屏守护：开关文件存在却发现内屏亮着，连续两次 → 重启守护
if [[ -e $S/headless/disable ]] && $S/headless/dispctl status 2>/dev/null | grep -q 'builtin=on'; then
  if [[ -e $ST/builtin_on ]]; then log "内屏连续两次处于开启 → 重启 headless 守护"; launchctl kickstart -k gui/$U/com.ipadbook.headless; rm -f $ST/builtin_on
  else touch $ST/builtin_on; fi
else rm -f $ST/builtin_on; fi

# 3) PadHost：只在"应该开着"时管
if [[ -e $S/padlink/host/padhost.want ]]; then
  if pgrep -x PadHost >/dev/null; then
    if (( $(age $S/padlink/host/padhost.log) > 15 )); then log "PadHost 日志 $(age $S/padlink/host/padhost.log)s 未更新 → 判定卡死，重启"; launchctl kickstart -k gui/$U/com.ipadbook.padhost; fi
    # 连不上 iPad 超过 30 秒 → 在 iPad 上拉起 PadView
    if tail -1 $S/padlink/host/padhost.log | grep -q '^.\{19\}-:'; then
      if [[ -e $ST/nolink ]] && (( $(age $ST/nolink) > 30 )); then
        log "PadHost 30s 连不上 iPad → 拉起 PadView"; $IPADSSH '/var/jb/usr/bin/uiopen --bundleid com.ipadbook.padview' >/dev/null 2>&1; rm -f $ST/nolink
      else [[ -e $ST/nolink ]] || touch $ST/nolink; fi
    else rm -f $ST/nolink; fi
  else
    # 应该开着却没进程。只有"非正常退出"才算崩溃（exit 0 = 正常停止，包括我手动重启；exit 3 = 缺权限，回滚没用）
    code=$(launchctl print gui/$U/com.ipadbook.padhost 2>/dev/null | awk -F'= ' '/last exit code/{print $2; exit}')
    if [[ -n $code && $code != 0 && $code != 3 ]]; then
      print $(date +%s) >> $ST/padhost_crashes
      recent=$(awk -v now=$(date +%s) 'now-$1<600' $ST/padhost_crashes | wc -l | tr -d ' ')
      log "PadHost 异常退出（代码 $code，10 分钟内第 $recent 次）→ 拉起"
      good=$S/padlink/good/PadHost
      if (( recent >= 3 )) && ! cmp -s $good $S/padlink/host/PadHost && codesign -dv $good 2>&1 | grep -q 'Identifier=com.ipadbook.padhost'; then
        cp $S/padlink/host/PadHost $S/padlink/host/PadHost.bad-$(date +%H%M%S); cp $good $S/padlink/host/PadHost
        codesign -s - -f -i com.ipadbook.padhost -r='designated => identifier "com.ipadbook.padhost"' $S/padlink/host/PadHost 2>/dev/null
        log "PadHost 连续崩溃 → 已回滚到 good 版本（已用固定身份签名，权限不丢）"; : > $ST/padhost_crashes
      fi
    elif [[ $code == 3 ]]; then
      log "PadHost 缺少 屏幕录制/辅助功能 权限（退出码 3）→ 需要人工授权，不回滚"
    fi
    launchctl kickstart gui/$U/com.ipadbook.padhost
  fi
fi
exit 0
