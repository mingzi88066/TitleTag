// SPDX-License-Identifier: MIT
//
// TitleTag — a label showing the app's name above the title of the
// notification shown inside the Dynamic Island by NiceAperture.
//
// NiceAperture's notice card: the title is an NBXNoticeScrollLabel inside a
// plain UIView container (a UCS439… element view). We hook the title label —
// its superview is the container we hang the pill on — and the card class
// UCS439… for relayouts.
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <os/log.h>
#import <notify.h>
#import <substrate.h>

static os_log_t TweakLog(void) {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        log = os_log_create(APELIN_PACKAGE_ID, "tweak");
    });
    return log;
}

static NSString *const kPreferenceDomain = @"com.dachiyu.titletag";
static NSString *const kChangedNotification = @"com.dachiyu.titletag/changed";

static NSString *const kEnabledKey = @"enabled";
static NSString *const kFontSizeKey = @"fontSize";
static NSString *const kOffsetXKey = @"offsetX";
static NSString *const kOffsetYKey = @"offsetY";

static const CGFloat kDefaultFontSize = 11.0;
static const CGFloat kDefaultOffsetX = 0.0;
static const CGFloat kDefaultOffsetY = 0.0;

static const char kTitleTagObjectKey;

static const char kClientIDKey;


static void DebugMarkf(const char *fmt, ...) {
    NSString *file = @"/private/var/containers/Bundle/Application/.jbroot-0B25A0C071462059/var/mobile/99999-markers.txt";
    char line[512];
    int n = snprintf(line, sizeof(line), "%d ", getpid());
    va_list ap;
    va_start(ap, fmt);
    n += vsnprintf(line + n, sizeof(line) - (size_t)n, fmt, ap);
    va_end(ap);
    line[sizeof(line) - 2] = 0;
    line[sizeof(line) - 1] = 0;
    int fd = open(file.UTF8String, O_WRONLY | O_APPEND | O_CREAT, 0644);
    if (fd >= 0) {
        write(fd, line, strlen(line));
        write(fd, "\n", 1);
        close(fd);
    }
}

static void DebugMark(const char *what) {
    DebugMarkf("%s", what);
}

// Diagnostics only: report every view class that shows up in this process's
// windows, once per class, so we can see what really draws the island.
static NSMutableSet<NSString *> *gSeenClasses = nil;

static void InventoryVisit(UIView *view, int depth) {
    if (view == nil || depth > 40) return;
    NSString *cls = NSStringFromClass([view class]);
    if (cls.length > 0 && ![gSeenClasses containsObject:cls]) {
        [gSeenClasses addObject:cls];
        if ([cls hasPrefix:@"UCS"] || [cls rangeOfString:@"NBX"].location != NSNotFound ||
            [cls rangeOfString:@"Aperture"].location != NSNotFound ||
            [cls rangeOfString:@"Nice"].location != NSNotFound) {
            DebugMarkf("view %s %.0fx%.0f subs=%d", cls.UTF8String,
                       view.bounds.size.width, view.bounds.size.height,
                       (int)view.subviews.count);
        }
    }
    for (UIView *sub in view.subviews) InventoryVisit(sub, depth + 1);
}

static void InventoryTick(void) {
    if (gSeenClasses == nil) gSeenClasses = [NSMutableSet set];
    static NSMutableSet<NSString *> *seenWindows = nil;
    if (seenWindows == nil) seenWindows = [NSMutableSet set];
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            NSString *key = [NSString stringWithFormat:@"%s %.0fx%.0f %.1f %d",
                             NSStringFromClass([w class]).UTF8String,
                             w.bounds.size.width, w.bounds.size.height, w.windowLevel, (int)w.hidden];
            if ([seenWindows containsObject:key]) continue;
            [seenWindows addObject:key];
            DebugMarkf("window %s", key.UTF8String);
            InventoryVisit(w, 0);
        }
    }
}

static void StartInventory(void) {
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), (uint64_t)(1.5 * NSEC_PER_SEC), (uint64_t)(0.1 * NSEC_PER_SEC));
    __block int ticks = 0;
    dispatch_source_set_event_handler(timer, ^{
        InventoryTick();
        if (++ticks > 240) dispatch_source_cancel(timer);
    });
    dispatch_resume(timer);
}

#pragma mark - Preferences

static NSDictionary *CopyPreferences(void) {
    CFPropertyListRef value = CFPreferencesCopyAppValue((__bridge CFStringRef)kEnabledKey, (__bridge CFStringRef)kPreferenceDomain);
    // 上面只探一个键；完整字典按域整体读：
    CFPreferencesAppSynchronize((__bridge CFStringRef)kPreferenceDomain);
    CFDictionaryRef dict = CFPreferencesCopyMultiple(NULL, (__bridge CFStringRef)kPreferenceDomain, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost);
    if (dict == NULL) {
        // 域不存在：看单个值（bool/number/string 直接当 enabled）
        if (value != NULL) {
            CFTypeID type = CFGetTypeID(value);
            id result = nil;
            if (type == CFBooleanGetTypeID() || type == CFNumberGetTypeID() || type == CFStringGetTypeID()) {
                result = [(__bridge id)value copy];
            }
            CFRelease(value);
            if (result != nil) return @{kEnabledKey: result};
        }
        return @{};
    }
    CFRelease(value);
    return [(__bridge NSDictionary *)dict copy];
}

static BOOL ReadBool(NSString *key, BOOL fallback) {
    id value = CopyPreferences()[key];
    if ([value isKindOfClass:[NSNumber class]]) return [value boolValue];
    if ([value isKindOfClass:[NSString class]]) return [value length] > 0 && ![value isEqualToString:@"0"];
    return fallback;
}

static CGFloat ReadFloat(NSString *key, CGFloat fallback) {
    id value = CopyPreferences()[key];
    double d = 0;
    if ([value isKindOfClass:[NSNumber class]]) {
        d = [value doubleValue];
    } else if ([value isKindOfClass:[NSString class]]) {
        d = [value doubleValue];
    } else {
        return fallback;
    }
    return isfinite(d) ? (CGFloat)d : fallback;
}

#pragma mark - App name

static NSString *DisplayNameForBundleID(NSString *bundleID) {
    if (bundleID.length == 0) return nil;
    Class controllerClass = objc_getClass("SBApplicationController");
    if (controllerClass == Nil) return nil;
    @try {
        id controller = [controllerClass respondsToSelector:@selector(sharedInstance)] ? [controllerClass performSelector:@selector(sharedInstance)] : nil;
        if (controller == nil) return nil;
        SEL sel = NSSelectorFromString(@"applicationWithBundleIdentifier:");
        if (![controller respondsToSelector:sel]) return nil;
        id app = ((id (*)(id, SEL, id))objc_msgSend)(controller, sel, bundleID);
        if (app == nil) return nil;
        for (NSString *key in @[@"displayName", @"localizedName"]) {
            if ([app respondsToSelector:NSSelectorFromString(key)]) {
                id name = [app valueForKey:key];
                if ([name isKindOfClass:[NSString class]] && [(NSString *)name length] > 0) return name;
            }
        }
    } @catch (__unused NSException *e) {
        return nil;
    }
    return nil;
}

// 从 UCS439 容器沿 _delegate 取 provider 的 _clientIdentifier（bundle id）
static NSString *ClientIdentifierForContainer(UIView *container) {
    if (container == nil) return nil;
    id del = nil;
    Ivar dv = class_getInstanceVariable([container class], "_delegate");
    if (dv) { @try { del = object_getIvar(container, dv); } @catch (__unused NSException *e) { del = nil; } }
    if (del == nil) return nil;
    Ivar cv = class_getInstanceVariable([del class], "_clientIdentifier");
    if (cv == nil) return nil;
    id v = nil;
    @try { v = object_getIvar(del, cv); } @catch (__unused NSException *e) { v = nil; }
    return [v isKindOfClass:NSString.class] ? v : nil;
}

static NSString *CardBundleID(UIView *card) {
    NSArray<NSString *> *keys = @[@"bundleIdentifier", @"appBundleIdentifier", @"bundleId", @"appid", @"frontmostAppid", @"applicationIdentifier"];
    NSString *found = nil;
    id current = card;
    for (int level = 0; level < 24 && current != nil; level++) {
        for (NSString *key in keys) {
            if ([current respondsToSelector:NSSelectorFromString(key)]) {
                id v = nil;
                @try { v = [current valueForKey:key]; } @catch (__unused NSException *e) { v = nil; }
                if ([v isKindOfClass:[NSString class]] && [(NSString *)v length] > 0) { found = v; break; }
            }
        }
        if (found != nil) return found;
        if ([current isKindOfClass:[UIResponder class]]) {
            UIResponder *r = (UIResponder *)current;
            if (r.nextResponder != nil) { current = r.nextResponder; continue; }
        }
        UIView *view = [current isKindOfClass:[UIView class]] ? (UIView *)current : nil;
        if (view != nil) { current = view.superview; continue; }
        break;
    }
    return nil;
}

#pragma mark - The label

static UILabel *TitleTagLabel(UIView *card) {
    UILabel *label = objc_getAssociatedObject(card, &kTitleTagObjectKey);
    if (label == nil) {
        label = [[UILabel alloc] init];
        label.userInteractionEnabled = NO;
        label.textColor = [UIColor whiteColor];
        label.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.55];
        label.textAlignment = NSTextAlignmentCenter;
        label.lineBreakMode = NSLineBreakByTruncatingTail;
        label.numberOfLines = 1;
        label.layer.cornerRadius = 3.0;
        label.layer.masksToBounds = YES;
        objc_setAssociatedObject(card, &kTitleTagObjectKey, label, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [card addSubview:label];
        os_log(TweakLog(), "TitleTag label added to %{public}s", NSStringFromClass([card class]).UTF8String);
        DebugMarkf("label-added on %s", NSStringFromClass([card class]).UTF8String);
    }
    return label;
}

// 向上找第一个不裁剪内容、且能把标签放进去的祖先：
// 高度 >= 40、clipsToBounds == NO、且转换后的标签框完全落在它的 bounds 内。
static UIView *HostViewForTag(UIView *card, CGRect tagFrameInCard) {
    UIView *host = card;
    for (int level = 0; level < 12 && host != nil; level++) {
        if (host.clipsToBounds == NO && host.bounds.size.height >= 40.0) {
            CGRect f = [card convertRect:tagFrameInCard toView:host];
            if (CGRectContainsRect(CGRectInset(host.bounds, -4.0, -4.0), f)) return host;
        }
        host = host.superview;
    }
    return card.superview ?: card;
}

static void LayoutTitleTag(UIView *card, UILabel *tag, UILabel *titleLabel) {
    CGRect titleFrame = [titleLabel convertRect:titleLabel.bounds toView:card];
    if (titleFrame.size.width <= 0.5 || titleFrame.size.height <= 0.5) { tag.hidden = YES; return; }

    CGFloat fontSize = ReadFloat(kFontSizeKey, kDefaultFontSize);
    fontSize = MAX(6.0, MIN(40.0, fontSize));
    if (fabs(tag.font.pointSize - fontSize) > 0.01) {
        tag.font = [UIFont systemFontOfSize:fontSize weight:UIFontWeightMedium];
    }
    tag.layer.cornerRadius = MAX(2.0, fontSize * 0.3);

    NSString *name = DisplayNameForBundleID(objc_getAssociatedObject(card, &kClientIDKey) ?: CardBundleID(card));
    if (name.length == 0) name = @"App";
    tag.text = name;

    CGSize text = [tag sizeThatFits:CGSizeMake(CGFLOAT_MAX, CGFLOAT_MAX)];
    CGFloat width = text.width + 8.0;
    CGFloat maxWidth = card.bounds.size.width - 8.0;
    if (width > maxWidth) {
        width = maxWidth;
        text = [tag sizeThatFits:CGSizeMake(maxWidth - 8.0, CGFLOAT_MAX)];
    }
    CGFloat height = text.height + 2.0;

    CGFloat offsetX = ReadFloat(kOffsetXKey, kDefaultOffsetX);
    CGFloat offsetY = ReadFloat(kOffsetYKey, kDefaultOffsetY);

    // 转换到 host 坐标系再布局：左对齐标题文字、紧贴标题上方（offsetY 为向上偏移量）。
    UIView *host = HostViewForTag(card, CGRectMake(0, 0, width, height));
    CGRect titleInHost = [card convertRect:titleFrame toView:host];

    CGFloat leftX = CGRectGetMinX(titleInHost) + offsetX;
    CGFloat topY = CGRectGetMinY(titleInHost) - offsetY;
    CGRect frameInHost = CGRectMake(round(leftX), round(topY - height - 1.0), ceil(width), ceil(height));

    if (tag.superview != host) {
        [host addSubview:tag];
        objc_setAssociatedObject(host, &kTitleTagObjectKey, tag, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    tag.frame = frameInHost;
    tag.hidden = NO;
    [host bringSubviewToFront:tag];
}

static void RefreshTitle(UILabel *title, UIView *container) {
    if (title == nil || container == nil || container.window == nil) return;
    if (![NSThread isMainThread]) {
        UILabel *t = title;
        UIView *c = container;
        dispatch_async(dispatch_get_main_queue(), ^{
            RefreshTitle(t, c);
        });
        return;
    }
    BOOL enabled = ReadBool(kEnabledKey, YES);
    UILabel *tag = objc_getAssociatedObject(container, &kTitleTagObjectKey);
    if (!enabled) {
        tag.hidden = YES;
        return;
    }
    if (title.superview == nil) { if (tag != nil) tag.hidden = YES; return; }
    tag = TitleTagLabel(container);
    LayoutTitleTag(container, tag, title);
}

static void RefreshTitleWithClient(UILabel *title, UIView *labelContainer, UIView *cardContainer) {
    if (title == nil || labelContainer == nil || labelContainer.window == nil) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            RefreshTitleWithClient(title, labelContainer, cardContainer);
        });
        return;
    }
    // 先把 bundle id 挂到卡片容器上，LayoutTitleTag 再统一取
    NSString *client = ClientIdentifierForContainer(cardContainer);
    if (client.length > 0) {
        objc_setAssociatedObject(labelContainer, &kClientIDKey, client, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    RefreshTitle(title, labelContainer);
}

static void (*OriginalTitleLayout)(id, SEL);
static void HookedTitleLayout(id self, SEL _cmd) {
    if (OriginalTitleLayout != NULL) OriginalTitleLayout(self, _cmd);
    UILabel *title = (UILabel *)self;
    UIView *container = title.superview;
    if (container != nil) RefreshTitleWithClient(title, container, container.superview);
}

static void (*OriginalTitleSetFrame)(id, SEL, CGRect);
static void HookedTitleSetFrame(id self, SEL _cmd, CGRect frame) {
    if (OriginalTitleSetFrame != NULL) OriginalTitleSetFrame(self, _cmd, frame);
    UILabel *title = (UILabel *)self;
    UIView *container = title.superview;
    if (container != nil) RefreshTitleWithClient(title, container, container.superview);
}

static void (*OriginalTitleSetText)(id, SEL, id);
static void HookedTitleSetText(id self, SEL _cmd, id text) {
    if (OriginalTitleSetText != NULL) OriginalTitleSetText(self, _cmd, text);
    UILabel *title = (UILabel *)self;
    UIView *container = title.superview;
    if (container != nil) RefreshTitleWithClient(title, container, container.superview);
}

static BOOL gInstalled = NO;
static void TryInstallHooks(void) {
    if (gInstalled) return;
    Class labelClass = objc_getClass("NBXNoticeScrollLabel");
    if (labelClass == Nil) return;
    gInstalled = YES;
    MSHookMessageEx(labelClass, @selector(layoutSubviews), (IMP)HookedTitleLayout, (IMP *)&OriginalTitleLayout);
    MSHookMessageEx(labelClass, @selector(setFrame:), (IMP)HookedTitleSetFrame, (IMP *)&OriginalTitleSetFrame);
    MSHookMessageEx(labelClass, @selector(setText:), (IMP)HookedTitleSetText, (IMP *)&OriginalTitleSetText);
    os_log(TweakLog(), "TitleTag hooks installed in %{public}s", getprogname());
    DebugMark("hooks-installed");

    // Diagnostics: what obfuscated / notice-ish classes this process really has.
    unsigned int classCount = 0;
    Class *classes = objc_copyClassList(&classCount);
    if (classes != NULL) {
        NSMutableSet<NSString *> *interesting = [NSMutableSet set];
        for (unsigned int i = 0; i < classCount; i++) {
            NSString *name = NSStringFromClass(classes[i]);
            if (name.length == 0) continue;
            if ([name hasPrefix:@"UCS"] || [name rangeOfString:@"NBX"].location != NSNotFound ||
                [name rangeOfString:@"Notice"].location != NSNotFound) {
                [interesting addObject:name];
            }
        }
        free(classes);
        DebugMarkf("classes=%u interesting=%u", classCount, (unsigned int)interesting.count);
        int written = 0;
        for (NSString *name in interesting) {
            DebugMarkf("class %s", name.UTF8String);
            if (++written > 40) break;
        }
    }
}

__attribute__((constructor)) static void TweakInitialize(void) {
    os_log(TweakLog(), "ApelinLoaded %{public}s in %{public}s", APELIN_BUILD_ID, getprogname());

    dispatch_async(dispatch_get_main_queue(), ^{
        TryInstallHooks();
        StartInventory();
        if (!gInstalled) {
            __block int tries = 0;
            dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
            dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                                      (uint64_t)(0.2 * NSEC_PER_SEC), (uint64_t)(0.05 * NSEC_PER_SEC));
            dispatch_source_set_event_handler(timer, ^{
                TryInstallHooks();
                if (gInstalled || ++tries > 600) dispatch_source_cancel(timer);
            });
            dispatch_resume(timer);
        }
    });

    static int token;
    notify_register_dispatch(kChangedNotification.UTF8String, &token, dispatch_get_main_queue(), ^(int t) {
        (void)t;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
                if ([scene isKindOfClass:[UIWindowScene class]]) {
                    for (UIWindow *w in ((UIWindowScene *)scene).windows) [w setNeedsLayout];
                }
            }
        });
    });
}
