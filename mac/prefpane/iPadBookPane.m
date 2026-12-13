// iPadBook 系统设置面板：系统设置侧栏底部的"iPadBook"，"触控"页自定义多指手势
// 设置存于 com.ipadbook.settings：gesturesEnabled（布尔）、gestures（手势 → 动作）。PadHost 每次执行手势时读取，改完立即生效
#import <PreferencePanes/PreferencePanes.h>
#import <AppKit/AppKit.h>

static CFStringRef const kDomain = CFSTR("com.ipadbook.settings");

@interface IPBPane : NSPreferencePane @end
@implementation IPBPane {
    NSMutableDictionary *_map; NSMutableArray *_rows; NSButton *_enable;
}
// 手势：键、名称、说明、可选动作类别（0 单次 1 缩放 2 旋转）
static NSArray *gestures(void) {
    return @[@[@"pinch2", @"双指捏合 / 张开", @"缩小 / 放大", @1],
             @[@"rotate2", @"双指旋转", @"旋转图片、地图", @2],
             @[@"dtap2", @"双指轻点两下", @"", @0],
             @[@"swipe2r", @"双指快速向右扫", @"", @0],
             @[@"swipe2l", @"双指快速向左扫", @"", @0],
             @[@"swipe3u", @"三指向上推", @"", @0],
             @[@"swipe3d", @"三指向下推", @"", @0],
             @[@"swipe3l", @"三指向左扫", @"", @0],
             @[@"swipe3r", @"三指向右扫", @"", @0],
             @[@"pinch3in", @"三指捏合", @"", @0],
             @[@"pinch3out", @"三指张开", @"", @0],
             @[@"pinch4in", @"四指捏合", @"", @0],
             @[@"pinch4out", @"四指张开", @"", @0]];
}
static NSDictionary *defaults(void) {
    return @{@"pinch2": @"zoom", @"dtap2": @"smartzoom", @"swipe2r": @"back", @"swipe2l": @"forward", @"swipe3u": @"missioncontrol", @"swipe3d": @"appwindows",
             @"swipe3l": @"spaceright", @"swipe3r": @"spaceleft", @"pinch4in": @"launchpad", @"pinch4out": @"showdesktop", @"rotate2": @"rotate", @"pinch3in": @"launchpad", @"pinch3out": @"showdesktop"};
}
static NSArray *actions(int kind) {   // [值, 显示名]
    if (kind == 1) return @[@[@"zoom", @"缩放（和触控板一样顺滑）"], @[@"zoomkeys", @"缩放（用 ⌘+ / ⌘− 按键）"], @[@"none", @"不执行"]];
    if (kind == 2) return @[@[@"rotate", @"旋转"], @[@"none", @"不执行"]];
    return @[@[@"smartzoom", @"智能缩放"], @[@"back", @"后退 / 上一张"], @[@"forward", @"前进 / 下一张"], @[@"missioncontrol", @"调度中心"], @[@"appwindows", @"当前应用的所有窗口"],
             @[@"spaceleft", @"切到左边的桌面"], @[@"spaceright", @"切到右边的桌面"], @[@"showdesktop", @"显示桌面"], @[@"launchpad", @"启动台"],
             @[@"key:", @"自定义快捷键…"], @[@"open:", @"打开应用…"], @[@"none", @"不执行"]];
}

- (void)load {
    NSDictionary *m = CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("gestures"), kDomain));
    _map = [defaults() mutableCopy]; if ([m isKindOfClass:NSDictionary.class]) [_map addEntriesFromDictionary:m];
}
- (void)save {
    CFPreferencesSetAppValue(CFSTR("gestures"), (__bridge CFDictionaryRef)_map, kDomain);
    CFPreferencesSetAppValue(CFSTR("gesturesEnabled"), _enable.state == NSControlStateValueOn ? kCFBooleanTrue : kCFBooleanFalse, kDomain);
    CFPreferencesAppSynchronize(kDomain);
}
static NSTextField *label(NSString *s, CGFloat size, NSColor *c) {
    NSTextField *t = [NSTextField wrappingLabelWithString:s]; t.font = [NSFont systemFontOfSize:size]; t.textColor = c; t.selectable = NO; return t;
}

- (NSView *)loadMainView {
    [self load];
    NSView *root = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 640, 600)];
    NSTabView *tabs = [[NSTabView alloc] initWithFrame:root.bounds]; tabs.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    NSTabViewItem *touch = [[NSTabViewItem alloc] initWithIdentifier:@"touch"]; touch.label = @"触控";
    [tabs addTabViewItem:touch]; [root addSubview:tabs];

    NSStackView *col = [NSStackView stackViewWithViews:@[]]; col.orientation = NSUserInterfaceLayoutOrientationVertical; col.alignment = NSLayoutAttributeLeading; col.spacing = 10;
    col.edgeInsets = NSEdgeInsetsMake(16, 20, 16, 20);

    _enable = [NSButton checkboxWithTitle:@"在 iPad 上使用多指手势控制 Mac" target:self action:@selector(toggle:)];
    CFPropertyListRef en = CFPreferencesCopyAppValue(CFSTR("gesturesEnabled"), kDomain);
    _enable.state = (!en || (CFGetTypeID(en) == CFBooleanGetTypeID() && CFBooleanGetValue(en))) ? NSControlStateValueOn : NSControlStateValueOff; if (en) CFRelease(en);
    [col addArrangedSubview:_enable];
    NSTextField *note = label(@"单指点按、拖动，双指滚动、双指轻点（右键）不受影响。「后退 / 前进」在照片、预览里是上一张 / 下一张，在浏览器里是 ⌘[ / ⌘]。三指及以上的手势需要在 iPad 的「设置 → 多任务与手势」里关闭系统手势，否则会被 iPad 自己先处理。改动立即生效。", 11, NSColor.secondaryLabelColor);
    [note.widthAnchor constraintEqualToConstant:580].active = YES; [col addArrangedSubview:note];

    NSGridView *grid = [NSGridView gridViewWithNumberOfColumns:3 rows:0]; grid.rowSpacing = 8; grid.columnSpacing = 12;
    _rows = [NSMutableArray new];
    for (NSArray *g in gestures()) {
        NSString *key = g[0]; int kind = [g[3] intValue];
        NSTextField *name = label(g[1], 13, NSColor.labelColor); [name.widthAnchor constraintEqualToConstant:150].active = YES;
        NSPopUpButton *pop = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO]; [pop.widthAnchor constraintEqualToConstant:230].active = YES;
        for (NSArray *a in actions(kind)) { [pop addItemWithTitle:a[1]]; pop.lastItem.representedObject = a[0]; }
        NSTextField *extra = [NSTextField textFieldWithString:@""]; extra.placeholderString = @"例如 cmd+shift+t"; [extra.widthAnchor constraintEqualToConstant:170].active = YES;
        extra.target = self; extra.action = @selector(extraChanged:); extra.identifier = key; pop.identifier = key; pop.target = self; pop.action = @selector(popChanged:);
        [grid addRowWithViews:@[name, pop, extra]];
        [_rows addObject:@[key, pop, extra]];
        [self showValue:_map[key] pop:pop extra:extra];
    }
    [col addArrangedSubview:grid];
    NSButton *reset = [NSButton buttonWithTitle:@"恢复默认" target:self action:@selector(reset:)];
    [col addArrangedSubview:reset];

    // 「声音」页：无线时由 iPad 播放 Mac 的声音（com.ipadbook.settings / audioToIPad，默认开；PadHost 每秒读一次，改完立即生效）
    NSTabViewItem *snd = [[NSTabViewItem alloc] initWithIdentifier:@"sound"]; snd.label = @"声音"; [tabs addTabViewItem:snd];
    NSStackView *sc = [NSStackView stackViewWithViews:@[]]; sc.orientation = NSUserInterfaceLayoutOrientationVertical; sc.alignment = NSLayoutAttributeLeading; sc.spacing = 10;
    sc.edgeInsets = NSEdgeInsetsMake(16, 20, 16, 20);
    NSButton *au = [NSButton checkboxWithTitle:@"无线时用 iPad 播放 Mac 的声音" target:self action:@selector(audioToggle:)];
    CFPropertyListRef av = CFPreferencesCopyAppValue(CFSTR("audioToIPad"), kDomain);
    au.state = (!av || (CFGetTypeID(av) == CFBooleanGetTypeID() && CFBooleanGetValue(av))) ? NSControlStateValueOn : NSControlStateValueOff; if (av) CFRelease(av);
    [sc addArrangedSubview:au];
    NSTextField *an = label(@"连着家里 Wi‑Fi 或 AWDL 直连、且 iPad 正在显示 Mac 时，Mac 的声音改由 iPad 播放，Mac 喇叭静音；这时 Mac 键盘的音量键调的是 iPad 的音量。插 USB 线或切到 iPad 模式时，声音回到 Mac 喇叭。", 12, NSColor.secondaryLabelColor);
    [an.widthAnchor constraintEqualToConstant:580].active = YES; [sc addArrangedSubview:an];
    NSView *sbox = snd.view ?: [NSView new]; snd.view = sbox;
    sc.translatesAutoresizingMaskIntoConstraints = NO; [sbox addSubview:sc];
    [NSLayoutConstraint activateConstraints:@[[sc.topAnchor constraintEqualToAnchor:sbox.topAnchor], [sc.leadingAnchor constraintEqualToAnchor:sbox.leadingAnchor]]];

    NSView *box = touch.view ?: [NSView new]; touch.view = box;
    col.translatesAutoresizingMaskIntoConstraints = NO; [box addSubview:col];
    [NSLayoutConstraint activateConstraints:@[[col.topAnchor constraintEqualToAnchor:box.topAnchor], [col.leadingAnchor constraintEqualToAnchor:box.leadingAnchor]]];
    self.mainView = root;
    return root;
}
- (void)audioToggle:(NSButton *)b {
    CFPreferencesSetAppValue(CFSTR("audioToIPad"), b.state == NSControlStateValueOn ? kCFBooleanTrue : kCFBooleanFalse, kDomain);
    CFPreferencesAppSynchronize(kDomain);
}
- (void)showValue:(NSString *)v pop:(NSPopUpButton *)pop extra:(NSTextField *)extra {
    NSString *pick = v; if ([v hasPrefix:@"key:"]) pick = @"key:"; else if ([v hasPrefix:@"open:"]) pick = @"open:";
    for (NSMenuItem *it in pop.itemArray) if ([it.representedObject isEqual:pick]) [pop selectItem:it];
    extra.hidden = ![pick isEqual:@"key:"] && ![pick isEqual:@"open:"];
    extra.stringValue = [v hasPrefix:@"key:"] ? [v substringFromIndex:4] : [v hasPrefix:@"open:"] ? [v substringFromIndex:5] : @"";
    extra.placeholderString = [pick isEqual:@"open:"] ? @"应用名，例如 Safari" : @"例如 cmd+shift+t";
}
- (void)popChanged:(NSPopUpButton *)pop {
    NSString *key = pop.identifier, *v = pop.selectedItem.representedObject;
    NSTextField *extra = nil; for (NSArray *r in _rows) if ([r[0] isEqual:key]) extra = r[2];
    if ([v isEqual:@"open:"]) {   // 选一个应用
        NSOpenPanel *op = [NSOpenPanel openPanel]; op.allowedFileTypes = @[@"app"]; op.directoryURL = [NSURL fileURLWithPath:@"/Applications"];
        if ([op runModal] == NSModalResponseOK) v = [@"open:" stringByAppendingString:op.URL.path]; else { [self showValue:_map[key] pop:pop extra:extra]; return; }
    } else if ([v isEqual:@"key:"]) {
        v = [@"key:" stringByAppendingString:extra.stringValue ?: @""];
        extra.hidden = NO; [extra.window makeFirstResponder:extra];
    }
    _map[key] = v; [self showValue:v pop:pop extra:extra]; [self save];
}
- (void)extraChanged:(NSTextField *)f {
    NSString *key = f.identifier, *cur = _map[key];
    if ([cur hasPrefix:@"key:"]) _map[key] = [@"key:" stringByAppendingString:f.stringValue];
    else if ([cur hasPrefix:@"open:"]) _map[key] = [@"open:" stringByAppendingString:f.stringValue];
    [self save];
}
- (void)toggle:(id)s { [self save]; }
- (void)reset:(id)s {
    _map = [defaults() mutableCopy]; for (NSArray *r in _rows) [self showValue:_map[r[0]] pop:r[1] extra:r[2]];
    _enable.state = NSControlStateValueOn; [self save];
}
- (void)didUnselect { [self.mainView.window makeFirstResponder:nil]; [self save]; }   // 离开前把正在输入的快捷键也存上
@end
