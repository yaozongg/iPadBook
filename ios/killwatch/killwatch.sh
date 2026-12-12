#!/var/jb/usr/bin/zsh
# 常驻：记录与我们进程相关的退出/强杀/内存回收日志
export PATH=/var/jb/usr/bin:/var/jb/bin:/usr/bin:/bin
exec oslog --info 2>/dev/null | grep -a --line-buffered -iE "com\.ipadbook|padctl|PadView\[|SIGKILL|memorystatus|jetsam.*kill|killing|termination|sent by" | grep -a --line-buffered -v -E "present [0-9]|wifid|cursor-only|stages|symptomsd" >> /var/jb/var/log/killwatch.log
