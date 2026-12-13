// EleSnatch — 蜂鸟众包 TrollStore/TrollFools 注入版
// 纯 ObjC，无 substrate 依赖，constructor 启动，Theos library.mk 编译。

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <math.h>
#import <stdlib.h>
#import <stdarg.h>

static const double kRefreshSec = 0.6;
static const int kJitterMs = 250;
static const double kMinPrice = 4.0;
static const int kMaxPickupM = 1500;
static const int kMaxDropM = 6000;
static NSString *const kPrefDir = @"";
static const BOOL kAutoGrab = YES;
static const int kMaxGrabPerMin = 6;
static NSString *const kGrabText = @"抢单";

@interface OrderInfo : NSObject
@property (nonatomic, copy) NSString *raw;
@property (nonatomic, assign) double price;   // -1 = 没解析到
@property (nonatomic, assign) int pickup;     // -1 = 没解析到
@property (nonatomic, assign) int drop;
@property (nonatomic, copy) NSString *dir;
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

static UIWindow *KeyWindow(void) {
    NSArray<UIWindow *> *wins = UIApplication.sharedApplication.windows;
    for (UIWindow *w in wins) {
        if (w.isKeyWindow) return w;
    }
    return wins.firstObject;
}

static NSArray<UIControl *> *CollectButtons(UIView *root) {
    NSMutableArray<UIControl *> *out = [NSMutableArray array];
    Walk(root, ^(UIView *v) {
        if (![v isKindOfClass:[UIControl class]]) return;
        NSString *t = TextOf(v);
        if (t.length && t.length <= 8 && [t containsString:kGrabText]) {
            [out addObject:(UIControl *)v];
        }
    });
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
    if (kPrefDir.length && o.dir.length) {
        s += ([o.dir containsString:kPrefDir] || [kPrefDir containsString:o.dir]) ? 1.2 : -0.4;
    }
    return s;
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

static void Refresh(UIWindow *win) {
    __block UIRefreshControl *rc = nil;
    __block UITableView *tv = nil;
    Walk(win, ^(UIView *v) {
        if (!rc && [v isKindOfClass:[UIRefreshControl class]]) rc = (UIRefreshControl *)v;
        if (!tv && [v isKindOfClass:[UITableView class]]) tv = (UITableView *)v;
    });
    if (rc) {
        [rc beginRefreshing];
        [rc sendActionsForControlEvents:UIControlEventValueChanged];
        return;
    }
    if (tv) {
        [tv setContentOffset:CGPointMake(0, -80) animated:YES];
    }
}

static void ConfirmDialog(void) {
    UIWindow *win = KeyWindow();
    if (!win) return;
    __block UIAlertController *alert = nil;
    Walk(win, ^(UIView *v) {
        if ([v isKindOfClass:[UIAlertController class]]) alert = (UIAlertController *)v;
    });
    if (!alert) return;
    NSArray<NSString *> *names = @[@"确认", @"确定", @"确认抢单", @"确定抢单", @"立即抢单"];
    __block UIControl *target = nil;
    Walk(alert.view, ^(UIView *v) {
        if (![v isKindOfClass:[UIControl class]]) return;
        NSString *t = TextOf(v);
        if (t.length && [names containsObject:t]) target = (UIControl *)v;
    });
    if (target) {
        [target sendActionsForControlEvents:UIControlEventTouchUpInside];
        SnatchLog(@"已点确认");
    }
}

static void Tick(void) {
    UIWindow *win = KeyWindow();
    if (!win) return;

    NSArray<UIControl *> *btns = CollectButtons(win);
    if (btns.count == 0) {
        Refresh(win);
        return;
    }

    UIControl *bestBtn = nil;
    OrderInfo *best = nil;
    double bestScore = -1;

    for (UIControl *b in btns) {
        OrderInfo *o = ParseOrder(CardTexts(b));
        if (!o || !Passes(o)) continue;
        double s = ScoreOf(o);
        if (s > bestScore) {
            bestScore = s;
            best = o;
            bestBtn = b;
        }
    }

    if (!best) {
        Refresh(win);
        return;
    }

    if (!kAutoGrab) {
        SnatchLog(@"top %.2f price=%.1f pick=%d drop=%d", bestScore, best.price, best.pickup, best.drop);
        return;
    }

    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    NSNumber *last = gRecent[best.raw];
    if (last && now - last.doubleValue < 90) {
        Refresh(win);
        return;
    }
    if (!CanGrab(now)) return;
    for (NSString *k in gRecent.allKeys) {
        if (now - gRecent[k].doubleValue > 180) [gRecent removeObjectForKey:k];
    }
    gRecent[best.raw] = @(now);

    SnatchLog(@"抢单 score=%.2f price=%.1f pick=%d drop=%d", bestScore, best.price, best.pickup, best.drop);
    [bestBtn sendActionsForControlEvents:UIControlEventTouchUpInside];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.32 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        ConfirmDialog();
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
    dispatch_async(dispatch_get_main_queue(), ^{
        gRecent = [NSMutableDictionary dictionary];
        gStamps = [NSMutableArray array];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            SnatchLog(@"已启动");
            ScheduleNext();
        });
    });
}
