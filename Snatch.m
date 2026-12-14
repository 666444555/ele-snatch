// EleSnatch v2.2 — 蜂鸟众包 TrollStore/TrollFools 注入版
// 纯 ObjC，无 substrate 依赖，constructor 启动。
// v1.3: 面板改为 App 窗口子视图（不再用独立 UIWindow），默认折叠成「抢」气泡；
// v1.6: 空列表也点「刷新订单」；补 attributedTitle；HUD 加合格计数。
// v1.7: 刷新只认「刷新订单/刷新列表」并取最靠下的可见控件；兜底先回顶再下拉；日志带控件类与 y。
// v1.8: HUD 直接显示刷新结果；文字找不到时按结构点底部最大 UIControl。
// v1.9: 自绘按钮走手势 target/action 或无障碍元素激活；HUD 显示用的哪条路。
// v2.2: 手势两段匹配（自定义 Tap 类/动作名）；诊断加抢单候选列表。
// v2.1: 识别「接受转单」类按钮；点单走手势兜底。
// v2.0: 复制诊断(视图树+网络)、直接调 VC 刷新方法、无障碍元素激活、放宽距离门槛。

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <math.h>
#import <stdlib.h>
#import <stdarg.h>

static const double kRefreshSec = 0.6;
static const int kJitterMs = 250;
static const double kMinPrice = 3.0;
static const int kMaxPickupM = 3000;
static const int kMaxDropM = 6000;
static NSString *const kPrefDir = @"";
static const BOOL kAutoGrabDefault = YES;
static const int kMaxGrabPerMin = 6;

@interface OrderInfo : NSObject
@property (nonatomic, copy) NSString *raw;
@property (nonatomic, assign) double price;   // -1 = 没解析到
@property (nonatomic, assign) int pickup;     // -1 = 没解析到
@property (nonatomic, assign) int drop;
@property (nonatomic, copy) NSString *dir;
@property (nonatomic, assign) BOOL shunlu;
@end

@implementation OrderInfo
@end

static NSMutableDictionary<NSString *, NSNumber *> *gRecent;
static NSMutableArray<NSNumber *> *gStamps;

static void SnatchLog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[snatch] %@", msg);
}

// ---------- 网络请求记录（诊断用，只留最近 40 条） ----------
static NSMutableArray<NSString *> *gNetLog;

static void NetLogAdd(NSString *s) {
    if (!s.length) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gNetLog = [NSMutableArray array]; });
    @synchronized (gNetLog) {
        [gNetLog addObject:s];
        while (gNetLog.count > 40) [gNetLog removeObjectAtIndex:0];
    }
}

@interface NSURLSession (EleSnatchNetLog)
@end
@implementation NSURLSession (EleSnatchNetLog)
- (NSURLSessionDataTask *)snatch_dataTaskWithRequest:(NSURLRequest *)request
                                   completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))handler {
    NSString *m = request.HTTPMethod ?: @"GET";
    NSString *u = request.URL.absoluteString ?: @"";
    NSString *b = request.HTTPBody ? [[NSString alloc] initWithData:request.HTTPBody encoding:NSUTF8StringEncoding] : @"";
    if (b.length > 200) b = [b substringToIndex:200];
    NetLogAdd([NSString stringWithFormat:@"-> %@ %@ %@", m, u, b]);
    void (^wrap)(NSData *, NSURLResponse *, NSError *) = ^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSInteger code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)resp).statusCode : 0;
        NSString *body = data.length ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"";
        if (body.length > 260) body = [body substringToIndex:260];
        NetLogAdd([NSString stringWithFormat:@"<- %ld %@ %@%@", (long)code, u, body ?: @"",
                   err ? [NSString stringWithFormat:@" err=%@", err.localizedDescription] : @""]);
        if (handler) handler(data, resp, err);
    };
    return [self snatch_dataTaskWithRequest:request completionHandler:wrap];
}
@end

static void InstallNetLog(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class c = [NSURLSession class];
        Method a = class_getInstanceMethod(c, @selector(dataTaskWithRequest:completionHandler:));
        Method b = class_getInstanceMethod(c, @selector(snatch_dataTaskWithRequest:completionHandler:));
        if (a && b) method_exchangeImplementations(a, b);
    });
}

static void Walk(UIView *v, void (^cb)(UIView *)) {
    if (!v) return;
    cb(v);
    for (UIView *sub in v.subviews) Walk(sub, cb);
}

static void WalkSkip(UIView *v, UIView *skip, void (^cb)(UIView *)) {
    if (!v) return;
    if (v == skip) return;
    cb(v);
    for (UIView *sub in v.subviews) WalkSkip(sub, skip, cb);
}

static NSString *TextOf(UIView *v) {
    if ([v isKindOfClass:[UIButton class]]) {
        NSString *t = [(UIButton *)v titleForState:UIControlStateNormal];
        if (t.length) return t;
        t = [(UIButton *)v currentTitle];
        if (t.length) return t;
        NSAttributedString *at = [(UIButton *)v attributedTitleForState:UIControlStateNormal];
        if (at.length) return at.string;
    }
    @try {
        id t = [v valueForKey:@"text"];
        if ([t isKindOfClass:[NSString class]] && ((NSString *)t).length) {
            return (NSString *)t;
        }
    } @catch (NSException *e) {
    }
    @try {
        id t = [v valueForKey:@"attributedText"];
        if ([t isKindOfClass:[NSAttributedString class]] && ((NSAttributedString *)t).length) {
            return ((NSAttributedString *)t).string;
        }
    } @catch (NSException *e) {
    }
    if (v.accessibilityLabel.length) return v.accessibilityLabel;
    return @"";
}

// ---------- 悬浮面板（App 窗口子视图 + 折叠气泡） ----------

static UIView *gPanel;
static UIView *gExpandedBox;
static UIButton *gPillBtn;
static UILabel *gStatusLabel;
static UIButton *gToggleBtn;
static UIButton *gShunluBtn;
static NSUInteger gScans, gBtnCount, gGrabCount;
static NSUInteger gShunluCount;
static NSUInteger gPassCount;
static NSString *gLastLine = @"等待页面…";
static NSString *gRefreshInfo = @"刷: -";
static NSTimeInterval gLastRefresh;
static NSTimeInterval gLastRefreshLog;
static BOOL gIntroDone;

static BOOL AutoGrabOn(void);
static void SetAutoGrab(BOOL on);
static BOOL OnlyShunlu(void);
static void SetOnlyShunlu(BOOL on);
static void UpdateHUD(void);
static void SavePanelPos(void);
static void SetPanelExpanded(BOOL expanded);
static NSString *BuildDiag(void);

@interface SnatchHUD : NSObject
@end

@implementation SnatchHUD
- (void)toggle:(id)sender {
    SetAutoGrab(!AutoGrabOn());
    UpdateHUD();
}
- (void)toggleShunlu:(id)sender {
    SetOnlyShunlu(!OnlyShunlu());
    UpdateHUD();
}

- (void)dump:(id)sender {
    NSString *diag = BuildDiag();
    [UIPasteboard generalPasteboard].string = diag;
    if (gShunluBtn) {
        [gShunluBtn setTitle:@"已复制 去粘贴" forState:UIControlStateNormal];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [gShunluBtn setTitle:@"复制诊断" forState:UIControlStateNormal];
        });
    }
    SnatchLog(@"诊断已复制 %lu 字节", (unsigned long)diag.length);
}
- (void)expand:(id)sender {
    SetPanelExpanded(YES);
}
- (void)collapse:(id)sender {
    SetPanelExpanded(NO);
}
- (void)pan:(UIPanGestureRecognizer *)g {
    if (!gPanel) return;
    UIView *host = gPanel.superview;
    CGPoint t = [g translationInView:host];
    CGPoint c = CGPointMake(gPanel.center.x + t.x, gPanel.center.y + t.y);
    if (host) {
        CGFloat hw = gPanel.bounds.size.width / 2.0;
        CGFloat hh = gPanel.bounds.size.height / 2.0;
        c.x = MAX(hw + 2, MIN(c.x, host.bounds.size.width - hw - 2));
        c.y = MAX(hh + 40, MIN(c.y, host.bounds.size.height - hh - 8));
    }
    gPanel.center = c;
    [g setTranslation:CGPointMake(0, 0) inView:host];
    if (g.state == UIGestureRecognizerStateEnded) SavePanelPos();
}
@end

static SnatchHUD *gHUDTarget;

static BOOL AutoGrabOn(void) {
    NSNumber *v = [[NSUserDefaults standardUserDefaults] objectForKey:@"snatch.auto"];
    return v ? v.boolValue : kAutoGrabDefault;
}

static void SetAutoGrab(BOOL on) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setBool:on forKey:@"snatch.auto"];
    [d synchronize];
}

static BOOL OnlyShunlu(void) {
    // v1.9: kPrefDir 为空时，「只看顺路」会把所有真单滤掉（卡片里没有“顺路”二字），直接视为关。
    if (kPrefDir.length == 0) return NO;
    NSNumber *v = [[NSUserDefaults standardUserDefaults] objectForKey:@"snatch.onlyShunlu"];
    return v ? v.boolValue : NO;
}

static void SetOnlyShunlu(BOOL on) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setBool:on forKey:@"snatch.onlyShunlu"];
    [d synchronize];
}

static void MigrateV19(void) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    if ([d boolForKey:@"snatch.v19"]) return;
    [d setBool:NO forKey:@"snatch.onlyShunlu"];
    [d setBool:YES forKey:@"snatch.v19"];
    [d synchronize];
    SnatchLog(@"v1.9 迁移: 只看顺路重置为关");
}

static void SavePanelPos(void) {
    if (!gPanel) return;
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setDouble:gPanel.center.x forKey:@"snatch.px"];
    [d setDouble:gPanel.center.y forKey:@"snatch.py"];
    [d synchronize];
}

static void SetPanelExpanded(BOOL expanded) {
    if (!gPanel) return;
    CGFloat w = expanded ? 220.0 : 46.0;
    CGFloat h = expanded ? 118.0 : 46.0;
    CGRect f = gPanel.frame;
    f.size = CGSizeMake(w, h);
    if (gPanel.superview) {
        CGFloat maxX = gPanel.superview.bounds.size.width - w - 4;
        if (f.origin.x > maxX) f.origin.x = MAX(4, maxX);
        CGFloat maxY = gPanel.superview.bounds.size.height - h - 8;
        if (f.origin.y > maxY) f.origin.y = MAX(44, maxY);
    }
    gExpandedBox.hidden = !expanded;
    gPillBtn.hidden = expanded;
    [UIView animateWithDuration:0.15 animations:^{
        gPanel.frame = f;
    }];
    SavePanelPos();
}

static void UpdateHUD(void) {
    BOOL on = AutoGrabOn();
    if (gStatusLabel) {
        gStatusLabel.text = [NSString stringWithFormat:@"扫 %lu | 钮 %lu | 合格 %lu | 顺路 %lu | 已点 %lu\n%@",
                             (unsigned long)gScans, (unsigned long)gBtnCount,
                             (unsigned long)gPassCount, (unsigned long)gShunluCount,
                             (unsigned long)gGrabCount, gLastLine];
    }
    if (gToggleBtn) {
        [gToggleBtn setTitle:(on ? @"自动抢：开（点我暂停）" : @"自动抢：关（点我开启）")
                    forState:UIControlStateNormal];
        gToggleBtn.backgroundColor = on ? [UIColor colorWithRed:0.78 green:0.16 blue:0.16 alpha:0.9]
                                        : [UIColor colorWithWhite:1.0 alpha:0.16];
    }
    if (gShunluBtn) {
        gShunluBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.16];
    }
    if (gPillBtn) {
        gPillBtn.backgroundColor = on ? [UIColor colorWithRed:0.78 green:0.16 blue:0.16 alpha:0.95]
                                      : [UIColor colorWithWhite:0.25 alpha:0.9];
    }
}

static void BuildPanel(void) {
    gPanel = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 46, 46)];
    gPanel.backgroundColor = [UIColor clearColor];

    gExpandedBox = [[UIView alloc] initWithFrame:gPanel.bounds];
    gExpandedBox.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    gExpandedBox.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.62];
    gExpandedBox.layer.cornerRadius = 10;
    gExpandedBox.layer.masksToBounds = YES;
    gExpandedBox.hidden = YES;
    [gPanel addSubview:gExpandedBox];

    gStatusLabel = [[UILabel alloc] initWithFrame:CGRectMake(10, 5, 200, 50)];
    gStatusLabel.numberOfLines = 3;
    gStatusLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
    gStatusLabel.textColor = [UIColor whiteColor];
    [gExpandedBox addSubview:gStatusLabel];

    gToggleBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    gToggleBtn.frame = CGRectMake(10, 58, 200, 26);
    gToggleBtn.layer.cornerRadius = 6;
    gToggleBtn.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBold];
    [gToggleBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [gToggleBtn addTarget:gHUDTarget action:@selector(toggle:)
         forControlEvents:UIControlEventTouchUpInside];
    [gExpandedBox addSubview:gToggleBtn];

    gShunluBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    gShunluBtn.frame = CGRectMake(10, 88, 200, 26);
    gShunluBtn.layer.cornerRadius = 6;
    gShunluBtn.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBold];
    [gShunluBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [gShunluBtn setTitle:@"复制诊断" forState:UIControlStateNormal];
    [gShunluBtn addTarget:gHUDTarget action:@selector(dump:)
         forControlEvents:UIControlEventTouchUpInside];
    [gExpandedBox addSubview:gShunluBtn];

    UIButton *collapse = [UIButton buttonWithType:UIButtonTypeSystem];
    collapse.frame = CGRectMake(184, 0, 36, 22);
    collapse.titleLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightBold];
    [collapse setTitle:@"收" forState:UIControlStateNormal];
    [collapse setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.75] forState:UIControlStateNormal];
    [collapse addTarget:gHUDTarget action:@selector(collapse:)
       forControlEvents:UIControlEventTouchUpInside];
    [gExpandedBox addSubview:collapse];

    gPillBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    gPillBtn.frame = CGRectMake(0, 0, 46, 46);
    gPillBtn.layer.cornerRadius = 10;
    gPillBtn.layer.masksToBounds = YES;
    gPillBtn.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
    [gPillBtn setTitle:@"抢" forState:UIControlStateNormal];
    [gPillBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [gPillBtn addTarget:gHUDTarget action:@selector(expand:)
       forControlEvents:UIControlEventTouchUpInside];
    [gPanel addSubview:gPillBtn];

    UIPanGestureRecognizer *pan =
        [[UIPanGestureRecognizer alloc] initWithTarget:gHUDTarget action:@selector(pan:)];
    pan.cancelsTouchesInView = NO;
    pan.maximumNumberOfTouches = 1;
    [gPanel addGestureRecognizer:pan];
}

static UIWindow *HostWindow(void) {
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (w.isKeyWindow && !w.hidden && w.alpha > 0.01) return w;
    }
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)s;
        if (ws.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *w in ws.windows) {
            if (!w.hidden && w.alpha > 0.01) return w;
        }
    }
    NSMutableArray<UIWindow *> *all = [NSMutableArray array];
    for (UIWindow *w in UIApplication.sharedApplication.windows) [all addObject:w];
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)s).windows) {
            BOOL dup = NO;
            for (UIWindow *x in all) { if (x == w) { dup = YES; break; } }
            if (!dup) [all addObject:w];
        }
    }
    UIWindow *best = nil;
    CGFloat bestArea = 0;
    for (UIWindow *w in all) {
        if (w.hidden || w.alpha < 0.01) continue;
        CGFloat a = w.bounds.size.width * w.bounds.size.height;
        if (a > bestArea) { bestArea = a; best = w; }
    }
    return best;
}

static void ShowBanner(void) {
    UIWindow *host = HostWindow();
    if (!host) return;
    CGFloat top = 0;
    if (@available(iOS 11.0, *)) top = host.safeAreaInsets.top;
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(0, top, host.bounds.size.width, 34)];
    l.backgroundColor = [UIColor colorWithRed:0.95 green:0.45 blue:0.10 alpha:0.95];
    l.textColor = [UIColor whiteColor];
    l.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold];
    l.textAlignment = NSTextAlignmentCenter;
    l.text = @"EleSnatch v2.2 已加载 · 正在扫描";
    [host addSubview:l];
    [host bringSubviewToFront:l];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [UIView animateWithDuration:0.3 animations:^{
            l.alpha = 0;
        } completion:^(BOOL finished) {
            [l removeFromSuperview];
        }];
    });
}

static void EnsureHUD(void) {
    if (!gHUDTarget) gHUDTarget = [SnatchHUD new];
    if (!gPanel) BuildPanel();
    UIWindow *host = HostWindow();
    if (!host) return;
    if (gPanel.superview != host) {
        [gPanel removeFromSuperview];
        [host addSubview:gPanel];
        NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
        CGFloat px = [d objectForKey:@"snatch.px"] ? [d doubleForKey:@"snatch.px"]
                                                   : host.bounds.size.width - 30;
        CGFloat py = [d objectForKey:@"snatch.py"] ? [d doubleForKey:@"snatch.py"] : 140;
        CGFloat hw = gPanel.bounds.size.width / 2.0;
        CGFloat hh = gPanel.bounds.size.height / 2.0;
        px = MAX(hw + 2, MIN(px, host.bounds.size.width - hw - 2));
        py = MAX(hh + 40, MIN(py, host.bounds.size.height - hh - 8));
        gPanel.center = CGPointMake(px, py);
    }
    [host bringSubviewToFront:gPanel];
    if (!gIntroDone) {
        gIntroDone = YES;
        ShowBanner();
        SetPanelExpanded(YES);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            SetPanelExpanded(NO);
        });
    }
    UpdateHUD();
}

// ---------- 页面遍历与抢单 ----------

static NSArray<UIWindow *> *AppWindows(void) {
    NSMutableArray<UIWindow *> *out = [NSMutableArray array];
    void (^add)(UIWindow *) = ^(UIWindow *w) {
        if (w.hidden || w.alpha < 0.01) return;
        for (UIWindow *x in out) { if (x == w) return; }
        [out addObject:w];
    };
    for (UIWindow *w in UIApplication.sharedApplication.windows) add(w);
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if ([s isKindOfClass:[UIWindowScene class]]) {
            for (UIWindow *w in ((UIWindowScene *)s).windows) add(w);
        }
    }
    return out;
}

static BOOL IsGrabText(NSString *t) {
    if (!t.length || t.length > 10) return NO;
    if ([t containsString:@"抢单中"] || [t containsString:@"待抢单"] ||
        [t containsString:@"抢单大厅"] || [t containsString:@"已接"] ||
        [t containsString:@"待接"] || [t containsString:@"接单中"] ||
        [t containsString:@"已抢"] || [t containsString:@"完成"] ||
        [t containsString:@"取消"]) return NO;
    if ([t containsString:@"抢"]) return YES;
    if ([t containsString:@"接单"]) return YES;
    if ([t containsString:@"接受转单"] || [t containsString:@"接受订单"]) return YES;
    if ([t containsString:@"立即接"]) return YES;
    if (t.length <= 6 && [t containsString:@"接受"]) return YES;
    return NO;
}

static NSArray<UIView *> *CollectButtons(NSArray<UIWindow *> *roots) {
    NSMutableArray<UIView *> *out = [NSMutableArray array];
    NSMutableSet<NSValue *> *seen = [NSMutableSet set];
    for (UIWindow *root in roots) {
        WalkSkip(root, gPanel, ^(UIView *v) {
            UIView *hit = nil;
            if ([v isKindOfClass:[UIControl class]] && IsGrabText(TextOf(v))) {
                hit = v;
            } else if (IsGrabText(TextOf(v))) {
                UIView *p = v.superview;
                for (int i = 0; i < 5 && p; i++, p = p.superview) {
                    if ([p isKindOfClass:[UIControl class]]) { hit = p; break; }
                    if (p.isAccessibilityElement &&
                        (p.accessibilityTraits & UIAccessibilityTraitButton)) { hit = p; break; }
                    if (p.gestureRecognizers.count) { hit = p; break; }
                }
                if (!hit && v.gestureRecognizers.count) hit = v;
            }
            if (hit) {
                NSValue *k = [NSValue valueWithNonretainedObject:hit];
                if (![seen containsObject:k]) {
                    [seen addObject:k];
                    [out addObject:hit];
                }
            }
        });
    }
    return out;
}

static NSArray<NSString *> *CardTexts(UIView *btn) {
    NSArray<NSString *> *fallback = @[];
    UIView *n = btn;
    for (int up = 0; up < 8 && n; up++) {
        n = n.superview;
        if (!n) break;
        NSMutableArray<NSString *> *texts = [NSMutableArray array];
        WalkSkip(n, gPanel, ^(UIView *v) {
            NSString *t = TextOf(v);
            if (t.length) [texts addObject:t];
        });
        if (up == 2) fallback = texts;
        NSString *joined = [texts componentsJoinedByString:@" "];
        BOOL hasDist = [joined rangeOfString:@"(\\d+(?:\\.\\d+)?)\\s*(km|公里|m|米)"
                                     options:NSRegularExpressionSearch | NSCaseInsensitiveSearch].location != NSNotFound;
        BOOL hasPrice = [joined rangeOfString:@"(¥|￥|\\d+(?:\\.\\d+)?\\s*元|配送费)"
                                      options:NSRegularExpressionSearch].location != NSNotFound;
        if (hasDist && hasPrice) return texts;
    }
    return fallback;
}

static NSArray<NSNumber *> *Distances(NSString *s) {
    NSMutableArray<NSNumber *> *out = [NSMutableArray array];
    NSRegularExpression *re = [NSRegularExpression
        regularExpressionWithPattern:@"(\\d+(?:\\.\\d+)?)\\s*(km|公里|m|米)"
                             options:NSRegularExpressionCaseInsensitive
                               error:nil];
    for (NSTextCheckingResult *m in [re matchesInString:s options:0 range:NSMakeRange(0, s.length)]) {
        double v = [[s substringWithRange:[m rangeAtIndex:1]] doubleValue];
        NSString *u = [[s substringWithRange:[m rangeAtIndex:2]] lowercaseString];
        if ([u isEqualToString:@"km"] || [u isEqualToString:@"公里"]) v *= 1000;
        [out addObject:@((long)lround(v))];
    }
    return out;
}

static NSNumber *PriceOf(NSString *s) {
    NSArray<NSString *> *pats = @[
        @"(?:¥|￥|配送费|收入|预计收入|跑腿费)\\s*[:：]?\\s*(\\d+(?:\\.\\d+)?)",
        @"(\\d+(?:\\.\\d+)?)\\s*元"
    ];
    for (NSString *p in pats) {
        NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:p options:0 error:nil];
        NSTextCheckingResult *m = [re firstMatchInString:s options:0 range:NSMakeRange(0, s.length)];
        if (m) return @([[s substringWithRange:[m rangeAtIndex:1]] doubleValue]);
    }
    return nil;
}

static NSString *DirectionOf(NSString *s) {
    NSRegularExpression *re = [NSRegularExpression
        regularExpressionWithPattern:@"([东南西北]{1,2})\\s*方向?"
                             options:0
                               error:nil];
    NSTextCheckingResult *m = [re firstMatchInString:s options:0 range:NSMakeRange(0, s.length)];
    if (!m) return @"";
    return [s substringWithRange:[m rangeAtIndex:1]];
}

static OrderInfo *ParseOrder(NSArray<NSString *> *texts) {
    NSString *raw = [texts componentsJoinedByString:@" | "];
    if (!raw.length) return nil;
    NSArray<NSNumber *> *d = Distances(raw);
    NSNumber *price = PriceOf(raw);
    if (!price && d.count == 0) return nil;
    OrderInfo *o = [OrderInfo new];
    o.raw = raw;
    o.price = price ? price.doubleValue : -1;
    o.pickup = d.count > 0 ? d[0].intValue : -1;
    o.drop = d.count > 1 ? d[1].intValue : -1;
    o.dir = DirectionOf(raw);
    o.shunlu = [raw containsString:@"顺路"];
    return o;
}

static BOOL Passes(OrderInfo *o) {
    if (o.price < 0 || o.price < kMinPrice) return NO;
    if (o.pickup >= 0 && o.pickup > kMaxPickupM) return NO;
    if (o.drop >= 0 && o.drop > kMaxDropM) return NO;
    return YES;
}

static double ScoreOf(OrderInfo *o) {
    double km = ((o.pickup > 0 ? o.pickup : 0) + (o.drop > 0 ? o.drop : 0)) / 1000.0;
    double s = o.price / MAX(0.8, km);
    int pick = o.pickup > 0 ? o.pickup : kMaxPickupM;
    s += (1.0 - MIN((double)pick / kMaxPickupM, 1.0)) * 0.8;
    if (o.shunlu) s += 2.0;
    if (kPrefDir.length && o.dir.length) {
        s += ([o.dir containsString:kPrefDir] || [kPrefDir containsString:o.dir]) ? 1.2 : -0.4;
    }
    return s;
}

static BOOL IsShunlu(OrderInfo *o) {
    if (o.shunlu) return YES;
    if (kPrefDir.length && o.dir.length &&
        ([o.dir containsString:kPrefDir] || [kPrefDir containsString:o.dir])) return YES;
    return NO;
}

static BOOL CanGrab(NSTimeInterval now) {
    NSMutableArray<NSNumber *> *keep = [NSMutableArray array];
    for (NSNumber *n in gStamps) {
        if (now - n.doubleValue < 60) [keep addObject:n];
    }
    gStamps = keep;
    if ((int)gStamps.count >= kMaxGrabPerMin) return NO;
    if (gStamps.count && now - gStamps.lastObject.doubleValue < 0.7) return NO;
    [gStamps addObject:@(now)];
    return YES;
}

static NSString *ClassChain(UIView *v, int maxUp) {
    NSMutableArray<NSString *> *a = [NSMutableArray array];
    for (int i = 0; i < maxUp && v; i++, v = v.superview) {
        [a addObject:NSStringFromClass([v class])];
    }
    return [a componentsJoinedByString:@">"];
}

static id GestureTargetOf(id t) {
    Ivar iv = class_getInstanceVariable([t class], "_target");
    if (iv) {
        id v = object_getIvar(t, iv);
        if (v) return v;
    }
    @try { return [t valueForKey:@"_target"]; } @catch (NSException *e) { }
    return nil;
}

static SEL GestureActionOf(id t) {
    Ivar iv = class_getInstanceVariable([t class], "_action");
    if (iv) {
        SEL sel = *(SEL *)((char *)(__bridge void *)t + ivar_getOffset(iv));
        if (sel) return sel;
    }
    @try {
        id v = [t valueForKey:@"_action"];
        if ([v isKindOfClass:[NSString class]]) return NSSelectorFromString((NSString *)v);
        if ([v isKindOfClass:[NSValue class]]) return (SEL)[(NSValue *)v pointerValue];
    } @catch (NSException *e) { }
    return NULL;
}

static BOOL FireRecognizer(UIGestureRecognizer *g, BOOL tapLike) {
    NSArray *targets = nil;
    @try { targets = [g valueForKey:@"_targets"]; } @catch (NSException *e) { }
    for (id t in targets) {
        id target = GestureTargetOf(t);
        SEL sel = GestureActionOf(t);
        if (!target || !sel || ![target respondsToSelector:sel]) continue;
        NSString *sn = NSStringFromSelector(sel).lowercaseString;
        BOOL ok = tapLike || [sn containsString:@"tap"] || [sn containsString:@"click"] ||
                  [sn containsString:@"press"] || [sn containsString:@"touch"] ||
                  [sn containsString:@"select"];
        if (!ok) continue;
        @try {
            ((void (*)(id, SEL, id))objc_msgSend)(target, sel, g);
            SnatchLog(@"手势点击 %@ - %@ (host %@)",
                      NSStringFromClass([target class]), NSStringFromSelector(sel),
                      NSStringFromClass([g.view class]));
            return YES;
        } @catch (NSException *e) {
            SnatchLog(@"手势异常 %@", e);
        }
    }
    return NO;
}

static BOOL FireTapGesture(UIView *v) {
    for (int pass = 0; pass < 2; pass++) {
        UIView *n = v;
        for (int i = 0; i < 8 && n; i++, n = n.superview) {
            for (UIGestureRecognizer *g in n.gestureRecognizers) {
                if (!g.enabled) continue;
                BOOL tapLike = [g isKindOfClass:[UITapGestureRecognizer class]] ||
                               [NSStringFromClass([g class]) containsString:@"Tap"];
                if (pass == 0 && !tapLike) continue;
                if (pass == 1 && tapLike) continue;
                if (FireRecognizer(g, tapLike)) return YES;
            }
        }
    }
    return NO;
}

// 底部「刷新订单」是自绘控件：按坐标 hitTest 拿真实视图，再沿祖先找控件 / 手势 / 无障碍。
static BOOL ProbeBottomTap(NSArray<UIWindow *> *roots, NSString **info) {
    for (UIWindow *root in roots) {
        CGSize s = root.bounds.size;
        if (s.width < 200 || s.height < 400) continue;
        CGFloat xs[2] = { s.width * 0.55, s.width * 0.70 };
        for (int xi = 0; xi < 2; xi++) {
            for (CGFloat dy = 80; dy <= 200; dy += 20) {
                CGPoint pt = CGPointMake(xs[xi], s.height - dy);
                UIView *hit = [root hitTest:pt withEvent:nil];
                if (!hit || hit == root || hit == gPanel) continue;
                if ([hit isDescendantOfView:gPanel]) continue;
                UIView *p = hit;
                for (int i = 0; i < 7 && p; i++, p = p.superview) {
                    if ([p isKindOfClass:[UIControl class]]) {
                        UIControl *c = (UIControl *)p;
                        *info = [NSString stringWithFormat:@"控件 %@ y=%.0f",
                                 NSStringFromClass([hit class]), s.height - dy];
                        [c sendActionsForControlEvents:UIControlEventTouchUpInside];
                        SnatchLog(@"底部控件 %@ y=%.0f", NSStringFromClass([p class]), s.height - dy);
                        return YES;
                    }
                }
                if (FireTapGesture(hit)) {
                    *info = [NSString stringWithFormat:@"手势 %@ y=%.0f",
                             NSStringFromClass([hit class]), s.height - dy];
                    return YES;
                }
                if ([hit accessibilityActivate]) {
                    *info = [NSString stringWithFormat:@"ax %@ y=%.0f",
                             NSStringFromClass([hit class]), s.height - dy];
                    return YES;
                }
            }
        }
    }
    return NO;
}

static NSString *BottomHitClass(NSArray<UIWindow *> *roots) {
    for (UIWindow *root in roots) {
        CGSize s = root.bounds.size;
        if (s.width < 200 || s.height < 400) continue;
        UIView *hit = [root hitTest:CGPointMake(s.width * 0.6, s.height - 115) withEvent:nil];
        if (hit && hit != root && hit != gPanel && ![hit isDescendantOfView:gPanel]) {
            return ClassChain(hit, 4);
        }
    }
    return @"nil";
}

static BOOL WebViewRefresh(NSArray<UIWindow *> *roots) {
    __block id wv = nil;
    for (UIWindow *root in roots) {
        WalkSkip(root, gPanel, ^(UIView *v) {
            if (!wv && [NSStringFromClass([v class]) containsString:@"WKWebView"]) wv = v;
        });
        if (wv) break;
    }
    if (!wv) return NO;
    SEL sel = NSSelectorFromString(@"evaluateJavaScript:completionHandler:");
    if (![wv respondsToSelector:sel]) return NO;
    NSString *js = @"(function(){var a=document.querySelectorAll('*');for(var i=0;i<a.length;i++){var e=a[i];var t=(e.innerText||'').trim();if(t==='刷新订单'||t==='刷新列表'){e.click();return 'clicked';}}return 'none';})()";
    ((void (*)(id, SEL, NSString *, void (^)(id, NSError *)))objc_msgSend)(wv, sel, js,
        ^(id r, NSError *e) {
            SnatchLog(@"webview 刷新: %@ %@", r, e.localizedDescription);
        });
    return YES;
}

static UIViewController *TopVC(void) {
    UIWindow *w = HostWindow();
    UIViewController *vc = w.rootViewController;
    for (int i = 0; i < 8 && vc; i++) {
        UIViewController *next = vc.presentedViewController;
        if (!next && [vc isKindOfClass:[UINavigationController class]]) {
            next = ((UINavigationController *)vc).topViewController;
        }
        if (!next && [vc isKindOfClass:[UITabBarController class]]) {
            next = ((UITabBarController *)vc).selectedViewController;
        }
        if (!next) break;
        vc = next;
    }
    return vc;
}

static void DumpViewTree(UIView *v, int depth, int *budget, NSMutableString *out) {
    if (depth > 14 || *budget <= 0) return;
    if (v == gPanel || [v isDescendantOfView:gPanel]) return;
    CGRect r = [v convertRect:v.bounds toView:nil];
    if (r.size.width < 0.5 && r.size.height < 0.5) return;
    (*budget)--;
    NSString *pad = [@"" stringByPaddingToLength:(NSUInteger)(depth * 2) withString:@" " startingAtIndex:0];
    NSString *t = TextOf(v);
    if (t.length > 20) t = [t substringToIndex:20];
    t = [t stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
    NSMutableString *extra = [NSMutableString string];
    if (v.hidden) [extra appendString:@" hidden"];
    if (v.gestureRecognizers.count) [extra appendFormat:@" g=%lu", (unsigned long)v.gestureRecognizers.count];
    if (v.isAccessibilityElement) [extra appendString:@" ax"];
    if ([v isKindOfClass:[UIControl class]]) [extra appendString:@" ctl"];
    [out appendFormat:@"%@%@ (%.0f,%.0f %.0fx%.0f)%@%@\n", pad, NSStringFromClass([v class]),
        r.origin.x, r.origin.y, r.size.width, r.size.height, extra,
        t.length ? [NSString stringWithFormat:@" \"%@\"", t] : @""];
    for (UIView *sub in v.subviews) DumpViewTree(sub, depth + 1, budget, out);
}

static NSString *BuildDiag(void) {
    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"=== EleSnatch v2.0 ===\nHUD: %@\n", gStatusLabel.text ?: @""];
    UIViewController *vc = TopVC();
    [out appendFormat:@"VC: %@\n", vc ? NSStringFromClass([vc class]) : @"nil"];
    [out appendString:@"--- VIEW ---\n"];
    int budget = 420;
    for (UIWindow *w in AppWindows()) {
        [out appendFormat:@"WINDOW %@ %.0fx%.0f\n", NSStringFromClass([w class]),
            w.bounds.size.width, w.bounds.size.height];
        DumpViewTree(w, 1, &budget, out);
        if (budget <= 0) {
            [out appendString:@"...(truncated)\n"];
            break;
        }
    }
    [out appendString:@"--- GRAB CANDIDATES ---\n"];
    __block int cand = 0;
    for (UIWindow *w in AppWindows()) {
        WalkSkip(w, gPanel, ^(UIView *v) {
            if (cand >= 20) return;
            NSString *t = TextOf(v);
            if (!t.length || t.length > 24) return;
            if (!([t containsString:@"抢"] || [t containsString:@"接单"] ||
                  [t containsString:@"接受"])) return;
            CGRect r = [v convertRect:v.bounds toView:nil];
            [out appendFormat:@"%@ (%.0f,%.0f %.0fx%.0f) g=%lu \"%@\"\n",
                NSStringFromClass([v class]), r.origin.x, r.origin.y, r.size.width, r.size.height,
                (unsigned long)v.gestureRecognizers.count, t];
            cand++;
        });
    }
    if (!cand) [out appendString:@"(none)\n"];
    [out appendString:@"--- NET ---\n"];
    @synchronized (gNetLog) {
        if (!gNetLog.count) [out appendString:@"(empty)\n"];
        for (NSString *line in gNetLog) {
            [out appendString:line];
            [out appendString:@"\n"];
        }
    }
    return out;
}

// 无障碍元素（自绘按钮常把自己暴露成 UIAccessibilityElement，激活等同点一下）
static BOOL AxScanBottom(NSArray<UIWindow *> *roots, NSString **info) {
    for (UIWindow *root in roots) {
        NSMutableArray *stack = [NSMutableArray arrayWithObject:root];
        int guard = 0;
        while (stack.count && guard++ < 900) {
            id obj = stack.lastObject;
            [stack removeLastObject];
            NSArray *els = nil;
            if ([obj isKindOfClass:[UIView class]]) {
                UIView *v = (UIView *)obj;
                CGRect r = [v convertRect:v.bounds toView:root];
                if (r.origin.y + r.size.height > root.bounds.size.height * 0.55) {
                    NSArray *axEls = nil;
                    @try { axEls = [v accessibilityElements]; } @catch (NSException *e) { }
                    for (id e in axEls) {
                        NSString *label = nil;
                        @try { label = [e accessibilityLabel]; } @catch (NSException *e) { }
                        if (label.length && [label containsString:@"刷新"]) {
                            BOOL ok = NO;
                            @try { ok = [e accessibilityActivate]; } @catch (NSException *e) { }
                            if (ok) {
                                *info = [NSString stringWithFormat:@"ax元素 %@", label];
                                return YES;
                            }
                        }
                    }
                }
                els = v.subviews;
            }
            for (id e in els) {
                if ([e isKindOfClass:[UIView class]]) [stack addObject:e];
            }
        }
    }
    return NO;
}

// 直接调用当前页面里名字像“刷新”的无参方法（自绘按钮最终也会落到这类方法）
static BOOL CallRefreshMethod(void) {
    NSMutableArray<UIViewController *> *vcs = [NSMutableArray array];
    UIViewController *vc = TopVC();
    for (int i = 0; i < 8 && vc; i++) {
        [vcs addObject:vc];
        if (vc.presentedViewController) { vc = vc.presentedViewController; continue; }
        if ([vc isKindOfClass:[UINavigationController class]] &&
            ((UINavigationController *)vc).topViewController) {
            vc = ((UINavigationController *)vc).topViewController;
            continue;
        }
        if ([vc isKindOfClass:[UITabBarController class]] &&
            ((UITabBarController *)vc).selectedViewController) {
            vc = ((UITabBarController *)vc).selectedViewController;
            continue;
        }
        break;
    }
    for (UIViewController *v in [vcs copy]) {
        for (UIViewController *c in v.childViewControllers) [vcs addObject:c];
    }
    NSArray<NSString *> *keys = @[@"refresh", @"reload", @"loadorder", @"requestorder",
                                  @"fetchorder", @"pullorder", @"onrefresh"];
    for (UIViewController *v in vcs) {
        for (Class cls = [v class]; cls && cls != [UIViewController class]; cls = class_getSuperclass(cls)) {
            unsigned int n = 0;
            Method *ms = class_copyMethodList(cls, &n);
            for (unsigned int i = 0; i < n; i++) {
                SEL sel = method_getName(ms[i]);
                NSString *name = NSStringFromSelector(sel).lowercaseString;
                BOOL hit = NO;
                for (NSString *k in keys) {
                    if ([name containsString:k]) { hit = YES; break; }
                }
                if (!hit) continue;
                if (method_getNumberOfArguments(ms[i]) != 2) continue;
                @try {
                    ((void (*)(id, SEL))objc_msgSend)(v, sel);
                    SnatchLog(@"调用刷新方法 %@", NSStringFromSelector(sel));
                    gRefreshInfo = [NSString stringWithFormat:@"刷:VC %@", NSStringFromSelector(sel)];
                    free(ms);
                    return YES;
                } @catch (NSException *e) {
                    SnatchLog(@"刷新方法异常 %@", e);
                }
            }
            free(ms);
        }
    }
    return NO;
}

static BOOL PressRefreshControl(NSArray<UIWindow *> *roots) {
    __block UIView *best = nil;
    __block CGFloat bestY = -1;
    for (UIWindow *root in roots) {
        WalkSkip(root, gPanel, ^(UIView *v) {
            if (v.hidden || v.alpha < 0.01) return;
            NSString *t = TextOf(v);
            if (!t.length || t.length > 8) return;
            if (![t containsString:@"刷新"]) return;
            CGRect r = [v convertRect:v.bounds toView:root];
            if (r.size.width <= 1 || r.size.height <= 1) return;
            if (r.origin.y + r.size.height < 0 ||
                r.origin.y > root.bounds.size.height) return;
            CGFloat y = r.origin.y + r.size.height / 2.0;
            if (y > bestY) {
                bestY = y;
                best = v;
            }
        });
    }
    if (!best) {
        gRefreshInfo = @"刷:无文字";
        return NO;
    }
    NSTimeInterval t = [NSDate date].timeIntervalSince1970;
    BOOL verbose = (t - gLastRefreshLog > 15.0);
    if (verbose) gLastRefreshLog = t;
    UIView *p = best;
    for (int i = 0; i < 7 && p; i++, p = p.superview) {
        if ([p isKindOfClass:[UIControl class]]) {
            UIControl *c = (UIControl *)p;
            gRefreshInfo = [NSString stringWithFormat:@"刷:文字%@ y=%.0f",
                            NSStringFromClass([best class]), bestY];
            [c sendActionsForControlEvents:UIControlEventTouchUpInside];
            if (verbose) SnatchLog(@"点刷新(文字) %@ y=%.0f", NSStringFromClass([p class]), bestY);
            return YES;
        }
    }
    if (FireTapGesture(best)) {
        gRefreshInfo = [NSString stringWithFormat:@"刷:文字手势 y=%.0f", bestY];
        if (verbose) SnatchLog(@"点刷新(文字手势) [%@ y=%.0f]", NSStringFromClass([best class]), bestY);
        return YES;
    }
    if ([best accessibilityActivate]) {
        gRefreshInfo = [NSString stringWithFormat:@"刷:文字ax y=%.0f", bestY];
        if (verbose) SnatchLog(@"点刷新(ax) [%@ y=%.0f]", NSStringFromClass([best class]), bestY);
        return YES;
    }
    gRefreshInfo = [NSString stringWithFormat:@"刷:%@ y=%.0f 点不动",
                    NSStringFromClass([best class]), bestY];
    if (verbose) SnatchLog(@"刷新控件点不动 [%@ y=%.0f]", NSStringFromClass([best class]), bestY);
    return NO;
}

static BOOL OnOrderHall(NSArray<UIWindow *> *roots) {
    __block BOOL hit = NO;
    for (UIWindow *root in roots) {
        WalkSkip(root, gPanel, ^(UIView *v) {
            if (hit) return;
            NSString *t = TextOf(v);
            if ([t isEqualToString:@"刷新订单"] || [t isEqualToString:@"待抢单"] ||
                [t isEqualToString:@"待取货"] || [t isEqualToString:@"待送达"]) hit = YES;
        });
        if (hit) break;
    }
    return hit;
}

static void MaybeRefresh(NSArray<UIWindow *> *roots, BOOL listPage) {
    if (!listPage) return;
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (now - gLastRefresh < 2.0) return;
    if (PressRefreshControl(roots)) {
        gLastRefresh = now;
        return;
    }
    NSString *info = nil;
    if (ProbeBottomTap(roots, &info)) {
        gRefreshInfo = [NSString stringWithFormat:@"刷:%@", info ?: @"hit"];
        gLastRefresh = now;
        return;
    }
    if (AxScanBottom(roots, &info)) {
        gRefreshInfo = [NSString stringWithFormat:@"刷:%@", info ?: @"ax"];
        gLastRefresh = now;
        return;
    }
    if (CallRefreshMethod()) {
        gLastRefresh = now;
        return;
    }
    if (WebViewRefresh(roots)) {
        gRefreshInfo = @"刷:web";
        gLastRefresh = now;
        return;
    }
    __block UIRefreshControl *rc = nil;
    __block UIScrollView *sv = nil;
    for (UIWindow *root in roots) {
        WalkSkip(root, gPanel, ^(UIView *v) {
            if (!rc && [v isKindOfClass:[UIRefreshControl class]]) rc = (UIRefreshControl *)v;
            if (!sv && [v isKindOfClass:[UITableView class]]) sv = (UIScrollView *)v;
            if (!sv && [v isKindOfClass:[UICollectionView class]]) sv = (UIScrollView *)v;
        });
    }
    if (rc) {
        gLastRefresh = now;
        gRefreshInfo = @"刷:refreshControl";
        [rc beginRefreshing];
        [rc sendActionsForControlEvents:UIControlEventValueChanged];
        return;
    }
    if (sv) {
        gLastRefresh = now;
        gRefreshInfo = [NSString stringWithFormat:@"刷:下拉 hit=%@", BottomHitClass(roots)];
        if (sv.contentOffset.y > 1.0) {
            [sv setContentOffset:CGPointMake(sv.contentOffset.x, 0) animated:YES];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                CGPoint top = sv.contentOffset;
                [sv setContentOffset:CGPointMake(top.x, top.y - 80) animated:YES];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    [sv setContentOffset:top animated:YES];
                });
            });
        } else {
            CGPoint orig = sv.contentOffset;
            [sv setContentOffset:CGPointMake(orig.x, orig.y - 80) animated:YES];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [sv setContentOffset:orig animated:YES];
            });
        }
        return;
    }
    gRefreshInfo = [NSString stringWithFormat:@"刷:无列表 hit=%@", BottomHitClass(roots)];
}

static BOOL ConfirmDialog(NSArray<UIWindow *> *roots) {
    NSArray<NSString *> *names = @[@"确认", @"确定", @"确认抢单", @"确定抢单", @"立即抢单",
                                 @"接受", @"接受转单", @"确认接受", @"确定接受"];
    __block UIControl *target = nil;
    for (UIWindow *root in roots) {
        WalkSkip(root, gPanel, ^(UIView *v) {
            if (target) return;
            if ([v isKindOfClass:[UIControl class]]) {
                NSString *t = TextOf(v);
                if (t.length && [names containsObject:t]) { target = (UIControl *)v; return; }
            }
            if ([v isKindOfClass:[UILabel class]]) {
                NSString *t = ((UILabel *)v).text ?: @"";
                if ([names containsObject:t]) {
                    UIView *p = v.superview;
                    for (int i = 0; i < 4 && p; i++, p = p.superview) {
                        if ([p isKindOfClass:[UIControl class]]) { target = (UIControl *)p; break; }
                    }
                }
            }
        });
        if (target) break;
    }
    if (target) {
        [target sendActionsForControlEvents:UIControlEventTouchUpInside];
        SnatchLog(@"已点确认");
        return YES;
    }
    return NO;
}

static void TapTarget(UIView *v) {
    if (!v) return;
    if ([v isKindOfClass:[UIControl class]]) {
        [(UIControl *)v sendActionsForControlEvents:UIControlEventTouchUpInside];
        SnatchLog(@"点单(控件) %@", NSStringFromClass([v class]));
        return;
    }
    if (FireTapGesture(v)) {
        SnatchLog(@"点单(手势) %@", NSStringFromClass([v class]));
        return;
    }
    BOOL ax = [v accessibilityActivate];
    SnatchLog(@"点单(ax=%d) %@", ax, NSStringFromClass([v class]));
}

static NSString *SampleTitles(NSArray<UIWindow *> *roots) {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (UIWindow *root in roots) {
        WalkSkip(root, gPanel, ^(UIView *v) {
            if (out.count >= 5) return;
            NSString *t = TextOf(v);
            if (!t.length || t.length > 6) return;
            if ([out containsObject:t]) return;
            [out addObject:t];
        });
    }
    if (out.count == 0) return @"(无短文本)";
    NSString *s = [out componentsJoinedByString:@"|"];
    if (s.length > 40) s = [s substringToIndex:40];
    return s;
}

static void Tick(void) {
    EnsureHUD();
    NSArray<UIWindow *> *roots = AppWindows();
    if (roots.count == 0) return;
    gScans++;

    NSArray<UIView *> *btns = CollectButtons(roots);
    gBtnCount = btns.count;
    gShunluCount = 0;
    gPassCount = 0;
    NSUInteger parsed = 0;

    UIView *bestBtn = nil;
    OrderInfo *best = nil;
    double bestScore = -1;

    for (UIView *b in btns) {
        OrderInfo *o = ParseOrder(CardTexts(b));
        if (!o) continue;
        parsed++;
        if (!Passes(o)) continue;
        gPassCount++;
        if (IsShunlu(o)) gShunluCount++;
        if (OnlyShunlu() && !IsShunlu(o)) continue;
        double s = ScoreOf(o);
        if (s > bestScore) {
            bestScore = s;
            best = o;
            bestBtn = b;
        }
    }

    if (best) {
        gLastLine = [NSString stringWithFormat:@"候选%@ ¥%.1f %.1f/%.1fkm 分%.2f",
                     IsShunlu(best) ? @"[顺路]" : @"",
                     best.price, best.pickup / 1000.0, best.drop / 1000.0, bestScore];
    } else if (btns.count == 0) {
        gLastLine = [NSString stringWithFormat:@"钮0 · %@", gRefreshInfo];
    } else {
        gLastLine = [NSString stringWithFormat:@"钮%lu 解析%lu 合格%lu · %@",
                     (unsigned long)btns.count, (unsigned long)parsed,
                     (unsigned long)gPassCount, SampleTitles(roots)];
    }

    if (!AutoGrabOn()) {
        UpdateHUD();
        return;
    }

    if (!best) {
        UpdateHUD();
        MaybeRefresh(roots, OnOrderHall(roots) || btns.count > 0);
        UpdateHUD();
        return;
    }

    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    NSNumber *last = gRecent[best.raw];
    if (last && now - last.doubleValue < 90) {
        UpdateHUD();
        MaybeRefresh(roots, YES);
        return;
    }
    if (!CanGrab(now)) {
        UpdateHUD();
        return;
    }
    for (NSString *k in gRecent.allKeys) {
        if (now - gRecent[k].doubleValue > 180) [gRecent removeObjectForKey:k];
    }
    gRecent[best.raw] = @(now);
    gGrabCount++;
    gLastLine = [NSString stringWithFormat:@"抢: ¥%.1f %.1f/%.1fkm",
                 best.price, best.pickup / 1000.0, best.drop / 1000.0];
    UpdateHUD();
    SnatchLog(@"抢单 score=%.2f price=%.1f pick=%d drop=%d",
              bestScore, best.price, best.pickup, best.drop);
    TapTarget(bestBtn);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.30 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        ConfirmDialog(AppWindows());
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.90 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        ConfirmDialog(AppWindows());
    });
}

static void ScheduleNext(void) {
    double delay = kRefreshSec + (double)(arc4random_uniform(kJitterMs + 1)) / 1000.0;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @try {
            Tick();
        } @catch (NSException *e) {
            SnatchLog(@"tick 异常: %@", e);
        }
        ScheduleNext();
    });
}

__attribute__((constructor))
static void EleSnatchInit(void) {
    @try {
        dispatch_async(dispatch_get_main_queue(), ^{
            @try {
                gRecent = [NSMutableDictionary dictionary];
                gStamps = [NSMutableArray array];
                MigrateV19();
                InstallNetLog();
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    @try {
                        EnsureHUD();
                        SnatchLog(@"已启动 v2.2");
                        ScheduleNext();
                    } @catch (NSException *e) {
                        SnatchLog(@"启动异常: %@", e);
                    }
                });
            } @catch (NSException *e) {
                SnatchLog(@"init 异常: %@", e);
            }
        });
    } @catch (NSException *e) {
    }
}
