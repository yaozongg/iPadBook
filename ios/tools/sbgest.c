// sbgest get|on|off：读/改 iPad 的"多指系统手势"开关（SpringBoard 的 SBUseSystemGestures，mobile 用户）
#include <CoreFoundation/CoreFoundation.h>
#include <stdio.h>
#include <string.h>
int main(int c, char **v) {
  CFStringRef key = CFSTR("SBUseSystemGestures"), dom = CFSTR("com.apple.springboard"), user = CFSTR("mobile");
  if (c > 1 && (!strcmp(v[1], "on") || !strcmp(v[1], "off"))) {
    CFPreferencesSetValue(key, !strcmp(v[1], "on") ? kCFBooleanTrue : kCFBooleanFalse, dom, user, kCFPreferencesAnyHost);
    CFPreferencesSynchronize(dom, user, kCFPreferencesAnyHost);
  }
  CFPropertyListRef x = CFPreferencesCopyValue(key, dom, user, kCFPreferencesAnyHost);
  printf("SBUseSystemGestures = %s\n", !x ? "（未设置，默认开）" : CFBooleanGetValue(x) ? "开" : "关"); if (x) CFRelease(x);
}
