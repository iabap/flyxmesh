//go:build darwin && cgo

#import <Cocoa/Cocoa.h>
#import <WebKit/WebKit.h>
#include "_cgo_export.h"

static NSString *const clashPartyBundleID = @"party.mihomo.app";

int flyxClashPartyPID(void) {
    @autoreleasepool {
        NSArray<NSRunningApplication *> *apps = [NSRunningApplication runningApplicationsWithBundleIdentifier:clashPartyBundleID];
        return apps.count == 1 ? apps.firstObject.processIdentifier : 0;
    }
}

int flyxQuitClashParty(int pid, const char *bundlePath) {
    @autoreleasepool {
        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        NSString *path = [NSString stringWithUTF8String:bundlePath];
        if (![app.bundleIdentifier isEqualToString:clashPartyBundleID] ||
            ![app.bundleURL.path.stringByResolvingSymlinksInPath isEqualToString:path]) {
            return 0;
        }
        return [app terminate];
    }
}

@interface FlyxDownloadDestination : NSObject
@property(nonatomic, strong) NSURL *directory;
@property(nonatomic, strong) NSURL *temporaryFile;
@property(nonatomic, strong) NSURL *finalFile;
@end

@implementation FlyxDownloadDestination
@end

@interface FlyxDesktop : NSObject <NSApplicationDelegate, NSWindowDelegate, NSPopoverDelegate,
                                  WKUIDelegate, WKNavigationDelegate, WKDownloadDelegate, WKScriptMessageHandler>
@property(nonatomic) uintptr_t handle;
@property(nonatomic, strong) NSURL *controlURL;
@property(nonatomic, strong) NSWindow *window;
@property(nonatomic, strong) WKWebView *mainWebView;
@property(nonatomic, strong) WKWebView *popoverWebView;
@property(nonatomic, strong) NSPopover *popover;
@property(nonatomic, strong) id outsideClickMonitor;
@property(nonatomic, strong) NSStatusItem *statusItem;
@property(nonatomic, strong) NSMenu *trayMenu;
@property(nonatomic) BOOL trayPending;
@property(nonatomic) BOOL stopping;
@property(nonatomic) BOOL popoverVisible;
@property(nonatomic) BOOL mainReady;
@property(nonatomic, copy) NSString *pendingTab;
@property(nonatomic, copy) NSString *theme;
@property(nonatomic, strong) NSMapTable<WKDownload *, FlyxDownloadDestination *> *downloads;
@end

static FlyxDesktop *desktop;
static char appAppearanceContext;

static NSMenuItem *menuItem(NSString *title, SEL action, NSString *key) {
    return [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:key];
}

static NSMenu *addMainMenu(NSMenu *parent, NSString *name) {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:name];
    NSMenuItem *item = menuItem(name, nil, @"");
    [parent addItem:item];
    item.submenu = menu;
    return menu;
}

static void installMainMenu(void) {
    NSMenu *main = [[NSMenu alloc] init];
    NSMenu *app = addMainMenu(main, @"FlyxMesh");
    [app addItem:menuItem(@"隐藏 FlyxMesh", @selector(hide:), @"h")];
    [app addItem:[NSMenuItem separatorItem]];
    [app addItem:menuItem(@"退出 FlyxMesh", @selector(terminate:), @"q")];

    NSMenu *edit = addMainMenu(main, @"编辑");
    [edit addItem:menuItem(@"撤销", @selector(undo:), @"z")];
    NSMenuItem *redo = menuItem(@"重做", @selector(redo:), @"z");
    redo.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
    [edit addItem:redo];
    [edit addItem:[NSMenuItem separatorItem]];
    [edit addItem:menuItem(@"剪切", @selector(cut:), @"x")];
    [edit addItem:menuItem(@"复制", @selector(copy:), @"c")];
    [edit addItem:menuItem(@"粘贴", @selector(paste:), @"v")];
    [edit addItem:menuItem(@"全选", @selector(selectAll:), @"a")];

    NSMenu *window = addMainMenu(main, @"窗口");
    [window addItem:menuItem(@"关闭窗口", @selector(performClose:), @"w")];
    [window addItem:menuItem(@"最小化", @selector(performMiniaturize:), @"m")];
    NSApp.mainMenu = main;
    NSApp.windowsMenu = window;
}

static NSImage *trayIcon(void) {
    NSImage *image = [NSImage imageWithSize:NSMakeSize(18, 18) flipped:NO drawingHandler:^BOOL(NSRect rect) {
        [[NSColor blackColor] setStroke];
        NSBezierPath *waves = [NSBezierPath bezierPath];
        waves.lineWidth = 1.55;
        waves.lineCapStyle = NSLineCapStyleRound;
        for (NSInteger row = 0; row < 3; row++) {
            CGFloat y = 5 + row * 4;
            [waves moveToPoint:NSMakePoint(2, y)];
            [waves curveToPoint:NSMakePoint(9, y)
                   controlPoint1:NSMakePoint(4.5, y + 2.1) controlPoint2:NSMakePoint(6.5, y + 2.1)];
            [waves curveToPoint:NSMakePoint(16, y)
                   controlPoint1:NSMakePoint(11.5, y - 2.1) controlPoint2:NSMakePoint(13.5, y - 2.1)];
        }
        [waves stroke];
        return YES;
    }];
    image.template = YES;
    return image;
}

@implementation FlyxDesktop

- (void)setUpWindowWithTheme:(NSString *)theme {
    self.window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 1040, 700)
                                              styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                        NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                                                backing:NSBackingStoreBuffered defer:NO];
    self.window.title = @"FlyxMesh";
    self.window.minSize = NSMakeSize(680, 520);
    self.window.releasedWhenClosed = NO;
    self.window.delegate = self;
    [self.window center];
    [self applyTheme:theme];

    WKWebViewConfiguration *configuration = [[WKWebViewConfiguration alloc] init];
    configuration.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
    WKWebView *webView = [[WKWebView alloc] initWithFrame:self.window.contentView.bounds
                                         configuration:configuration];
    webView.UIDelegate = self;
    webView.navigationDelegate = self;
    self.window.contentView = webView;
    self.mainWebView = webView;
    [webView loadRequest:[NSURLRequest requestWithURL:self.controlURL]];

    self.downloads = [NSMapTable strongToStrongObjectsMapTable];
}

- (void)applyTheme:(NSString *)theme {
    self.theme = theme;
    NSAppearanceName name = nil;
    if ([theme isEqualToString:@"dark"]) {
        name = NSAppearanceNameDarkAqua;
    } else if ([theme isEqualToString:@"light"]) {
        name = NSAppearanceNameAqua;
    }
    NSAppearance *appearance = name ? [NSAppearance appearanceNamed:name] : nil;
    NSApp.appearance = appearance;
    self.window.appearance = appearance;
    self.popover.appearance = appearance;
    // The status item can pick up a vibrant appearance from the menu bar.
    self.popover.contentViewController.view.appearance = appearance ?: NSApp.effectiveAppearance;
    [self updateMainTheme];
}

- (void)updateMainTheme {
    if (self.mainReady) {
        [self.mainWebView callAsyncJavaScript:@"window.__flyxApplyTheme?.(theme)"
                                    arguments:@{@"theme": self.theme ?: @""} inFrame:nil
                               inContentWorld:WKContentWorld.pageWorld completionHandler:nil];
    }
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change context:(void *)context {
    if (context == &appAppearanceContext) {
        if (self.theme.length == 0) {
            self.popover.contentViewController.view.appearance = NSApp.effectiveAppearance;
        }
        return;
    }
    [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
}

- (void)showWindow {
    [NSApp unhide:nil];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    [NSApp activateIgnoringOtherApps:YES];
#pragma clang diagnostic pop
    if (self.window.miniaturized) {
        [self.window deminiaturize:nil];
    }
    [self.window makeKeyAndOrderFront:nil];
}

- (BOOL)windowShouldClose:(NSWindow *)window {
    [window orderOut:nil];
    return NO;
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)app hasVisibleWindows:(BOOL)visible {
    [self showWindow];
    return NO;
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    goDarwinQuit(self.handle);
    return NSTerminateCancel;
}

- (void)alert:(NSString *)message {
    [self showWindow];
    NSAlert *alert = [[NSAlert alloc] init];
    alert.alertStyle = NSAlertStyleWarning;
    alert.messageText = @"FlyxMesh";
    alert.informativeText = message;
    [alert beginSheetModalForWindow:self.window completionHandler:nil];
}

- (void)setUpTray {
    self.statusItem = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    self.statusItem.button.image = trayIcon();
    self.statusItem.button.toolTip = @"FlyxMesh";
    [self.statusItem.button setAccessibilityLabel:@"FlyxMesh"];
    self.statusItem.button.target = self;
    self.statusItem.button.action = @selector(statusItemClicked:);
    [self.statusItem.button sendActionOn:NSEventMaskLeftMouseDown | NSEventMaskRightMouseUp];
}

- (void)setUpPopover {
    NSSize size = NSMakeSize(372, 560);
    NSVisualEffectView *surface = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, size.width, size.height)];
    surface.material = NSVisualEffectMaterialPopover;
    surface.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    surface.state = NSVisualEffectStateActive;

    WKWebViewConfiguration *configuration = [[WKWebViewConfiguration alloc] init];
    configuration.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
    [configuration.userContentController addScriptMessageHandler:self name:@"flyxNative"];
    self.popoverWebView = [[WKWebView alloc] initWithFrame:surface.bounds configuration:configuration];
    self.popoverWebView.navigationDelegate = self;
    [self.popoverWebView setValue:@NO forKey:@"drawsBackground"];
    self.popoverWebView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [surface addSubview:self.popoverWebView];

    NSViewController *controller = [[NSViewController alloc] init];
    controller.view = surface;
    self.popover = [[NSPopover alloc] init];
    self.popover.contentViewController = controller;
    self.popover.contentSize = size;
    self.popover.behavior = NSPopoverBehaviorTransient;
    self.popover.animates = YES;
    self.popover.delegate = self;
    [NSApp addObserver:self forKeyPath:@"effectiveAppearance" options:0 context:&appAppearanceContext];

    NSURLComponents *url = [NSURLComponents componentsWithURL:self.controlURL resolvingAgainstBaseURL:NO];
    url.path = @"/popover";
    [self.popoverWebView loadRequest:[NSURLRequest requestWithURL:url.URL]];
}

- (void)statusItemClicked:(NSStatusBarButton *)button {
    if (self.stopping || self.trayPending) {
        return;
    }
    NSEvent *event = NSApp.currentEvent;
    if (event.type == NSEventTypeRightMouseUp || (event.modifierFlags & NSEventModifierFlagControl)) {
        [self.popover performClose:nil];
        self.trayPending = YES;
        goDarwinPrepareTray(self.handle);
    } else if (self.popover.shown) {
        [self.popover performClose:nil];
    } else {
        if (!self.popover) {
            [self setUpPopover];
        }
        [self applyTheme:self.theme];
        NSRectEdge edge = button.isFlipped ? NSRectEdgeMaxY : NSRectEdgeMinY;
        [self.popover showRelativeToRect:button.bounds ofView:button preferredEdge:edge];
        [self notifyPopoverVisible:self.popover.shown];
        if (self.popover.shown && !self.outsideClickMonitor) {
            __weak FlyxDesktop *weakSelf = self;
            self.outsideClickMonitor =
                [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown
                                                     handler:^(NSEvent *event) {
                [weakSelf.popover performClose:nil];
            }];
        }
    }
}

- (void)notifyPopoverVisible:(BOOL)visible {
    self.popoverVisible = visible;
    [self.popoverWebView evaluateJavaScript:visible ? @"window.__flyxPopoverVisibility?.(true)"
                                                   : @"window.__flyxPopoverVisibility?.(false)"
                          completionHandler:nil];
}

- (void)stopPopoverUpdates {
    if (self.outsideClickMonitor) {
        [NSEvent removeMonitor:self.outsideClickMonitor];
        self.outsideClickMonitor = nil;
    }
    [self notifyPopoverVisible:NO];
}

- (void)popoverWillClose:(NSNotification *)notification {
    [self stopPopoverUpdates];
}

- (void)popoverDidClose:(NSNotification *)notification {
    if (!self.popover.shown) {
        [self stopPopoverUpdates];
    }
}

- (void)showTrayRunning:(BOOL)running switching:(BOOL)switching {
    if (self.stopping) {
        return;
    }
    NSStatusBarButton *button = self.statusItem.button;
    NSMenu *menu = [[NSMenu alloc] init];
    menu.autoenablesItems = NO;
    NSMenuItem *open = menuItem(@"打开主窗口", @selector(openTrayWindow:), @"");
    NSMenuItem *run = menuItem(switching ? @"代理切换中…" : running ? @"停止代理" : @"启动代理",
                               @selector(runTrayProxy:), @"");
    NSMenuItem *quit = menuItem(@"退出并恢复系统代理", @selector(quitTray:), @"");
    for (NSMenuItem *item in @[open, run, quit]) {
        item.target = self;
    }
    run.enabled = !switching;
    run.representedObject = @(!running);
    [menu addItem:open];
    [menu addItem:run];
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItem:quit];
    self.trayMenu = menu;
    [button highlight:YES];
    NSRect buttonRect = [button.window convertRectToScreen:[button convertRect:button.bounds toView:nil]];
    [NSApp.effectiveAppearance performAsCurrentDrawingAppearance:^{
        [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(NSMinX(buttonRect), NSMinY(buttonRect)) inView:nil];
    }];
    [button highlight:NO];
    self.trayMenu = nil;
    self.trayPending = NO;
}

- (void)openTrayWindow:(NSMenuItem *)item {
    [self showWindow];
}

- (void)runTrayProxy:(NSMenuItem *)item {
    goDarwinSetRunning(self.handle, [item.representedObject boolValue]);
}

- (void)quitTray:(NSMenuItem *)item {
    goDarwinQuit(self.handle);
}

- (BOOL)isControlURL:(NSURL *)url {
    return [url.scheme isEqualToString:@"http"] && [url.host isEqualToString:@"127.0.0.1"] &&
           [url.port isEqual:self.controlURL.port] && url.user == nil && url.password == nil;
}

- (void)activatePendingTab {
    if (!self.mainReady || !self.pendingTab) {
        return;
    }
    [self.mainWebView callAsyncJavaScript:@"window.__flyxActivateTab?.(tab)"
                                arguments:@{@"tab": self.pendingTab} inFrame:nil
                           inContentWorld:WKContentWorld.pageWorld completionHandler:nil];
    self.pendingTab = nil;
}

- (void)userContentController:(WKUserContentController *)controller didReceiveScriptMessage:(WKScriptMessage *)message {
    if (self.stopping || message.webView != self.popoverWebView || ![message.name isEqualToString:@"flyxNative"] ||
        !message.frameInfo.isMainFrame || ![self isControlURL:message.frameInfo.request.URL] ||
        ![message.body isKindOfClass:NSDictionary.class]) {
        return;
    }
    NSDictionary *body = message.body;
    NSString *action = body[@"action"];
    if (![action isKindOfClass:NSString.class]) {
        return;
    }
    if ([action isEqualToString:@"close-popover"]) {
        [self.popover performClose:nil];
    } else if ([action isEqualToString:@"open-main"]) {
        NSArray *tabs = @[@"overview", @"profiles", @"site-probes", @"subscriptions", @"rules", @"logs"];
        if (![tabs containsObject:body[@"tab"] ?: NSNull.null]) {
            return;
        }
        [self.popover performClose:nil];
        self.pendingTab = body[@"tab"];
        [self showWindow];
        [self activatePendingTab];
    }
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    if (webView == self.popoverWebView) {
        [self notifyPopoverVisible:self.popoverVisible];
    } else {
        self.mainReady = YES;
        [self updateMainTheme];
        [self activatePendingTab];
    }
}

- (void)webView:(WKWebView *)webView didStartProvisionalNavigation:(WKNavigation *)navigation {
    if (webView == self.mainWebView) {
        self.mainReady = NO;
    }
}

- (void)webView:(WKWebView *)webView decidePolicyForNavigationAction:(WKNavigationAction *)action
decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
    NSURL *url = action.request.URL;
    BOOL local = [self isControlURL:url];
    if (action.shouldPerformDownload) {
        BOOL localBlob = [url.absoluteString hasPrefix:[NSString stringWithFormat:@"blob:http://127.0.0.1:%@/",
                                                        self.controlURL.port]] &&
                         [self isControlURL:action.sourceFrame.request.URL];
        BOOL allowDownload = webView == self.mainWebView && (local || localBlob);
        decisionHandler(allowDownload ? WKNavigationActionPolicyDownload : WKNavigationActionPolicyCancel);
    } else {
        decisionHandler(local ? WKNavigationActionPolicyAllow : WKNavigationActionPolicyCancel);
    }
}

- (void)webView:(WKWebView *)webView decidePolicyForNavigationResponse:(WKNavigationResponse *)navigation
decisionHandler:(void (^)(WKNavigationResponsePolicy))decisionHandler {
    NSURLResponse *response = navigation.response;
    if (![self isControlURL:response.URL]) {
        decisionHandler(WKNavigationResponsePolicyCancel);
        return;
    }
    NSString *disposition = nil;
    if ([response isKindOfClass:NSHTTPURLResponse.class]) {
        disposition = [(NSHTTPURLResponse *)response valueForHTTPHeaderField:@"Content-Disposition"];
    }
    BOOL attachment = [disposition.lowercaseString hasPrefix:@"attachment"];
    if (attachment || !navigation.canShowMIMEType) {
        decisionHandler(webView == self.mainWebView ? WKNavigationResponsePolicyDownload : WKNavigationResponsePolicyCancel);
    } else {
        decisionHandler(WKNavigationResponsePolicyAllow);
    }
}

- (void)webView:(WKWebView *)webView navigationAction:(WKNavigationAction *)action
didBecomeDownload:(WKDownload *)download {
    download.delegate = self;
}

- (void)webView:(WKWebView *)webView navigationResponse:(WKNavigationResponse *)response
didBecomeDownload:(WKDownload *)download {
    download.delegate = self;
}

- (void)webView:(WKWebView *)webView runOpenPanelWithParameters:(WKOpenPanelParameters *)parameters
initiatedByFrame:(WKFrameInfo *)frame completionHandler:(void (^)(NSArray<NSURL *> *))completionHandler {
    if (![self isControlURL:frame.request.URL]) {
        completionHandler(nil);
        return;
    }
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseDirectories = parameters.allowsDirectories;
    panel.canChooseFiles = !parameters.allowsDirectories;
    panel.allowsMultipleSelection = parameters.allowsMultipleSelection;
    [panel beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse result) {
        completionHandler(result == NSModalResponseOK ? panel.URLs : nil);
    }];
}

- (void)download:(WKDownload *)download willPerformHTTPRedirection:(NSHTTPURLResponse *)response
      newRequest:(NSURLRequest *)request decisionHandler:(void (^)(WKDownloadRedirectPolicy))decisionHandler {
    decisionHandler([self isControlURL:request.URL] ? WKDownloadRedirectPolicyAllow : WKDownloadRedirectPolicyCancel);
}

- (void)download:(WKDownload *)download decideDestinationUsingResponse:(NSURLResponse *)response
suggestedFilename:(NSString *)filename completionHandler:(void (^)(NSURL *))completionHandler {
    NSSavePanel *panel = [NSSavePanel savePanel];
    panel.nameFieldStringValue = filename.lastPathComponent;
    panel.canCreateDirectories = YES;
    [panel beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse result) {
        if (result != NSModalResponseOK) {
            completionHandler(nil);
            return;
        }
        // WebKit requires a fresh path. Stage on the chosen volume so saving
        // over an existing file can wait until the download succeeds.
        NSError *error = nil;
        NSURL *directory = [NSFileManager.defaultManager URLForDirectory:NSItemReplacementDirectory
                                                               inDomain:NSUserDomainMask
                                                      appropriateForURL:panel.URL.URLByDeletingLastPathComponent
                                                                 create:YES error:&error];
        if (!directory) {
            completionHandler(nil);
            [self alert:error.localizedDescription];
            return;
        }
        FlyxDownloadDestination *destination = [[FlyxDownloadDestination alloc] init];
        destination.directory = directory;
        destination.temporaryFile = [directory URLByAppendingPathComponent:@"download"];
        destination.finalFile = panel.URL;
        [self.downloads setObject:destination forKey:download];
        completionHandler(destination.temporaryFile);
    }];
}

- (void)downloadDidFinish:(WKDownload *)download {
    FlyxDownloadDestination *destination = [self.downloads objectForKey:download];
    if (!destination) {
        return;
    }
    NSFileManager *files = NSFileManager.defaultManager;
    NSError *error = nil;
    if ([files setAttributes:@{NSFilePosixPermissions: @0600} ofItemAtPath:destination.temporaryFile.path error:&error]) {
        if ([files fileExistsAtPath:destination.finalFile.path]) {
            [files replaceItemAtURL:destination.finalFile withItemAtURL:destination.temporaryFile
                     backupItemName:nil options:NSFileManagerItemReplacementUsingNewMetadataOnly
                   resultingItemURL:nil error:&error];
        } else {
            [files moveItemAtURL:destination.temporaryFile toURL:destination.finalFile error:&error];
        }
    }
    [self download:download didFailWithError:error resumeData:nil];
}

- (void)download:(WKDownload *)download didFailWithError:(NSError *)error resumeData:(NSData *)resumeData {
    FlyxDownloadDestination *destination = [self.downloads objectForKey:download];
    if (destination) {
        [NSFileManager.defaultManager removeItemAtURL:destination.directory error:nil];
        [self.downloads removeObjectForKey:download];
        if (error) {
            [self alert:error.localizedDescription];
        }
    }
}

- (void)closePopover {
    [self stopPopoverUpdates];
    [self.popover close];
}

- (void)tearDown {
    [self closePopover];
    if (self.popover) {
        [NSApp removeObserver:self forKeyPath:@"effectiveAppearance" context:&appAppearanceContext];
    }
    [self.popoverWebView.configuration.userContentController removeScriptMessageHandlerForName:@"flyxNative"];
    [self.popoverWebView stopLoading];
    for (FlyxDownloadDestination *destination in self.downloads.objectEnumerator) {
        [NSFileManager.defaultManager removeItemAtURL:destination.directory error:nil];
    }
    [NSStatusBar.systemStatusBar removeStatusItem:self.statusItem];
}

@end

void flyxDesktopRun(uintptr_t handle, const char *url, const char *theme, int minimized) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        desktop = [[FlyxDesktop alloc] init];
        desktop.handle = handle;
        desktop.controlURL = [NSURL URLWithString:@(url)];
        NSApp.delegate = desktop;
        installMainMenu();
        [desktop setUpWindowWithTheme:@(theme)];
        [desktop setUpTray];
        [NSApp finishLaunching];
        if (!minimized) {
            [desktop showWindow];
        }
        [NSApp run];
        [desktop tearDown];
        NSApp.delegate = nil;
        desktop = nil;
    }
}

void flyxDesktopShow(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ [desktop showWindow]; });
}

void flyxDesktopSetTheme(const char *theme) {
    @autoreleasepool {
        NSString *value = @(theme);
        dispatch_async(dispatch_get_main_queue(), ^{ [desktop applyTheme:value]; });
    }
}

void flyxDesktopShowTray(int running, int switching) {
    dispatch_async(dispatch_get_main_queue(), ^{ [desktop showTrayRunning:running switching:switching]; });
}

void flyxDesktopAlert(const char *message) {
    @autoreleasepool {
        NSString *text = @(message);
        dispatch_async(dispatch_get_main_queue(), ^{ [desktop alert:text]; });
    }
}

void flyxDesktopStop(void) {
    CFRunLoopRef loop = CFRunLoopGetMain();
    CFRunLoopPerformBlock(loop, kCFRunLoopCommonModes, ^{
        desktop.stopping = YES;
        [desktop closePopover];
        [desktop.trayMenu cancelTracking];
        [NSApp stop:nil];
        NSEvent *wake = [NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint
                                     modifierFlags:0 timestamp:0 windowNumber:0 context:nil
                                           subtype:0 data1:0 data2:0];
        [NSApp postEvent:wake atStart:YES];
    });
    CFRunLoopWakeUp(loop);
}
