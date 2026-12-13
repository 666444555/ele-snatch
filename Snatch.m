// EleSnatch v1.1 — 蜂鸟众包 TrollStore/TrollFools 注入版
// 纯 ObjC，无 substrate 依赖，constructor 启动。
// v1.1: 悬浮控制面板（开关/扫描计数/最近动作）、label-in-button 识别、多窗口遍历。

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <math.h>
#import <stdlib.h>
#import <stdarg.h>

static const double kRefreshSec = 0.6;
static const int kJitterMs = 250;
static const double kMinPrice = 4.0;
static const int kMaxPickupM = 4000;
static const int kMaxDropM = 6000;
static NSString *const kPrefDir = @"";
static const BOOL kAutoGrabDefault = YES;
static const int kMaxGrabPerMin = 6;
static const NSUInteger kHUDTag = 0xE1E57;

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

static void Walk(UIView *v, void (^cb)(UIView *)) {
    if (!v) return;
    cb(v);
    for (UIView *sub in v.subviews) Walk(sub, cb);
}

static NSString *TextOf(UIView *v) {
    if ([v isKindOfClass:[UILabel class]]) {
        return ((UILabel *)v).text ?: @"";
    }
    if ([v isKindOfClass:[UIButton class]]) {
        NSString *t = [(UIButton *)v titleForState:UIControlStateNormal];
        if (t.length) return t;
        t = [(UIButton *)v currentTitle];
        if (t.length) return t;
    }
    if ([v isKindOfClass:[UITextField class]]) {
        return ((UITextField *)v).text ?: @"";
    }
    if ([v isKindOfClass:[UIControl class]]) {
        return v.accessibilityLabel ?: @"";
    }
    return @"";
}

// ---------- 悬浮控制面板 ----------

static UIWindow *gHUD;
static UILabel *gStatusLabel;
static UIButton *gToggleBtn;
static UIButton *gShunluBtn;
static NSUInteger gScans, gBtnCount, gGrabCount;
static NSUInteger gShunluCount;
static NSString *gLastLine = @"等待页面…";

static BOOL AutoGrabOn(void);
static void SetAutoGrab(BOOL on);
static BOOL OnlyShunlu(void);
static void SetOnlyShunlu(BOOL on);
static void UpdateHUD(void);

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
- (void)pan:(UIPanGestureRecognizer *)g {
    if (!gHUD) return;
    CGPoint t = [g translationInView:gHUD];
    gHUD.center = CGPointMake(gHUD.center.x + t.x, gHUD.center.y + t.y);
    [g setTranslation:CGPointMake(0, 0) inView:gHUD];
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
    NSNumber *v = [[NSUserDefaults standardUserDefaults] objectForKey:@"snatch.onlyShunlu"];
    return v ? v.boolValue : NO;
}

static void SetOnlyShunlu(BOOL on) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setBool:on forKey:@"snatch.onlyShunlu"];
    [d synchronize];
}

static void UpdateHUD(void) {
    if (!gStatusLabel) return;
    BOOL on = AutoGrabOn();
    gStatusLabel.text = [NSString stringWithFormat:@"扫 %lu | 钮 %lu | 顺路 %lu | 已点 %lu\n%@",
                         (unsigned long)gScans, (unsigned long)gBtnCount,
                         (unsigned long)gShunluCount, (unsigned long)gGrabCount, gLastLine];
    [gToggleBtn setTitle:(on ? @"自动抢：开（点我暂停）" : @"自动抢：关（点我开启）")
                forState:UIControlStateNormal];
    gToggleBtn.backgroundColor = on ? [UIColor colorWithRed:0.78 green:0.16 blue:0.16 alpha:0.9]
                                    : [UIColor colorWithWhite:1.0 alpha:0.16];
    BOOL only = OnlyShunlu();
    [gShunluBtn setTitle:(only ? @"只看顺路：开（点我关）" : @"只看顺路：关（点我开）")
                forState:UIControlStateNormal];
    gShunluBtn.backgroundColor = only ? [UIColor colorWithRed:0.16 green:0.42 blue:0.78 alpha:0.9]
                                      : [UIColor colorWithWhite:1.0 alpha:0.16];
}

static void EnsureHUD(void) {
    if (gHUD) return;
    UIWindowScene *scene = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if ([s isKindOfClass:[UIWindowScene class]]) { scene = (UIWindowScene *)s; break; }
    }
    if (!scene) return;

    UIWindow *w = [[UIWindow alloc] initWithWindowScene:scene];
    w.tag = kHUDTag;
    w.frame = CGRectMake(10, 64, 238, 130);
    w.windowLevel = UIWindowLevelAlert + 1;
    w.backgroundColor = [UIColor clearColor];

    UIViewController *vc = [UIViewController new];
    vc.view.backgroundColor = [UIColor clearColor];
    w.rootViewController = vc;

    UIView *box = [[UIView alloc] initWithFrame:w.bounds];
    box.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    box.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.58];
    box.layer.cornerRadius = 10;
    box.layer.masksToBounds = YES;
    [vc.view addSubview:box];

    gStatusLabel = [[UILabel alloc] initWithFrame:CGRectMake(10, 5, 218, 54)];
    gStatusLabel.numberOfLines = 3;
    gStatusLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
    gStatusLabel.textColor = [UIColor whiteColor];
    [box addSubview:gStatusLabel];

    gToggleBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    gToggleBtn.frame = CGRectMake(10, 60, 218, 29);
    gToggleBtn.layer.cornerRadius = 7;
    gToggleBtn.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBold];
    [gToggleBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    if (!gHUDTarget) gHUDTarget = [SnatchHUD new];
    [gToggleBtn addTarget:gHUDTarget action:@selector(toggle:)
         forControlEvents:UIControlEventTouchUpInside];
    [box addSubview:gToggleBtn];

    gShunluBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    gShunluBtn.frame = CGRectMake(10, 92, 218, 29);
    gShunluBtn.layer.cornerRadius = 7;
    gShunluBtn.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBold];
    [gShunluBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [gShunluBtn addTarget:gHUDTarget action:@selector(toggleShunlu:)
         forControlEvents:UIControlEventTouchUpInside];
    [box addSubview:gShunluBtn];

    UIPanGestureRecognizer *pan =
        [[UIPanGestureRecognizer alloc] initWithTarget:gHUDTarget action:@selector(pan:)];
    [box addGestureRecognizer:pan];

    gHUD = w;
    w.hidden = NO;
    UpdateHUD();
}

// ---------- 页面遍历与抢单 ----------

static NSArray<UIWindow *> *AppWindows(void) {
    NSMutableArray<UIWindow *> *out = [NSMutableArray array];
    for (UIWindow *w in UIApplication.sharedApplication.windows) {
        if (w.tag == kHUDTag) continue;
        if (w.hidden) continue;
        if (w.alpha < 0.01) continue;
        [out addObject:w];
    }
    return out;
}

static BOOL IsGrabText(NSString *t) {
    if (!t.length || t.length > 8) return NO;
    if ([t containsString:@"抢单"]) return YES;
    if ([t isEqualToString:@"抢"]) return YES;
    return NO;
}

static NSArray<UIControl *> *CollectButtons(NSArray<UIWindow *> *roots) {
    NSMutableArray<UIControl *> *out = [NSMutableArray array];
    NSMutableSet<NSValue *> *seen = [NSMutableSet set];
    for (UIWindow *root in roots) {
        Walk(root, ^(UIView *v) {
            UIControl *hit = nil;
            if ([v isKindOfClass:[UIControl class]] && IsGrabText(TextOf(v))) {
                hit = (UIControl *)v;
            } else if ([v isKindOfClass:[UILabel class]] &&
                       IsGrabText(((UILabel *)v).text ?: @"")) {
                UIView *p = v.superview;
                for (int i = 0; i < 4 && p; i++, p = p.superview) {
                    if ([p isKindOfClass:[UIControl class]]) { hit = (UIControl *)p; break; }
                }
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

static NSArray<NSString *> *CardTexts(UIControl *btn) {
    NSArray<NSString *> *fallback = @[];
    UIView *n = btn;
    for (int up = 0; up < 8 && n; up++) {
        n = n.superview;
        if (!n) break;
        NSMutableArray<NSString *> *texts = [NSMutableArray array];
        Walk(n, ^(UIView *v) {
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
    if (o.pickup < 0 || o.pickup > kMaxPickupM) return NO;
    if (o.drop < 0 || o.drop > kMaxDropM) return NO;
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

static void Refresh(NSArray<UIWindow *> *roots) {
    __block UIRefreshControl *rc = nil;
    __block UIScrollView *sv = nil;
    for (UIWindow *root in roots) {
        Walk(root, ^(UIView *v) {
            if (!rc && [v isKindOfClass:[UIRefreshControl class]]) rc = (UIRefreshControl *)v;
            if (!sv && [v isKindOfClass:[UITableView class]]) sv = (UIScrollView *)v;
            if (!sv && [v isKindOfClass:[UICollectionView class]]) sv = (UIScrollView *)v;
            if (!sv && [v isKindOfClass:[UIScrollView class]]) sv = (UIScrollView *)v;
        });
    }
    if (rc) {
        [rc beginRefreshing];
        [rc sendActionsForControlEvents:UIControlEventValueChanged];
        return;
    }
    if (sv) {
        [sv setContentOffset:CGPointMake(0, -80) animated:YES];
    }
}

static BOOL ConfirmDialog(NSArray<UIWindow *> *roots) {
    NSArray<NSString *> *names = @[@"确认", @"确定", @"确认抢单", @"确定抢单", @"立即抢单"];
    __block UIControl *target = nil;
    for (UIWindow *root in roots) {
        Walk(root, ^(UIView *v) {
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

static void Tick(void) {
    EnsureHUD();
    NSArray<UIWindow *> *roots = AppWindows();
    if (roots.count == 0) return;
    gScans++;

    NSArray<UIControl *> *btns = CollectButtons(roots);
    gBtnCount = btns.count;
    gShunluCount = 0;

    UIControl *bestBtn = nil;
    OrderInfo *best = nil;
    double bestScore = -1;

    for (UIControl *b in btns) {
        OrderInfo *o = ParseOrder(CardTexts(b));
        if (!o || !Passes(o)) continue;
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
    } else {
        gLastLine = [NSString stringWithFormat:@"%lu 个抢单钮，无合格单",
                     (unsigned long)btns.count];
    }

    if (!AutoGrabOn()) {
        UpdateHUD();
        return;
    }

    if (!best) {
        UpdateHUD();
        Refresh(roots);
        return;
    }

    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    NSNumber *last = gRecent[best.raw];
    if (last && now - last.doubleValue < 90) {
        UpdateHUD();
        Refresh(roots);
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
    [bestBtn sendActionsForControlEvents:UIControlEventTouchUpInside];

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
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    @try {
                        EnsureHUD();
                        SnatchLog(@"已启动 v1.1");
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
