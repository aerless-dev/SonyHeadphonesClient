// Headphone Control - iPhone/iPad shell: WKWebView UI + shared engine (External Accessory transport).
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <MediaPlayer/MediaPlayer.h>
#include "engine.hpp"

static Engine gEngine;
static std::string gLastJSON;
static double gLastPush = 0;

@interface HCController : UIViewController <WKScriptMessageHandler>
@property(strong) WKWebView* web;
@property(strong) NSTimer* timer;
@property(strong) MPVolumeView* volView;
@end

@implementation HCController
- (void)viewDidLoad
{
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.04 green:0.04 blue:0.07 alpha:1];
    WKWebViewConfiguration* cfg = [[WKWebViewConfiguration alloc] init];
    [cfg.userContentController addScriptMessageHandler:self name:@"mdr"];
    self.web = [[WKWebView alloc] initWithFrame:self.view.bounds configuration:cfg];
    self.web.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.web.opaque = NO;
    self.web.backgroundColor = self.view.backgroundColor;
    self.web.scrollView.backgroundColor = self.view.backgroundColor;
    self.web.scrollView.bounces = NO;
    [self.view addSubview:self.web];
    // Hidden system volume control: lets the slider move the phone's volume too (absolute volume).
    self.volView = [[MPVolumeView alloc] initWithFrame:CGRectMake(-2000, -2000, 10, 10)];
    [self.view addSubview:self.volView];
    NSURL* ui = [[NSBundle mainBundle] URLForResource:@"ui" withExtension:@"html"];
    [self.web loadFileURL:ui allowingReadAccessToURL:[ui URLByDeletingLastPathComponent]];
    gEngine.Start();
    self.timer = [NSTimer scheduledTimerWithTimeInterval:0.03 target:self selector:@selector(tick) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:self.timer forMode:NSRunLoopCommonModes];
}
- (UIStatusBarStyle)preferredStatusBarStyle { return UIStatusBarStyleLightContent; }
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
            [self.web evaluateJavaScript:[NSString stringWithFormat:@"window.onState&&window.onState(%s)", j.c_str()] completionHandler:nil];
        }
    }
}
- (void)setPhoneVolume:(float)f
{
    for (UIView* v in self.volView.subviews)
        if ([v isKindOfClass:[UISlider class]]) { [(UISlider*)v setValue:f animated:NO]; [(UISlider*)v sendActionsForControlEvents:UIControlEventTouchUpInside]; }
}
- (void)userContentController:(WKUserContentController*)c didReceiveScriptMessage:(WKScriptMessage*)msg
{
    if (![msg.body isKindOfClass:[NSDictionary class]]) return;
    NSDictionary* m = msg.body;
    if ([m[@"cmd"] isEqualToString:@"volume"])
    {
        int32_t lo = 0, hi = 30;
        gEngine.Value(MDR_VALUE_PLAYBACK_VOLUME_MIN, &lo); gEngine.Value(MDR_VALUE_PLAYBACK_VOLUME_MAX, &hi);
        [self setPhoneVolume:(float)([m[@"value"] intValue] - lo) / (float)std::max(1, (int)(hi - lo))];
    }
    gEngine.Handle(m);
    gLastPush = 0;
}
@end

@interface HCAppDelegate : UIResponder <UIApplicationDelegate>
@property(strong) UIWindow* window;
@end
@implementation HCAppDelegate
- (BOOL)application:(UIApplication*)app didFinishLaunchingWithOptions:(NSDictionary*)o
{
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.rootViewController = [[HCController alloc] init];
    [self.window makeKeyAndVisible];
    return YES;
}
@end

int main(int argc, char* argv[])
{
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass([HCAppDelegate class])); }
}
