// Headphone Control - native macOS shell: WKWebView UI + shared engine.
#import <Cocoa/Cocoa.h>
#import <WebKit/WebKit.h>
#include "engine.hpp"

// ---------------------------------------------------------------------------------------------------------------
// App
// ---------------------------------------------------------------------------------------------------------------
@interface AppDelegate : NSObject <NSApplicationDelegate, WKScriptMessageHandler, NSWindowDelegate>
@property(strong) NSWindow* window;
@property(strong) WKWebView* web;
@property(strong) NSTimer* timer;
@property(strong) WKWebView* mini;
@property(strong) NSStatusItem* status;
@property(strong) NSPopover* pop;
@end

static Engine gEngine;
static std::string gLastJSON;
static double gLastPush = 0;

@implementation AppDelegate
- (void)applicationDidFinishLaunching:(NSNotification*)n
{
    NSRect frame = NSMakeRect(0, 0, 1040, 800);
    self.window = [[NSWindow alloc] initWithContentRect:frame
                                              styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable | NSWindowStyleMaskFullSizeContentView
                                                backing:NSBackingStoreBuffered defer:NO];
    self.window.titlebarAppearsTransparent = YES;
    self.window.titleVisibility = NSWindowTitleHidden;
    self.window.movableByWindowBackground = YES;
    self.window.backgroundColor = [NSColor colorWithRed:0.04 green:0.04 blue:0.07 alpha:1];
    self.window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    self.window.minSize = NSMakeSize(420, 560);
    self.window.delegate = self;
    [self.window setFrameAutosaveName:@"MainWindow"];
    [self.window center];

    WKWebViewConfiguration* cfg = [[WKWebViewConfiguration alloc] init];
    [cfg.userContentController addScriptMessageHandler:self name:@"mdr"];
    self.web = [[WKWebView alloc] initWithFrame:frame configuration:cfg];
    self.web.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [self.web setValue:@NO forKey:@"drawsBackground"];
    self.window.contentView = self.web;
    NSURL* ui = [[NSBundle mainBundle] URLForResource:@"ui" withExtension:@"html"];
    [self.web loadFileURL:ui allowingReadAccessToURL:[ui URLByDeletingLastPathComponent]];
    [self.window makeKeyAndOrderFront:nil];

    // Menu bar control panel
    WKWebViewConfiguration* cfg2 = [[WKWebViewConfiguration alloc] init];
    [cfg2.userContentController addScriptMessageHandler:self name:@"mdr"];
    self.mini = [[WKWebView alloc] initWithFrame:NSMakeRect(0, 0, 420, 640) configuration:cfg2];
    [self.mini setValue:@NO forKey:@"drawsBackground"];
    NSURL* mu = [NSURL URLWithString:[ui.absoluteString stringByAppendingString:@"?mini"]];
    [self.mini loadFileURL:mu allowingReadAccessToURL:[ui URLByDeletingLastPathComponent]];
    NSViewController* vc = [[NSViewController alloc] init];
    vc.view = self.mini;
    self.pop = [[NSPopover alloc] init];
    self.pop.contentViewController = vc;
    self.pop.contentSize = NSMakeSize(420, 640);
    self.pop.behavior = NSPopoverBehaviorTransient;
    self.pop.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    self.status = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    NSImage* ic = [NSImage imageWithSystemSymbolName:@"headphones" accessibilityDescription:@"Headphones"];
    self.status.button.image = ic;
    self.status.button.target = self;
    self.status.button.action = @selector(togglePop:);

    gEngine.Start();
    self.timer = [NSTimer timerWithTimeInterval:0.02 target:self selector:@selector(tick) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:self.timer forMode:NSRunLoopCommonModes];
}
- (void)togglePop:(id)sender
{
    if (self.pop.shown) [self.pop close];
    else { [self.pop showRelativeToRect:self.status.button.bounds ofView:self.status.button preferredEdge:NSRectEdgeMinY]; [NSApp activateIgnoringOtherApps:YES]; }
}
- (BOOL)applicationShouldHandleReopen:(NSApplication*)app hasVisibleWindows:(BOOL)flag
{
    [self.window makeKeyAndOrderFront:nil];
    return YES;
}
- (void)tick
{
    gEngine.Tick();
    double now = CFAbsoluteTimeGetCurrent();
    if ((gEngine.dirtyUI && now - gLastPush > 0.05) || now - gLastPush > 1.0)
    {
        gEngine.dirtyUI = false; gLastPush = now;
        std::string j = gEngine.StateJSON();
        if (j != gLastJSON)
        {
            gLastJSON = j;
            NSString* js = [NSString stringWithFormat:@"window.onState&&window.onState(%s)", j.c_str()];
            [self.web evaluateJavaScript:js completionHandler:nil];
            [self.mini evaluateJavaScript:js completionHandler:nil];
        }
    }
}
- (void)userContentController:(WKUserContentController*)c didReceiveScriptMessage:(WKScriptMessage*)msg
{
    if ([msg.body isKindOfClass:[NSDictionary class]]) { gEngine.Handle(msg.body); gLastPush = 0; }
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication*)a { return NO; }
- (void)applicationWillTerminate:(NSNotification*)n { gEngine.Teardown(); }
@end

int main(int argc, const char* argv[])
{
    @autoreleasepool
    {
        NSApplication* app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        AppDelegate* d = [[AppDelegate alloc] init];
        app.delegate = d;
        // Minimal menu so Cmd-Q / Cmd-W / Cmd-C work.
        NSMenu* bar = [[NSMenu alloc] init];
        NSMenuItem* appItem = [[NSMenuItem alloc] init]; [bar addItem:appItem];
        NSMenu* appMenu = [[NSMenu alloc] init];
        [appMenu addItemWithTitle:@"Quit Headphone Control" action:@selector(terminate:) keyEquivalent:@"q"];
        appItem.submenu = appMenu;
        NSMenuItem* winItem = [[NSMenuItem alloc] init]; [bar addItem:winItem];
        NSMenu* winMenu = [[NSMenu alloc] initWithTitle:@"Window"];
        [winMenu addItemWithTitle:@"Close" action:@selector(performClose:) keyEquivalent:@"w"];
        [winMenu addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
        winItem.submenu = winMenu;
        app.mainMenu = bar;
        [app activateIgnoringOtherApps:YES];
        [app run];
    }
    return 0;
}
