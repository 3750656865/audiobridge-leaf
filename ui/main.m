// ============================================================================
//  AudioBridge Leaf —— Cocoa 外壳
//  作用：把命令行内核 abnd-leaf 包成双击即用的 .app
//        1. 启动后自动拉起内核（--auto），无需任何终端操作
//        2. 把内核 stdout/stderr 实时显示在窗口里
//        3. 提供「重新连接 / 断开」按钮，关闭窗口即退出
//  编译：clang -fobjc-arc -framework Cocoa -o AudioBridgeLeaf main.m
// ============================================================================

#import <Cocoa/Cocoa.h>

@interface LeafAppDelegate : NSObject <NSApplicationDelegate, NSWindowDelegate>
@property (nonatomic, strong) NSTask *task;
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) NSTextView *logView;
@property (nonatomic, strong) NSTextField *statusLabel;
@property (nonatomic, strong) NSButton *startBtn;
@property (nonatomic, strong) NSButton *stopBtn;
@end

@implementation LeafAppDelegate

#pragma mark - 日志

- (void)appendLog:(NSString *)text {
    if (text.length == 0) { return; }
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.logView) { return; }
        NSFont *mono = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
        NSDictionary *attrs = @{ NSFontAttributeName: mono,
                                 NSForegroundColorAttributeName: [NSColor labelColor] };
        NSAttributedString *chunk =
            [[NSAttributedString alloc] initWithString:text attributes:attrs];
        NSTextStorage *store = [self.logView textStorage];
        [store appendAttributedString:chunk];

        const NSUInteger kLimit = 200 * 1024;
        if (store.length > kLimit) {
            [store deleteCharactersInRange:NSMakeRange(0, store.length - kLimit)];
        }
        [self.logView scrollRangeToVisible:NSMakeRange(store.length, 0)];
    });
}

- (void)refreshStatusFromChunk:(NSString *)chunk {
    NSString *s = chunk;

    // 链路状态优先级最高：任一端断开都要立刻反映到界面，而不是继续显示"正在播放"
    if ([s rangeOfString:@"[link] DOWN"].location != NSNotFound) {
        self.statusLabel.stringValue =
            @"状态：已断开（另一端 Hub 已停止或不可达），已自动停止播放，等待重连";
        return;
    }
    if ([s rangeOfString:@"[link] UP"].location != NSNotFound) {
        self.statusLabel.stringValue = @"状态：已连接，正在播放（声音走系统默认输出设备）";
        return;
    }

    if ([s rangeOfString:@"输出就绪"].location != NSNotFound ||
        [s rangeOfString:@"正在播放"].location != NSNotFound) {
        self.statusLabel.stringValue = @"状态：已连接，正在播放（声音走系统默认输出设备）";
    } else if ([s rangeOfString:@"命中"].location != NSNotFound ||
               [s rangeOfString:@"发现 Hub:"].location != NSNotFound) {
        self.statusLabel.stringValue = @"状态：已发现 Hub，正在建立音频流…";
    } else if ([s rangeOfString:@"未找到"].location != NSNotFound ||
               [s rangeOfString:@"没找到"].location != NSNotFound ||
               [s rangeOfString:@"失败"].location != NSNotFound) {
        self.statusLabel.stringValue = @"状态：未连上 Hub，请确认 Windows 端已点「开始分发」";
    }
}

#pragma mark - 内核进程

- (void)startKernel:(id)sender {
    if (self.task != nil) { return; }

    NSString *exe = [[NSBundle mainBundle] pathForAuxiliaryExecutable:@"abnd-leaf"];
    if (exe == nil || ![[NSFileManager defaultManager] isExecutableFileAtPath:exe]) {
        [self appendLog:@"[错误] 安装包内的内核程序缺失，请重新下载 dmg 安装。\n"];
        self.statusLabel.stringValue = @"状态：内核缺失";
        return;
    }

    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:exe];
    task.arguments = @[ @"--auto" ];

    NSMutableDictionary *env =
        [[[NSProcessInfo processInfo] environment] mutableCopy];
    env[@"LANG"] = @"zh_CN.UTF-8";
    task.environment = env;

    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    task.standardError = pipe;
    task.standardInput = [NSFileHandle fileHandleWithNullDevice];

    __weak LeafAppDelegate *weakSelf = self;
    task.terminationHandler = ^(NSTask *t) {
        dispatch_async(dispatch_get_main_queue(), ^{
            LeafAppDelegate *me = weakSelf;
            if (!me) { return; }
            [me appendLog:[NSString stringWithFormat:
                @"\n[进程] 内核已退出（code=%d）\n", t.terminationStatus]];
            me.statusLabel.stringValue = @"状态：已停止";
            me.startBtn.enabled = YES;
            me.stopBtn.enabled = NO;
            me.task = nil;
        });
    };

    self.task = task;

    NSFileHandle *reader = pipe.fileHandleForReading;
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(gotData:)
                                                 name:NSFileHandleReadCompletionNotification
                                               object:reader];
    @try {
        [task launch];
    } @catch (NSException *e) {
        [[NSNotificationCenter defaultCenter] removeObserver:self
                                                        name:NSFileHandleReadCompletionNotification
                                                      object:reader];
        [self appendLog:[NSString stringWithFormat:@"[错误] 启动失败：%@\n", e.reason]];
        self.statusLabel.stringValue = @"状态：启动失败";
        self.task = nil;
        return;
    }
    [reader readInBackgroundAndNotify];

    self.startBtn.enabled = NO;
    self.stopBtn.enabled = YES;
    self.statusLabel.stringValue = @"状态：正在自动发现 Hub…";
}

- (void)gotData:(NSNotification *)note {
    NSFileHandle *handle = note.object;
    NSData *data = note.userInfo[NSFileHandleNotificationDataItem];
    if (data.length == 0) { return; }

    NSString *text = [[NSString alloc] initWithData:data
                                           encoding:NSUTF8StringEncoding];
    if (text == nil) {
        text = [[NSString alloc] initWithData:data
                                     encoding:NSISOLatin1StringEncoding];
    }
    [self appendLog:text];
    [self refreshStatusFromChunk:text];
    [handle readInBackgroundAndNotify];
}

- (void)stopKernel:(id)sender {
    if (self.task == nil) { return; }
    [self.task terminate];
    self.statusLabel.stringValue = @"状态：正在停止…";
}

- (void)restartKernel:(id)sender {
    if (self.task == nil) {
        [self startKernel:sender];
        return;
    }
    [self.task terminate];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self startKernel:nil];
    });
}

#pragma mark - 界面

- (void)buildUI {
    NSWindow *win = [[NSWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, 760, 440)
                  styleMask:(NSWindowStyleMaskTitled |
                             NSWindowStyleMaskClosable |
                             NSWindowStyleMaskMiniaturizable |
                             NSWindowStyleMaskResizable)
                    backing:NSBackingStoreBuffered
                      defer:NO];
    win.title = @"AudioBridge Leaf";
    win.minSize = NSMakeSize(600, 340);
    win.delegate = self;
    [win center];
    self.window = win;

    NSView *cv = win.contentView;

    NSTextField *status = [[NSTextField alloc]
        initWithFrame:NSMakeRect(16, 402, 500, 20)];
    status.stringValue = @"状态：待启动";
    status.bezeled = NO;
    status.drawsBackground = NO;
    status.editable = NO;
    status.selectable = NO;
    status.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
    status.autoresizingMask = NSViewMinYMargin;
    [cv addSubview:status];
    self.statusLabel = status;

    NSButton *start = [[NSButton alloc]
        initWithFrame:NSMakeRect(520, 398, 108, 30)];
    start.title = @"重新连接";
    start.bezelStyle = NSBezelStyleRounded;
    start.target = self;
    start.action = @selector(restartKernel:);
    start.autoresizingMask = NSViewMinYMargin | NSViewMinXMargin;
    [cv addSubview:start];
    self.startBtn = start;

    NSButton *stop = [[NSButton alloc]
        initWithFrame:NSMakeRect(636, 398, 108, 30)];
    stop.title = @"断开";
    stop.bezelStyle = NSBezelStyleRounded;
    stop.target = self;
    stop.action = @selector(stopKernel:);
    stop.enabled = NO;
    stop.autoresizingMask = NSViewMinYMargin | NSViewMinXMargin;
    [cv addSubview:stop];
    self.stopBtn = stop;

    NSScrollView *scroll = [[NSScrollView alloc]
        initWithFrame:NSMakeRect(16, 16, 728, 372)];
    scroll.hasVerticalScroller = YES;
    scroll.borderType = NSBezelBorder;
    scroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [cv addSubview:scroll];

    NSTextView *tv = [[NSTextView alloc]
        initWithFrame:scroll.contentView.bounds];
    tv.editable = NO;
    tv.selectable = YES;
    tv.richText = YES;
    tv.verticallyResizable = YES;
    tv.horizontallyResizable = NO;
    tv.textContainerInset = NSMakeSize(8, 8);
    tv.font = [NSFont monospacedSystemFontOfSize:11
                                         weight:NSFontWeightRegular];
    tv.autoresizingMask = NSViewWidthSizable;
    tv.minSize = NSMakeSize(0, scroll.contentView.bounds.size.height);
    tv.maxSize = NSMakeSize(FLT_MAX, FLT_MAX);
    [[tv textContainer] setWidthTracksTextView:YES];
    scroll.documentView = tv;
    self.logView = tv;

    [win makeKeyAndOrderFront:nil];
}

- (void)applicationDidFinishLaunching:(NSNotification *)note {
    [self buildUI];
    [NSApp activateIgnoringOtherApps:YES];
    [self appendLog:@"AudioBridge Leaf 已启动。\n"];
    [self appendLog:@"提示：蓝牙耳机请先在「系统设置 → 声音」里连接好，本程序固定走系统默认输出设备。\n\n"];
    [self startKernel:nil];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)app {
    return YES;
}

- (void)windowWillClose:(NSNotification *)note {
    if (self.task != nil) { [self.task terminate]; }
    [NSApp terminate:nil];
}

- (void)applicationWillTerminate:(NSNotification *)note {
    if (self.task != nil) { [self.task terminate]; }
}

@end

static void InstallMainMenu(void) {
    NSMenu *bar = [[NSMenu alloc] init];
    NSMenuItem *appItem = [[NSMenuItem alloc] init];
    [bar addItem:appItem];

    NSMenu *appMenu = [[NSMenu alloc] init];
    [appMenu addItemWithTitle:@"关于 AudioBridge Leaf"
                       action:@selector(orderFrontStandardAboutPanel:)
                keyEquivalent:@""];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:@"隐藏 AudioBridge Leaf"
                       action:@selector(hide:)
                keyEquivalent:@"h"];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:@"退出 AudioBridge Leaf"
                       action:@selector(terminate:)
                keyEquivalent:@"q"];
    appItem.submenu = appMenu;
    [NSApp setMainMenu:bar];
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        InstallMainMenu();
        LeafAppDelegate *delegate = [[LeafAppDelegate alloc] init];
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
