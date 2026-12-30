// Orbit - Copyright (C) 2026 stefanncm
// Licensed under the GNU General Public License v3.0 or later. See LICENSE.

// Orbit - one tweak for iOS 15, 16 and 17 (Dopamine rootless and RootHide), merged from Orbit16 and Orbit17.
// Has its own settings page (Settings > Orbit, domain com.stefanncm.orbit).
// Every hook checks that the class/method exists first, so a missing class on
// either iOS is skipped and logged instead of crashing SpringBoard.
// Code that only applies to iOS 15/16 is behind gBefore17, so iOS 17 behaves exactly like Orbit17 did.
// A report of what was hooked/missing is written for debugging:
//   SpringBoard: /var/mobile/Documents/Orbit-SpringBoard.txt
//   Phone:       NSLog lines starting with [Orbit] (Console app / oslog)

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <mach-o/dyld.h>
#import <substrate.h>
#import <dlfcn.h>
#import <AudioToolbox/AudioToolbox.h>
#import <sys/utsname.h>

#ifndef ORBIT_VERSION
#define ORBIT_VERSION "dev"
#endif

static NSString *DeviceModel(void) {
    struct utsname u;
    return uname(&u) == 0 ? @(u.machine) : @"?";
}

// YES on iOS 15 and 16, NO on iOS 17 (set first thing in the constructor).
// The fixes written for iOS 16 (Lock Screen date view, Control Center sliders, screenshot sound) apply to iOS 15 too.
static BOOL gBefore17;
// YES on iOS 15. While the constructor runs, dyld holds its loader lock; on iOS 15 scanning every
// class of the SpringBoard frameworks at that moment deadlocked SpringBoard against a FrontBoard
// thread (stackshot 17 Dec 2026). So on iOS 15 those scans wait until the constructor has returned.
static BOOL gIOS15, gDeferScans;

#pragma mark - Prefs

#define LYNX_DOMAIN CFSTR("com.stefanncm.orbit")
static NSDictionary *gPrefs;
static BOOL gIsSpringBoard;

// Folder of the jailbreak root, worked out from where this dylib was loaded from:
//   RootHide: .../.jbroot-XXXX/usr/lib/TweakInject/Orbit.dylib  -> .../.jbroot-XXXX
//   rootless: /var/jb/usr/lib/TweakInject/Orbit.dylib            -> /var/jb
//             (or the real /private/preboot/<hash>/jb-XXXX/procursus/... path behind /var/jb)
static NSString *gDylibPath, *gJBRoot, *gScheme;
static NSString *JBRoot(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Dl_info info;
        NSString *dylib = (dladdr((const void *)&JBRoot, &info) && info.dli_fname) ? @(info.dli_fname) : nil;
        gDylibPath = dylib;
        NSRange r = [dylib rangeOfString:@"/.jbroot-"];
        if (dylib && r.location != NSNotFound) {
            NSRange end = [dylib rangeOfString:@"/" options:0 range:NSMakeRange(r.location + 1, dylib.length - r.location - 1)];
            gJBRoot = end.location != NSNotFound ? [dylib substringToIndex:end.location] : dylib;
            gScheme = @"roothide";
            return;
        }
        gScheme = @"rootless";
        for (NSString *marker in @[@"/usr/lib/TweakInject/", @"/Library/MobileSubstrate/", @"/usr/lib/"]) {
            NSRange m = [dylib rangeOfString:marker];
            if (dylib && m.location != NSNotFound) { gJBRoot = [dylib substringToIndex:m.location]; break; }
        }
        if (!gJBRoot.length && [[NSFileManager defaultManager] fileExistsAtPath:@"/var/jb"]) gJBRoot = @"/var/jb";
        if (!gJBRoot.length) { gJBRoot = @""; gScheme = @"rootful?"; }
    });
    return gJBRoot;
}
static NSString *MirrorPath(void) {
    NSString *root = JBRoot();
    // never without a jbroot: that path would be the real settings file itself
    return root.length ? [root stringByAppendingPathComponent:@"var/mobile/Library/Preferences/com.stefanncm.orbit.plist"] : nil;
}

static void Log(NSString *fmt, ...); // defined below
static void LoadPrefs(void) {
    CFPreferencesAppSynchronize(LYNX_DOMAIN);
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    CFArrayRef keys = CFPreferencesCopyKeyList(LYNX_DOMAIN, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    if (keys) {
        CFDictionaryRef vals = CFPreferencesCopyMultiple(keys, LYNX_DOMAIN, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
        if (vals) { [d addEntriesFromDictionary:(__bridge NSDictionary *)vals]; CFRelease(vals); }
        CFRelease(keys);
    }
    if (d.count == 0) {
        NSDictionary *f = [NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/Preferences/com.stefanncm.orbit.plist"];
        if (f) [d addEntriesFromDictionary:f];
    }
    if (d.count == 0 && gIsSpringBoard) {
        // first run of Orbit: carry the settings over from Orbit16 / Orbit17 (and their older names)
        NSArray *olds = gBefore17 ? @[@"com.stefanncm.orbit16", @"com.stefanncm.orbit17", @"com.local.orbit16"]
                               : @[@"com.stefanncm.orbit17", @"com.stefanncm.orbit16", @"com.local.orbit17", @"com.local.jynx17"];
        for (NSString *oldName in olds) {
            CFStringRef old = (__bridge CFStringRef)oldName;
            CFPreferencesAppSynchronize(old);
            CFArrayRef ok = CFPreferencesCopyKeyList(old, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
            if (!ok) continue;
            CFDictionaryRef ov = CFPreferencesCopyMultiple(ok, old, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
            CFRelease(ok);
            if (!ov) continue;
            NSMutableDictionary *od = [(__bridge NSDictionary *)ov mutableCopy];
            CFRelease(ov);
            [od removeObjectForKey:@"phoneReport"];
            if (!od.count) continue;
            for (NSString *k in od)
                CFPreferencesSetValue((__bridge CFStringRef)k, (__bridge CFPropertyListRef)od[k], LYNX_DOMAIN, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
            CFPreferencesSynchronize(LYNX_DOMAIN, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
            [d addEntriesFromDictionary:od];
            Log(@"moved %lu settings from %@", (unsigned long)od.count, oldName);
            break;
        }
    }
    NSString *mirror = MirrorPath();
    if (gIsSpringBoard) {
        // SpringBoard can read the real prefs; copy them where sandboxed apps can read them.
        if (mirror && d.count) {
            [[NSFileManager defaultManager] createDirectoryAtPath:mirror.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
            NSMutableDictionary *copy = [d mutableCopy];
            [copy removeObjectForKey:@"phoneReport"];
            if ([copy writeToFile:mirror atomically:YES]) {
                // the copy used to live in <jbroot>/var/mobile/Library/Orbit/prefs.plist: remove that old folder
                static dispatch_once_t cleanOnce;
                dispatch_once(&cleanOnce, ^{
                    NSString *oldDir = [[mirror stringByDeletingLastPathComponent].stringByDeletingLastPathComponent stringByAppendingPathComponent:@"Orbit"];
                    if ([[NSFileManager defaultManager] fileExistsAtPath:[oldDir stringByAppendingPathComponent:@"prefs.plist"]])
                        [[NSFileManager defaultManager] removeItemAtPath:oldDir error:nil];
                });
            }
        }
    } else if (mirror) {
        // Sandboxed apps (Phone): prefer the mirror written by SpringBoard.
        NSDictionary *m = [NSDictionary dictionaryWithContentsOfFile:mirror];
        if (m.count) [d setDictionary:m];
    }
    // Master switch (Orbit -> Enabled): when off, every feature reads as off, but the
    // individual choices stay saved and come back when it is turned on again.
    id master = d[@"tweakEnabled"];
    if ([master respondsToSelector:@selector(boolValue)] && ![master boolValue]) d = [@{@"tweakEnabled": @NO} mutableCopy];
    gPrefs = [d copy];
}

static BOOL B(NSString *k) { id v = gPrefs[k]; return [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : NO; }
static NSString *S(NSString *k) { id v = gPrefs[k]; return ([v isKindOfClass:NSString.class] && [v length]) ? v : nil; }

static UIColor *ColorFromHex(NSString *s) {
    if (!s) return nil;
    s = [[s componentsSeparatedByString:@":"] firstObject];
    s = [s stringByReplacingOccurrencesOfString:@"#" withString:@""];
    if (s.length != 6 && s.length != 8) return nil;
    unsigned int v = 0;
    if (![[NSScanner scannerWithString:s] scanHexInt:&v]) return nil;
    CGFloat a = 1.0;
    if (s.length == 8) { a = (v & 0xFF) / 255.0; v >>= 8; }
    return [UIColor colorWithRed:((v >> 16) & 0xFF) / 255.0 green:((v >> 8) & 0xFF) / 255.0 blue:(v & 0xFF) / 255.0 alpha:a];
}

#pragma mark - Report / helpers

static NSMutableString *gReport;
static void Log(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[Orbit] %@", line);
    @synchronized (gReport) { [gReport appendFormat:@"%@\n", line]; }
}

static void WriteReport(void) {
    if (!gIsSpringBoard) {
        @synchronized (gReport) {
            CFPreferencesSetAppValue(CFSTR("phoneReport"), (__bridge CFStringRef)[gReport copy], LYNX_DOMAIN);
            CFPreferencesAppSynchronize(LYNX_DOMAIN);
            [gReport writeToFile:[NSTemporaryDirectory() stringByAppendingPathComponent:@"Orbit-Phone.txt"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
        }
        return;
    }
    @synchronized (gReport) {
        [gReport writeToFile:@"/var/mobile/Documents/Orbit-SpringBoard.txt" atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
}

static BOOL Hook(const char *cls, SEL sel, IMP imp, IMP *orig) {
    Class c = objc_getClass(cls);
    if (!c) { Log(@"MISSING class %s", cls); return NO; }
    if (!class_getInstanceMethod(c, sel)) { Log(@"MISSING -[%s %s]", cls, sel_getName(sel)); return NO; }
    MSHookMessageEx(c, sel, imp, orig);
    Log(@"hooked -[%s %s]", cls, sel_getName(sel));
    return YES;
}

// Class (+) method version of Hook.
static BOOL HookClass(const char *cls, SEL sel, IMP imp, IMP *orig) {
    Class c = objc_getClass(cls);
    if (!c) { Log(@"MISSING class %s", cls); return NO; }
    if (!class_getClassMethod(c, sel)) { Log(@"MISSING +[%s %s]", cls, sel_getName(sel)); return NO; }
    MSHookMessageEx(object_getClass(c), sel, imp, orig);
    Log(@"hooked +[%s %s]", cls, sel_getName(sel));
    return YES;
}

// Finds the class that declares `sel` inside images whose path contains one of `imageHints`.
static Class FindDeclaringClass(SEL sel, NSArray<NSString *> *imageHints) {
    uint32_t n = _dyld_image_count();
    for (uint32_t i = 0; i < n; i++) {
        const char *path = _dyld_get_image_name(i);
        if (!path) continue;
        NSString *p = @(path);
        BOOL match = NO;
        for (NSString *h in imageHints) if ([p containsString:h]) { match = YES; break; }
        if (!match) continue;
        unsigned int count = 0;
        const char **names = objc_copyClassNamesForImage(path, &count);
        for (unsigned int j = 0; j < count; j++) {
            Class c = objc_getClass(names[j]);
            if (!c) continue;
            if (class_getInstanceMethod(c, sel) && !class_getInstanceMethod(class_getSuperclass(c), sel)) {
                free(names);
                return c;
            }
        }
        free(names);
    }
    return Nil;
}

static BOOL HookAnywhere(SEL sel, NSArray *hints, IMP imp, IMP *orig) {
    if (gDeferScans) {
        Log(@"iOS 15: search for -%s runs after startup", sel_getName(sel));
        dispatch_async(dispatch_get_main_queue(), ^{ HookAnywhere(sel, hints, imp, orig); if (gIsSpringBoard) WriteReport(); });
        return YES;
    }
    Class c = FindDeclaringClass(sel, hints);
    if (!c) { Log(@"MISSING any class with -%s", sel_getName(sel)); return NO; }
    MSHookMessageEx(c, sel, imp, orig);
    Log(@"hooked -[%s %s] (found by search)", class_getName(c), sel_getName(sel));
    return YES;
}

// Reads a property or its _ivar, without crashing if neither exists.
// The ivar is tried first (no side effects), then the getter, and only if it returns an object.
static id Get(id obj, NSString *name) {
    if (!obj) return nil;
    Ivar iv0 = class_getInstanceVariable(object_getClass(obj), [@"_" stringByAppendingString:name].UTF8String);
    if (iv0) {
        const char *t0 = ivar_getTypeEncoding(iv0);
        if (t0 && t0[0] == '@') { id v = object_getIvar(obj, iv0); if (v) return v; }
    }
    SEL s = NSSelectorFromString(name);
    if ([obj respondsToSelector:s]) {
        Method m = class_getInstanceMethod(object_getClass(obj), s);
        char rt[8] = {0};
        if (m) method_getReturnType(m, rt, sizeof(rt));
        if (rt[0] == '@') {
            @try { return ((id (*)(id, SEL))objc_msgSend)(obj, s); } @catch (NSException *e) {}
        }
    }
    Ivar iv = class_getInstanceVariable(object_getClass(obj), [@"_" stringByAppendingString:name].UTF8String);
    if (iv) {
        const char *t = ivar_getTypeEncoding(iv);
        if (t && t[0] == '@') return object_getIvar(obj, iv);
    }
    return nil;
}

// Only changes alpha, and only when needed, so it never triggers another layout pass.
static void Hide(id v) {
    if ([v isKindOfClass:UIView.class] && ((UIView *)v).alpha != 0) ((UIView *)v).alpha = 0;
}

static void HideSubviewsOfClass(UIView *root, Class cls) {
    for (UIView *sv in root.subviews) {
        if ([sv isKindOfClass:cls]) Hide(sv);
        HideSubviewsOfClass(sv, cls);
    }
}

#pragma mark - Shared: number pad buttons (Phone keypad + passcode keypad)

static void (*orig_TPNumberPadButton_layoutSubviews)(UIView *, SEL);
static void new_TPNumberPadButton_layoutSubviews(UIView *self, SEL _cmd) {
    orig_TPNumberPadButton_layoutSubviews(self, _cmd);
    BOOL hide = gIsSpringBoard ? B(@"hideNumberButtonBG") : B(@"hideDialerBackground");
    if (hide) {
        UIView *circle = Get(self, @"circleView");
        Hide(circle);
        if (![self.backgroundColor isEqual:UIColor.clearColor]) self.backgroundColor = UIColor.clearColor;
    }
}

static void (*orig_TPNumberPadButton_touchesBegan)(UIView *, SEL, NSSet *, UIEvent *);
static void new_TPNumberPadButton_touchesBegan(UIView *self, SEL _cmd, NSSet *t, UIEvent *e) {
    orig_TPNumberPadButton_touchesBegan(self, _cmd, t, e);
    if (gIsSpringBoard && B(@"usePasscodeButtonFeedback")) {
        UIImpactFeedbackGenerator *g = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [g impactOccurred];
    }
}

#pragma mark - Phone app

static void (*orig_showTabs)(id, SEL, BOOL, BOOL, BOOL, BOOL, BOOL);
static void new_showTabs(id self, SEL _cmd, BOOL fav, BOOL rec, BOOL con, BOOL key, BOOL vm) {
    orig_showTabs(self, _cmd,
                  fav && !B(@"hideFavoritesTab"),
                  rec && !B(@"hideRecentsTab"),
                  con && !B(@"hideContactsTab"),
                  key && !B(@"hideDialerTab"),
                  vm  && !B(@"hideVoicemailTab"));
}

static void (*orig_showTabs2)(id, SEL, BOOL, BOOL, BOOL, BOOL, BOOL, BOOL);
static void new_showTabs2(id self, SEL _cmd, BOOL fav, BOOL rec, BOOL con, BOOL key, BOOL vm, BOOL prewarm) {
    orig_showTabs2(self, _cmd,
                   fav && !B(@"hideFavoritesTab"),
                   rec && !B(@"hideRecentsTab"),
                   con && !B(@"hideContactsTab"),
                   key && !B(@"hideDialerTab"),
                   vm  && !B(@"hideVoicemailTab"), prewarm);
}

static BOOL (*orig_showsThirdPartyRecents)(id, SEL);
static BOOL (*orig_showsThirdPartyRecents2)(id, SEL);
static BOOL new_showsThirdPartyRecents2(id self, SEL _cmd) {
    if (B(@"hideThirdPartyCalls")) return NO;
    return orig_showsThirdPartyRecents2(self, _cmd);
}
static BOOL new_showsThirdPartyRecents(id self, SEL _cmd) {
    if (B(@"hideThirdPartyCalls")) return NO;
    return orig_showsThirdPartyRecents(self, _cmd);
}

static void (*orig_PHBottomBarButton_layoutSubviews)(UIView *, SEL);
static void new_PHBottomBarButton_layoutSubviews(UIView *self, SEL _cmd) {
    orig_PHBottomBarButton_layoutSubviews(self, _cmd);
    if (B(@"hideCallBackground")) {
        self.backgroundColor = UIColor.clearColor;
    } else if (B(@"useCustomCallColor")) {
        UIColor *c = ColorFromHex(S(@"callColor"));
        if (c) self.backgroundColor = c;
    }
}

// Tab removal at the UITabBarController level (works whatever the Phone app's internal tab API is)
static BOOL TabShouldHide(UIViewController *vc) {
    UIViewController *top = [vc isKindOfClass:UINavigationController.class] ? ((UINavigationController *)vc).viewControllers.firstObject : nil;
    NSString *n = [NSString stringWithFormat:@"%@ %@", NSStringFromClass(vc.class), top ? NSStringFromClass(top.class) : @""];
    n = n.lowercaseString;
    if (B(@"hideVoicemailTab") && [n containsString:@"voicemail"]) return YES;
    if (B(@"hideFavoritesTab") && [n containsString:@"favorite"]) return YES;
    if (B(@"hideRecentsTab")   && [n containsString:@"recent"]) return YES;
    if (B(@"hideContactsTab")  && [n containsString:@"contact"]) return YES;
    if (B(@"hideDialerTab")    && ([n containsString:@"dialer"] || [n containsString:@"keypad"])) return YES;
    return NO;
}

// Tab order chosen in Orbit -> Phone -> Tab Order (phoneTabOrder: favorites, recents, contacts, keypad, voicemail)
static NSString *PhoneTabKey(UIViewController *vc) {
    UIViewController *top = [vc isKindOfClass:UINavigationController.class] ? ((UINavigationController *)vc).viewControllers.firstObject : nil;
    NSString *n = [NSString stringWithFormat:@"%@ %@", NSStringFromClass(vc.class), top ? NSStringFromClass(top.class) : @""].lowercaseString;
    if ([n containsString:@"voicemail"]) return @"voicemail";
    if ([n containsString:@"favorite"]) return @"favorites";
    if ([n containsString:@"recent"]) return @"recents";
    if ([n containsString:@"contact"]) return @"contacts";
    if ([n containsString:@"dialer"] || [n containsString:@"keypad"]) return @"keypad";
    return nil;
}
static NSArray *PhoneOrderTabs(NSArray *vcs) {
    NSArray *order = gPrefs[@"phoneTabOrder"];
    if (![order isKindOfClass:NSArray.class] || !order.count || vcs.count < 2) return vcs;
    NSMutableArray *withIdx = [NSMutableArray array];
    [vcs enumerateObjectsUsingBlock:^(UIViewController *vc, NSUInteger i, BOOL *stop) {
        NSString *k = PhoneTabKey(vc);
        NSUInteger pos = k ? [order indexOfObject:k] : NSNotFound;
        [withIdx addObject:@[@(pos == NSNotFound ? 1000 + i : pos), @(i), vc]];
    }];
    [withIdx sortUsingComparator:^NSComparisonResult(NSArray *a, NSArray *b) {
        NSComparisonResult r = [a[0] compare:b[0]];
        return r != NSOrderedSame ? r : [a[1] compare:b[1]];
    }];
    NSMutableArray *out = [NSMutableArray array];
    for (NSArray *e in withIdx) [out addObject:e[2]];
    return out;
}

static void (*orig_setVCs)(UITabBarController *, SEL, NSArray *, BOOL);
static void new_setVCs(UITabBarController *self, SEL _cmd, NSArray *vcs, BOOL animated) {
    NSMutableArray *keep = [NSMutableArray array];
    for (UIViewController *vc in vcs)
        if (!TabShouldHide(vc)) [keep addObject:vc];
    if (keep.count == 0) keep = [vcs mutableCopy]; // never leave the app with no tabs
    static BOOL logged;
    if (!logged && vcs.count > 1) {
        // Phone report: the tab classes this iOS uses and the key each one got (checks the iOS 16 names)
        logged = YES;
        NSMutableArray *parts = [NSMutableArray array];
        for (UIViewController *vc in vcs) {
            UIViewController *top = [vc isKindOfClass:UINavigationController.class] ? ((UINavigationController *)vc).viewControllers.firstObject : nil;
            [parts addObject:[NSString stringWithFormat:@"%@%@%@=%@", NSStringFromClass(vc.class), top ? @"/" : @"", top ? NSStringFromClass(top.class) : @"", PhoneTabKey(vc) ?: @"?"]];
        }
        Log(@"Phone tabs: %@", [parts componentsJoinedByString:@", "]);
    }
    orig_setVCs(self, _cmd, PhoneOrderTabs(keep), animated);
}

// Third-party call filtering at the CallHistory level
static BOOL IsThirdPartyCall(id call) {
    if (![call respondsToSelector:@selector(serviceProvider)]) return NO;
    id prov = ((id (*)(id, SEL))objc_msgSend)(call, @selector(serviceProvider));
    if (![prov isKindOfClass:NSString.class] || ![prov length]) return NO;
    return ![prov hasPrefix:@"com.apple."];
}

static id FilterCalls(id result) {
    if (!B(@"hideThirdPartyCalls") || ![result isKindOfClass:NSArray.class]) return result;
    NSMutableArray *out = [NSMutableArray array];
    for (id c in (NSArray *)result) if (!IsThirdPartyCall(c)) [out addObject:c];
    return out;
}

static void HookCallFilter(const char *clsName) {
    Class c = objc_getClass(clsName);
    if (!c) { Log(@"MISSING class %s", clsName); return; }
    unsigned int n = 0;
    Method *ms = class_copyMethodList(c, &n);
    for (unsigned int i = 0; i < n; i++) {
        SEL sel = method_getName(ms[i]);
        NSString *name = NSStringFromSelector(sel);
        if (![name.lowercaseString containsString:@"calls"]) continue;
        if ([name hasPrefix:@"set"] || [name hasPrefix:@"delete"] || [name hasPrefix:@"remove"] || [name containsString:@"indexPaths"]) continue;
        char rt[8] = {0}; method_getReturnType(ms[i], rt, sizeof(rt));
        if (rt[0] != '@') continue;
        unsigned int args = method_getNumberOfArguments(ms[i]); // includes self, _cmd
        IMP *slot = calloc(1, sizeof(IMP));
        IMP imp = NULL;
        if (args == 2) {
            imp = imp_implementationWithBlock(^id(id self) { return FilterCalls(((id (*)(id, SEL))*slot)(self, sel)); });
        } else if (args == 3) {
            char at[8] = {0}; method_getArgumentType(ms[i], 2, at, sizeof(at));
            if (at[0] != '@') { free(slot); continue; }
            imp = imp_implementationWithBlock(^id(id self, id a) { return FilterCalls(((id (*)(id, SEL, id))*slot)(self, sel, a)); });
        } else { free(slot); continue; }
        MSHookMessageEx(c, sel, imp, slot);
        Log(@"hooked -[%s %@] (call filter)", clsName, name);
    }
    free(ms);
}


// ---- Exact call time in Recents ----
static const void *kExactTimeKey = &kExactTimeKey;

static NSString *ExactTimeString(NSDate *date) {
    static NSDateFormatter *timeF, *fullF;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        timeF = [NSDateFormatter new]; [timeF setLocalizedDateFormatFromTemplate:@"jjmm"];
        fullF = [NSDateFormatter new]; [fullF setLocalizedDateFormatFromTemplate:@"dMMMjjmm"];
    });
    // 0 = smart (today: time only, older: date + time), 1 = always date + time
    BOOL always = [gPrefs[@"exactTimeFormat"] intValue] == 1;
    if (!always && [NSCalendar.currentCalendar isDateInToday:date]) return [timeF stringFromDate:date];
    return [fullF stringFromDate:date];
}

static UILabel *DateLabelInCell(UITableViewCell *cell) {
    for (NSString *k in @[@"callerDateLabel", @"dateLabel", @"callDateLabel", @"timeLabel", @"dateTimeLabel"]) {
        id l = Get(cell, k);
        if ([l isKindOfClass:UILabel.class]) return l;
    }
    // Fallback: the right-most label in the cell (where iOS puts the time)
    UILabel *best = nil;
    NSMutableArray *stack = [NSMutableArray arrayWithObject:cell.contentView];
    while (stack.count) {
        UIView *v = stack.lastObject; [stack removeLastObject];
        for (UIView *sv in v.subviews) {
            if ([sv isKindOfClass:UILabel.class] && ((UILabel *)sv).text.length) {
                CGRect r = [sv convertRect:sv.bounds toView:cell.contentView];
                CGRect br = best ? [best convertRect:best.bounds toView:cell.contentView] : CGRectZero;
                if (!best || CGRectGetMaxX(r) > CGRectGetMaxX(br)) best = (UILabel *)sv;
            }
            [stack addObject:sv];
        }
    }
    return best;
}

static void ApplyExactTime(UITableViewCell *cell) {
    NSString *t = objc_getAssociatedObject(cell, kExactTimeKey);
    if (!t || !B(@"showExactCallTime")) return;
    UILabel *l = DateLabelInCell(cell);
    if (l && ![l.text isEqualToString:t]) l.text = t;
}

static id (*orig_recents_cellForRow)(id, SEL, UITableView *, NSIndexPath *);
static id new_recents_cellForRow(id self, SEL _cmd, UITableView *tv, NSIndexPath *ip) {
    UITableViewCell *cell = orig_recents_cellForRow(self, _cmd, tv, ip);
    if (!B(@"showExactCallTime") || ![cell isKindOfClass:UITableViewCell.class]) return cell;
    static BOOL busy = NO;          // never re-enter (avoids reload loops)
    if (busy) return cell;
    busy = YES;
    @try {
        // 1. Ask the cell itself for its call (no extra work for the controller)
        id call = nil;
        for (NSString *k in @[@"recentCall", @"call", @"callItem", @"item", @"recentsItem"]) {
            call = Get(cell, k);
            if (call) break;
        }
        // PHRecentsItem wraps a CHRecentCall
        if (call && !Get(call, @"date")) {
            id inner = Get(call, @"recentCall") ?: Get(call, @"call");
            if (inner) call = inner;
        }
        // 2. Fall back to the controller's cached array, read via its ivar first (no getter side effects)
        if (!call) {
            id calls = Get(self, @"recentCalls");
            if ([calls isKindOfClass:NSArray.class] && ip.section == 0 && ip.row < (NSInteger)[calls count]) call = calls[ip.row];
        }
        id date = Get(call, @"date");
        if ([date isKindOfClass:NSDate.class]) {
            objc_setAssociatedObject(cell, kExactTimeKey, ExactTimeString(date), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            ApplyExactTime(cell);
        }
    } @catch (__unused NSException *e) {
    }
    busy = NO;
    return cell;
}

static void (*orig_recentsCell_layout)(UITableViewCell *, SEL);
static void new_recentsCell_layout(UITableViewCell *self, SEL _cmd) { orig_recentsCell_layout(self, _cmd); ApplyExactTime(self); }

static NSArray *kPhoneImages(void) { return @[@"MobilePhone", @"PhoneUI", @"TelephonyUI", @"MobilePhoneUI", @"CallHistory"]; }

static void InitPhone(void) {
    HookAnywhere(@selector(showFavoritesTab:recentsTab:contactsTab:keypadTab:voicemailTab:), kPhoneImages(),
                 (IMP)new_showTabs, (IMP *)&orig_showTabs);
    HookAnywhere(@selector(showsThirdPartyRecents), kPhoneImages(),
                 (IMP)new_showsThirdPartyRecents, (IMP *)&orig_showsThirdPartyRecents);
    Hook("UITabBarController", @selector(setViewControllers:animated:), (IMP)new_setVCs, (IMP *)&orig_setVCs);
    HookCallFilter("CHManager");
    HookCallFilter("PHRecentsController");
    Hook("PhoneTabBarController", @selector(showFavoritesTab:recentsTab:contactsTab:keypadTab:voicemailTab:prewarm:), (IMP)new_showTabs2, (IMP *)&orig_showTabs2);
    Hook("MobilePhoneApplication", @selector(showsThirdPartyRecents), (IMP)new_showsThirdPartyRecents2, (IMP *)&orig_showsThirdPartyRecents2);
    Hook("MPRecentsTableViewController", @selector(tableView:cellForRowAtIndexPath:), (IMP)new_recents_cellForRow, (IMP *)&orig_recents_cellForRow);
    Hook("MPRecentsTableViewCell", @selector(layoutSubviews), (IMP)new_recentsCell_layout, (IMP *)&orig_recentsCell_layout);
    Hook("PHBottomBarButton", @selector(layoutSubviews), (IMP)new_PHBottomBarButton_layoutSubviews, (IMP *)&orig_PHBottomBarButton_layoutSubviews);
    Hook("TPNumberPadButton", @selector(layoutSubviews), (IMP)new_TPNumberPadButton_layoutSubviews, (IMP *)&orig_TPNumberPadButton_layoutSubviews);
}

#pragma mark - SpringBoard / Lock Screen

// Charging battery popup
static void (*orig_charging1)(id, SEL, BOOL, BOOL, BOOL);
static void new_charging1(id self, SEL _cmd, BOOL visible, BOOL showBattery, BOOL animated) {
    if (B(@"hideBatteryView")) return;
    orig_charging1(self, _cmd, visible, showBattery, animated);
}
static void (*orig_charging2)(id, SEL, BOOL, BOOL, BOOL, BOOL);
static void new_charging2(id self, SEL _cmd, BOOL visible, BOOL pack, BOOL showBattery, BOOL animated) {
    if (B(@"hideBatteryView")) return;
    orig_charging2(self, _cmd, visible, pack, showBattery, animated);
}

static void ApplyUnlockText(UIView *cta);

// CC grabber + "Swipe up to open"
static void (*orig_Teachable_layoutSubviews)(UIView *, SEL);
static void new_Teachable_layoutSubviews(UIView *self, SEL _cmd) {
    orig_Teachable_layoutSubviews(self, _cmd);
    if (B(@"hideCCGrabber")) {
        Hide(Get(self, @"controlCenterGrabberView"));
        Hide(Get(self, @"controlCenterGrabberContainerView"));
    }
    if (B(@"hidePressToUnlock")) {
        Hide(Get(self, @"callToActionLabelContainerView"));
        Hide(Get(self, @"callToActionLabel"));
    } else {
        id cta = Get(self, @"callToActionLabel");
        if ([cta isKindOfClass:UIView.class]) ApplyUnlockText(cta);
        else {
            id container = Get(self, @"callToActionLabelContainerView");
            if ([container isKindOfClass:UIView.class]) ApplyUnlockText(container);
        }
    }
}

// Custom unlock text
static void (*orig_CTA_setText)(id, SEL, NSString *, id, BOOL);
static void new_CTA_setText(id self, SEL _cmd, NSString *text, id lang, BOOL animated) {
    NSString *custom = S(@"swipeuptext");
    if (B(@"useCustomSwipeToUnlock") && custom && text.length) text = custom;
    orig_CTA_setText(self, _cmd, text, lang, animated);
}

// iOS 16/17: the visible text can live in an inner legibility label; enforce the custom text there.
static NSString *CustomUnlockText(void) {
    NSString *t = S(@"swipeuptext");
    return (B(@"useCustomSwipeToUnlock") && t.length) ? t : nil;
}
static void ApplyUnlockText(UIView *cta) {
    NSString *t = CustomUnlockText();
    if (!t) return;
    for (NSString *k in @[@"label", @"textLabel", @"legibilityLabel"]) {
        id inner = Get(cta, k);
        if ([inner respondsToSelector:@selector(setString:)]) {
            id cur = [inner respondsToSelector:@selector(string)] ? ((id (*)(id, SEL))objc_msgSend)(inner, @selector(string)) : nil;
            if (![cur isEqual:t]) ((void (*)(id, SEL, id))objc_msgSend)(inner, @selector(setString:), t);
        } else if ([inner isKindOfClass:UILabel.class] && ![((UILabel *)inner).text isEqualToString:t]) {
            ((UILabel *)inner).text = t;
        }
    }
    // Fallback: any UILabel inside
    NSMutableArray *stack = [NSMutableArray arrayWithObject:cta];
    while (stack.count) {
        UIView *v = stack.lastObject; [stack removeLastObject];
        for (UIView *sv in v.subviews) {
            if ([sv isKindOfClass:UILabel.class] && ((UILabel *)sv).text.length && ![((UILabel *)sv).text isEqualToString:t]) ((UILabel *)sv).text = t;
            [stack addObject:sv];
        }
    }
}
static void (*orig_CTA_layout)(UIView *, SEL);
static void new_CTA_layout(UIView *self, SEL _cmd) {
    orig_CTA_layout(self, _cmd);
    ApplyUnlockText(self);
}
static void (*orig_CTA_setText1)(id, SEL, NSString *);
static void new_CTA_setText1(id self, SEL _cmd, NSString *text) {
    NSString *t = CustomUnlockText();
    orig_CTA_setText1(self, _cmd, (t && text.length) ? t : text);
}

// Generic "hide this view" hooks
static void (*orig_PageControl_layout)(UIView *, SEL);
static void new_PageControl_layout(UIView *self, SEL _cmd) { orig_PageControl_layout(self, _cmd); if (B(@"hideLSPageDots")) Hide(self); }

static void (*orig_ProudLock_layout)(UIView *, SEL);
static void new_ProudLock_layout(UIView *self, SEL _cmd) { orig_ProudLock_layout(self, _cmd); if (B(@"hideLSLock")) Hide(self); }

static void (*orig_StatusText_layout)(UIView *, SEL);
static void new_StatusText_layout(UIView *self, SEL _cmd) { orig_StatusText_layout(self, _cmd); if (B(@"hideLegalText")) Hide(self); }


static void (*orig_TimeView_layout)(UIView *, SEL);
static BOOL IsTimeView(UIView *v) { Class c = objc_getClass("CSProminentTimeView"); return c && [v isKindOfClass:c] && ![NSStringFromClass(v.class) containsString:@"Date"]; }
static BOOL IsDateView(UIView *v) { Class c = objc_getClass("CSProminentSubtitleDateView"); return c && [v isKindOfClass:c]; }
static void new_TimeView_layout(UIView *self, SEL _cmd) { orig_TimeView_layout(self, _cmd); if (B(@"hideLockscreenClock") && IsTimeView(self)) Hide(self); }

static void (*orig_DateSub_layout)(UIView *, SEL);
static void new_DateSub_layout(UIView *self, SEL _cmd) { orig_DateSub_layout(self, _cmd); if (B(@"hideLockscreenDateLabel")) Hide(self); }

// Lock screen date line: CSProminentSubtitleDateView (CoverSheetKit on iOS 16)
static void (*orig_SubDate_layout)(UIView *, SEL);
static void new_SubDate_layout(UIView *self, SEL _cmd) { orig_SubDate_layout(self, _cmd); if (B(@"hideLockscreenDateLabel") && IsDateView(self)) Hide(self); }
static void (*orig_SubDate_setAlpha)(UIView *, SEL, CGFloat);
static void new_SubDate_setAlpha(UIView *self, SEL _cmd, CGFloat a) { orig_SubDate_setAlpha(self, _cmd, (B(@"hideLockscreenDateLabel") && IsDateView(self)) ? 0 : a); }
static void (*orig_SubDate_didMove)(UIView *, SEL);
static void new_SubDate_didMove(UIView *self, SEL _cmd) { orig_SubDate_didMove(self, _cmd); if (B(@"hideLockscreenDateLabel") && IsDateView(self)) Hide(self); }


// iOS 16: the clock lives in CoverSheetKit (CSProminentDisplayView with _timeView and _subtitleView),
// hosted by SBFLockScreenDateView (_timeLabel, _dateSubtitleView). Hide the parts from the containers too,
// in case the element views themselves aren't laid out again.
static void (*orig_ProminentDisplay_layout)(UIView *, SEL);
static void new_ProminentDisplay_layout(UIView *self, SEL _cmd) {
    orig_ProminentDisplay_layout(self, _cmd);
    if (B(@"hideLockscreenClock")) Hide(Get(self, @"timeView"));
    if (B(@"hideLockscreenDateLabel")) {
        id sub = Get(self, @"subtitleView");
        if ([sub isKindOfClass:UIView.class] && IsDateView(sub)) Hide(sub);
    }
}
static void (*orig_LSDateView_layout)(UIView *, SEL);
static void new_LSDateView_layout(UIView *self, SEL _cmd) {
    orig_LSDateView_layout(self, _cmd);
    if (B(@"hideLockscreenClock")) Hide(Get(self, @"timeLabel"));
    if (B(@"hideLockscreenDateLabel")) Hide(Get(self, @"dateSubtitleView"));
}

// CoverSheetKit can load after the tweak: hook its views when it shows up.
static void TryHookProminent(void) {
    static BOOL timeDone, dateDone, displayDone;
    if (!timeDone && objc_getClass("CSProminentTimeView")) {
        Hook("CSProminentTimeView", @selector(layoutSubviews), (IMP)new_TimeView_layout, (IMP *)&orig_TimeView_layout);
        timeDone = YES;
    }
    if (!dateDone && objc_getClass("CSProminentSubtitleDateView")) {
        Hook("CSProminentSubtitleDateView", @selector(layoutSubviews), (IMP)new_SubDate_layout, (IMP *)&orig_SubDate_layout);
        Hook("CSProminentSubtitleDateView", @selector(setAlpha:), (IMP)new_SubDate_setAlpha, (IMP *)&orig_SubDate_setAlpha);
        Hook("CSProminentSubtitleDateView", @selector(didMoveToWindow), (IMP)new_SubDate_didMove, (IMP *)&orig_SubDate_didMove);
        dateDone = YES;
    }
    if (gBefore17 && !displayDone && objc_getClass("CSProminentDisplayView")) {
        Hook("CSProminentDisplayView", @selector(layoutSubviews), (IMP)new_ProminentDisplay_layout, (IMP *)&orig_ProminentDisplay_layout);
        displayDone = YES;
    }
}
static void CoverSheetKitAdded(const struct mach_header *mh, intptr_t slide) {
    Dl_info info;
    if (!dladdr(mh, &info) || !info.dli_fname || !strstr(info.dli_fname, "CoverSheetKit")) return;
    dispatch_async(dispatch_get_main_queue(), ^{ TryHookProminent(); WriteReport(); });
}

// Passcode keypad buttons
static void (*orig_setShowsEmergency)(id, SEL, BOOL);
static void new_setShowsEmergency(id self, SEL _cmd, BOOL v) { orig_setShowsEmergency(self, _cmd, v && !B(@"hideEmergencyButton")); }
static void (*orig_setShowsBackspace)(id, SEL, BOOL);
static void new_setShowsBackspace(id self, SEL _cmd, BOOL v) { orig_setShowsBackspace(self, _cmd, v && !B(@"hideBackspaceButton")); }
static void (*orig_setShowsCancel)(id, SEL, BOOL);
static void new_setShowsCancel(id self, SEL _cmd, BOOL v) { orig_setShowsCancel(self, _cmd, v && !B(@"hideCancelButton")); }

static void (*orig_NumberPad_layout)(UIView *, SEL);
static void new_NumberPad_layout(UIView *self, SEL _cmd) {
    orig_NumberPad_layout(self, _cmd);
    if (B(@"hideEmergencyButton")) Hide(Get(self, @"emergencyCallButton"));
    if (B(@"hideBackspaceButton")) Hide(Get(self, @"backspaceButton"));
    if (B(@"hideCancelButton"))    Hide(Get(self, @"cancelButton"));
}

// "Enter Passcode" title
static void (*orig_PasscodeView_layout)(UIView *, SEL);
static void new_PasscodeView_layout(UIView *self, SEL _cmd) {
    orig_PasscodeView_layout(self, _cmd);
    id title = Get(self, @"statusTitleView");
    if (B(@"hideEnterPasscode")) {
        Hide(title);
    } else if (B(@"useCustomPasscodeText") && S(@"customPasscodeText") && [title isKindOfClass:UILabel.class]) {
        ((UILabel *)title).text = S(@"customPasscodeText");
    }
}

// Flashlight / camera quick actions
static void (*orig_QuickActions_layout)(UIView *, SEL);
static void new_QuickActions_layout(UIView *self, SEL _cmd) {
    orig_QuickActions_layout(self, _cmd);
    UIView *flash = Get(self, @"flashlightButton");
    UIView *cam = Get(self, @"cameraButton");
    if (B(@"hideQAFlashlight")) Hide(flash);
    if (B(@"hideQACamera")) Hide(cam);
    for (UIView *b in @[flash ?: [NSNull null], cam ?: [NSNull null]]) {
        if (![b isKindOfClass:UIView.class]) continue;
        if (B(@"hideQuickActionImages")) HideSubviewsOfClass(b, UIImageView.class);
        if (B(@"hideQABlur")) {
            HideSubviewsOfClass(b, UIVisualEffectView.class);
            Class mt = objc_getClass("MTMaterialView");
            if (mt) HideSubviewsOfClass(b, mt);
        }
    }
}

// Icon fly-in after unlock
static BOOL (*orig_iconsFlyIn)(id, SEL);
static BOOL new_iconsFlyIn(id self, SEL _cmd) { return B(@"disableIconFlyIn") ? NO : orig_iconsFlyIn(self, _cmd); }

// Lock screen camera swipe
// Only the swipe is blocked: the camera page is the right-most page of the Lock Screen's scroll view,
// so the scroll view is kept from moving onto it. The camera capability itself stays on, so the
// Camera quick-action button keeps working (it used to turn grey when the capability was switched off).
static void (*orig_CSScroll_setBounds)(UIScrollView *, SEL, CGRect);
static void new_CSScroll_setBounds(UIScrollView *self, SEL _cmd, CGRect b) {
    // Only while the FINGER moves the page (drag, or the glide right after it). The Camera button
    // opens the camera by scrolling to the camera page in code, and that must keep working.
    UIGestureRecognizerState ps = self.panGestureRecognizer.state;
    BOOL byFinger = self.isTracking || self.isDragging || self.isDecelerating
                 || ps == UIGestureRecognizerStateBegan || ps == UIGestureRecognizerStateChanged;
    if (B(@"disableLSCamera") && byFinger) {
        CGFloat w = self.bounds.size.width;
        if (w > 0 && self.contentSize.width >= 2 * w - 1) {
            CGFloat limit = self.contentSize.width - 2 * w; // start of the page before the camera page
            if (b.origin.x > limit) b.origin.x = limit;
        }
    }
    orig_CSScroll_setBounds(self, _cmd, b);
}

// Lock screen swipe to the widgets (Today) page
// CoverSheet asks its context for the Today (widgets) page; "none" means no widgets page.
static id (*orig_todayIfAvailable)(id, SEL);
static id new_todayIfAvailable(id self, SEL _cmd) {
    if (B(@"disableTodayViewLockscreen")) {
        return nil;
    }
    return orig_todayIfAvailable(self, _cmd);
}

static BOOL (*orig_allowsToday2)(id, SEL, id *);
static BOOL new_allowsToday2(id self, SEL _cmd, id *explanation) {
    if (B(@"disableTodayViewLockscreen")) {
        return NO;
    }
    return orig_allowsToday2(self, _cmd, explanation);
}
static BOOL (*orig_allowsToday)(id, SEL, id *);
static BOOL new_allowsToday(id self, SEL _cmd, id *explanation) {
    if (B(@"disableTodayViewLockscreen")) {
        return NO;
    }
    return orig_allowsToday(self, _cmd, explanation);
}


static NSArray *kSBImages(void) { return @[@"SpringBoard", @"CoverSheet", @"SpringBoardUIServices", @"SpringBoardFoundation", @"SpringBoardHome"]; }

static void InitSpringBoard(void) {
    Hook("CSCoverSheetViewController", @selector(_transitionChargingViewToVisible:showBattery:animated:), (IMP)new_charging1, (IMP *)&orig_charging1);
    Hook("CSCoverSheetViewController", @selector(_transitionChargingViewToVisible:suppressedByPack:showBattery:animated:), (IMP)new_charging2, (IMP *)&orig_charging2);
    Hook("CSTeachableMomentsContainerView", @selector(layoutSubviews), (IMP)new_Teachable_layoutSubviews, (IMP *)&orig_Teachable_layoutSubviews);
    Hook("SBUICallToActionLabel", @selector(setText:forLanguage:animated:), (IMP)new_CTA_setText, (IMP *)&orig_CTA_setText);
    Hook("SBUICallToActionLabel", @selector(layoutSubviews), (IMP)new_CTA_layout, (IMP *)&orig_CTA_layout);
    Hook("SBUICallToActionLabel", @selector(setText:), (IMP)new_CTA_setText1, (IMP *)&orig_CTA_setText1);
    Hook("CSPageControl", @selector(layoutSubviews), (IMP)new_PageControl_layout, (IMP *)&orig_PageControl_layout);
    Hook("SBUIProudLockIconView", @selector(layoutSubviews), (IMP)new_ProudLock_layout, (IMP *)&orig_ProudLock_layout);
    Hook("CSStatusTextView", @selector(layoutSubviews), (IMP)new_StatusText_layout, (IMP *)&orig_StatusText_layout);
    TryHookProminent();
    if (!gIOS15 && !objc_getClass("CSProminentTimeView")) { Log(@"CoverSheetKit not loaded yet: lock screen clock hooks wait for it"); _dyld_register_func_for_add_image(CoverSheetKitAdded); }
    Hook("SBFLockScreenDateSubtitleView", @selector(layoutSubviews), (IMP)new_DateSub_layout, (IMP *)&orig_DateSub_layout);
    if (gBefore17) Hook("SBFLockScreenDateView", @selector(layoutSubviews), (IMP)new_LSDateView_layout, (IMP *)&orig_LSDateView_layout);
    Hook("SBUIPasscodeLockNumberPad", @selector(setShowsEmergencyCallButton:), (IMP)new_setShowsEmergency, (IMP *)&orig_setShowsEmergency);
    Hook("SBUIPasscodeLockNumberPad", @selector(setShowsBackspaceButton:), (IMP)new_setShowsBackspace, (IMP *)&orig_setShowsBackspace);
    Hook("SBUIPasscodeLockNumberPad", @selector(setShowsCancelButton:), (IMP)new_setShowsCancel, (IMP *)&orig_setShowsCancel);
    Hook("SBUIPasscodeLockNumberPad", @selector(layoutSubviews), (IMP)new_NumberPad_layout, (IMP *)&orig_NumberPad_layout);
    Hook("SBUIPasscodeLockViewWithKeypad", @selector(layoutSubviews), (IMP)new_PasscodeView_layout, (IMP *)&orig_PasscodeView_layout);
    Hook("CSQuickActionsView", @selector(layoutSubviews), (IMP)new_QuickActions_layout, (IMP *)&orig_QuickActions_layout);
    Hook("CSCoverSheetTransitionSettings", @selector(iconsFlyIn), (IMP)new_iconsFlyIn, (IMP *)&orig_iconsFlyIn);
    Hook("CSScrollView", @selector(setBounds:), (IMP)new_CSScroll_setBounds, (IMP *)&orig_CSScroll_setBounds);
    HookAnywhere(@selector(_allowsCapabilityLockScreenTodayViewWithExplanation:), kSBImages(), (IMP)new_allowsToday, (IMP *)&orig_allowsToday);
    HookAnywhere(NSSelectorFromString(@"_allowsCapabilityTodayViewWithExplanation:"), kSBImages(), (IMP)new_allowsToday2, (IMP *)&orig_allowsToday2);
    Hook("SBDefaultCoverSheetContext", NSSelectorFromString(@"_todayViewControllerIfAvailable"), (IMP)new_todayIfAvailable, (IMP *)&orig_todayIfAvailable);
    Hook("TPNumberPadButton", @selector(layoutSubviews), (IMP)new_TPNumberPadButton_layoutSubviews, (IMP *)&orig_TPNumberPadButton_layoutSubviews);
    Hook("TPNumberPadButton", @selector(touchesBegan:withEvent:), (IMP)new_TPNumberPadButton_touchesBegan, (IMP *)&orig_TPNumberPadButton_touchesBegan);
}


#pragma mark - SpringBoard section

static BOOL IsFolderIconObj(id icon);
static id Call0(id obj, NSString *selName) {
    SEL sel = NSSelectorFromString(selName);
    if (!obj || ![obj respondsToSelector:sel]) return nil;
    Method m = class_getInstanceMethod(object_getClass(obj), sel);
    char rt[8] = {0}; if (m) method_getReturnType(m, rt, sizeof(rt));
    if (rt[0] != '@') return nil;
    @try { return ((id (*)(id, SEL))objc_msgSend)(obj, sel); } @catch (NSException *e) { return nil; }
}

static NSString *IconBundleID(id icon) {
    for (NSString *k in @[@"applicationBundleID", @"applicationBundleIdentifier", @"leafIdentifier", @"displayIdentifier", @"bundleIdentifier"]) {
        id v = Call0(icon, k) ?: Get(icon, k);
        if ([v isKindOfClass:NSString.class] && [v length] && [v containsString:@"."]) return v;
    }
    id app = Call0(icon, @"application");
    id v = Call0(app, @"bundleIdentifier");
    return [v isKindOfClass:NSString.class] ? v : nil;
}

static NSArray *FolderAppBundleIDs(id folderIcon, NSUInteger max) {
    NSMutableArray *ids = [NSMutableArray array];
    id folder = Call0(folderIcon, @"folder") ?: Get(folderIcon, @"folder");
    NSMutableArray *icons = [NSMutableArray array];
    NSArray *lists = Call0(folder, @"lists");
    if ([lists isKindOfClass:NSArray.class])
        for (id list in lists) { id li = Call0(list, @"icons"); if ([li isKindOfClass:NSArray.class]) [icons addObjectsFromArray:li]; }
    if (!icons.count)
        for (NSString *k in @[@"orderedIcons", @"allIcons", @"icons"]) {
            id all = Call0(folder, k);
            if ([all isKindOfClass:NSSet.class]) all = [all allObjects];
            if ([all isKindOfClass:NSArray.class] && [all count]) { [icons addObjectsFromArray:all]; break; }
        }
    for (id icon in icons) {
        if (IsFolderIconObj(icon)) continue;
        NSString *bid = IconBundleID(icon);
        if (bid && ![ids containsObject:bid]) [ids addObject:bid];
        if (ids.count >= max) break;
    }
    return ids;
}

static BOOL IsFolderIconObj(id icon) {
    return [icon respondsToSelector:@selector(isFolderIcon)] && ((BOOL (*)(id, SEL))objc_msgSend)(icon, @selector(isFolderIcon));
}
static BOOL IsFolderIcon(id icon) {
    return [icon respondsToSelector:@selector(isFolderIcon)] && ((BOOL (*)(id, SEL))objc_msgSend)(icon, @selector(isFolderIcon));
}

static UIImage *AppIconImage(NSString *bid) {
    if (![UIImage respondsToSelector:NSSelectorFromString(@"_applicationIconImageForBundleIdentifier:format:scale:")]) return nil;
    return ((id (*)(id, SEL, id, int, CGFloat))objc_msgSend)(UIImage.class, NSSelectorFromString(@"_applicationIconImageForBundleIdentifier:format:scale:"), bid, 2, UIScreen.mainScreen.scale);
}

static NSString *AppName(NSString *bid) {
    Class ctl = objc_getClass("SBApplicationController");
    id shared = ctl ? ((id (*)(id, SEL))objc_msgSend)(ctl, NSSelectorFromString(@"sharedInstance")) : nil;
    id app = shared ? ((id (*)(id, SEL, id))objc_msgSend)(shared, NSSelectorFromString(@"applicationWithBundleIdentifier:"), bid) : nil;
    NSString *name = Get(app, @"displayName");
    return [name isKindOfClass:NSString.class] ? name : bid;
}

// --- Lock gesture ---
@interface OrbLockGestureHandler : NSObject <UIGestureRecognizerDelegate>
@end
@implementation OrbLockGestureHandler
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldReceiveTouch:(UITouch *)t {
    if (!B(@"doubleTapLock")) return NO;
    NSInteger taps = [gPrefs[@"lockTapAmount"] integerValue] == 3 ? 3 : 2;
    if ([g isKindOfClass:UITapGestureRecognizer.class] && ((UITapGestureRecognizer *)g).numberOfTapsRequired != taps) return NO;
    Class iconViewCls = objc_getClass("SBIconView");
    for (UIView *v = t.view; v; v = v.superview) {
        NSString *n = NSStringFromClass(v.class);
        if ([v isKindOfClass:UIControl.class] || (iconViewCls && [v isKindOfClass:iconViewCls])) return NO;
        if ([n containsString:@"Widget"] || [n containsString:@"Dock"] || [n containsString:@"Floaty"] ||
            [n containsString:@"FolderIcon"] || [n containsString:@"PageControl"] || [n containsString:@"SearchBar"] ||
            [n containsString:@"Stack"]) return NO;
        if ([n isEqualToString:@"SBFolderView"] || [n isEqualToString:@"SBFloatyFolderView"]) return NO; // an open folder (not SBRootFolderView)
    }
    return YES;
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)o { return YES; }
- (void)fire:(UITapGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateRecognized || !B(@"doubleTapLock")) return;
    id app = UIApplication.sharedApplication;
    SEL lock = NSSelectorFromString(@"_simulateLockButtonPress");
    if ([app respondsToSelector:lock]) ((void (*)(id, SEL))objc_msgSend)(app, lock);
}
@end
static OrbLockGestureHandler *gLockHandler;
static const void *kLockGestureKey = &kLockGestureKey;

static void (*orig_HomeScreen_didMove)(UIView *, SEL);
static void new_HomeScreen_didMove(UIView *self, SEL _cmd) {
    orig_HomeScreen_didMove(self, _cmd);
    if (!self.window || objc_getAssociatedObject(self, kLockGestureKey)) return;
    if (!gLockHandler) gLockHandler = [OrbLockGestureHandler new];
    for (NSNumber *n in @[@2, @3]) {
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:gLockHandler action:@selector(fire:)];
        tap.numberOfTapsRequired = n.integerValue;
        tap.cancelsTouchesInView = NO;
        tap.delaysTouchesEnded = NO;
        tap.delegate = gLockHandler;
        [self addGestureRecognizer:tap];
    }
    objc_setAssociatedObject(self, kLockGestureKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// --- Folder apps menu ---
#define Orb_FOLDER_SHORTCUT @"com.stefanncm.orbit.folder-app"
static NSArray *FolderShortcutItems(id icon) {
    Class itemCls = objc_getClass("SBSApplicationShortcutItem");
    Class iconCls = objc_getClass("SBSApplicationShortcutCustomImageIcon");
    NSMutableArray *out = [NSMutableArray array];
    if (!itemCls) return out;
    for (NSString *bid in FolderAppBundleIDs(icon, 12)) {
        id it = [itemCls new];
        [it setValue:Orb_FOLDER_SHORTCUT forKey:@"type"];
        [it setValue:AppName(bid) forKey:@"localizedTitle"];
        [it setValue:bid forKey:@"bundleIdentifierToLaunch"];
        UIImage *img = AppIconImage(bid);
        if (img && iconCls) {
            id ic = ((id (*)(id, SEL, id))objc_msgSend)([iconCls alloc], NSSelectorFromString(@"initWithImagePNGData:"), UIImagePNGRepresentation(img));
            if (ic) [it setValue:ic forKey:@"icon"];
        }
        [out addObject:it];
    }
    return out;
}

static BOOL HasOurItems(NSArray *items) {
    for (id it in items) if ([Get(it, @"type") isEqual:Orb_FOLDER_SHORTCUT]) return YES;
    return NO;
}

// iOS 16/17 also filter/compose items here; add the folder apps if they were dropped.
static id (*orig_proposedItems)(id, SEL, id, id);
static id new_proposedItems(id self, SEL _cmd, id iconView, id proposed) {
    id items = orig_proposedItems(self, _cmd, iconView, proposed);
    if (!B(@"folderAppMenu")) return items;
    id icon = Get(iconView, @"icon");
    if (!IsFolderIcon(icon) || ([items isKindOfClass:NSArray.class] && HasOurItems(items))) return items;
    NSMutableArray *out = [FolderShortcutItems(icon) mutableCopy];
    if ([items isKindOfClass:NSArray.class]) [out addObjectsFromArray:items];
    return out;
}

static id (*orig_IconView_shortcuts)(id, SEL);
static id new_IconView_shortcuts(id self, SEL _cmd) {
    id items = orig_IconView_shortcuts(self, _cmd);
    if (!B(@"folderAppMenu")) return items;
    id icon = Get(self, @"icon");
    if (!IsFolderIcon(icon)) return items;
    NSMutableArray *out = [FolderShortcutItems(icon) mutableCopy];
    if ([items isKindOfClass:NSArray.class]) [out addObjectsFromArray:items];
    return out;
}

static void LaunchApp(NSString *bid) {
    id app = UIApplication.sharedApplication;
    SEL s = NSSelectorFromString(@"launchApplicationWithIdentifier:suspended:");
    if ([app respondsToSelector:s]) ((BOOL (*)(id, SEL, id, BOOL))objc_msgSend)(app, s, bid, NO);
}

static BOOL (*orig_shouldActivateShortcut)(id, SEL, id, id, NSInteger);
static BOOL new_shouldActivateShortcut(id self, SEL _cmd, id iconView, id item, NSInteger idx) {
    NSString *type = Get(item, @"type");
    if ([type isEqualToString:Orb_FOLDER_SHORTCUT]) {
        NSString *bid = Get(item, @"bundleIdentifierToLaunch");
        if ([bid isKindOfClass:NSString.class]) LaunchApp(bid);
        return NO;
    }
    return orig_shouldActivateShortcut(self, _cmd, iconView, item, idx);
}

// --- Auto close folders ---
static void CloseOpenFolder(void) {
    Class ic = objc_getClass("SBIconController");
    id ctl = ic ? ((id (*)(id, SEL))objc_msgSend)(ic, NSSelectorFromString(@"sharedInstance")) : nil;
    if (!ctl) return;
    id mgr = Get(ctl, @"iconManager");
    SEL closeAnim = NSSelectorFromString(@"closeFolderAnimated:withCompletion:");
    if (mgr && [mgr respondsToSelector:closeAnim]) { ((void (*)(id, SEL, BOOL, id))objc_msgSend)(mgr, closeAnim, NO, nil); return; }
    if ([ctl respondsToSelector:closeAnim]) { ((void (*)(id, SEL, BOOL, id))objc_msgSend)(ctl, closeAnim, NO, nil); return; }
    SEL timer = NSSelectorFromString(@"_closeFolderTimerFired");
    if ([ctl respondsToSelector:timer]) ((void (*)(id, SEL))objc_msgSend)(ctl, timer);
}

static void (*orig_frontDisplayDidChange)(id, SEL, id);
static BOOL gAppOnScreen;               // an app (not the Home Screen) is on screen
static void FloatingDockRefresh(void);
static void new_frontDisplayDidChange(id self, SEL _cmd, id display) {
    orig_frontDisplayDidChange(self, _cmd, display);
    gAppOnScreen = display && [NSStringFromClass([display class]) containsString:@"Application"];
    FloatingDockRefresh();
    if (B(@"autoCloseFolders") && display && [NSStringFromClass([display class]) containsString:@"Application"])
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ CloseOpenFolder(); });
}

// --- Folder shown as its first app's icon ---
#define Orb_FOLDER_OVERLAY_TAG 0x16F1
static void (*orig_FolderImage_layout)(UIView *, SEL);
static void new_FolderImage_layout(UIView *self, SEL _cmd) {
    orig_FolderImage_layout(self, _cmd);
    UIImageView *ov = (UIImageView *)[self viewWithTag:Orb_FOLDER_OVERLAY_TAG];
    if (!B(@"displayFolderIcon")) { [ov removeFromSuperview]; return; }
    id icon = Get(self, @"icon");
    NSString *bid = IsFolderIcon(icon) ? FolderAppBundleIDs(icon, 1).firstObject : nil;
    if (!bid) { [ov removeFromSuperview]; return; }
    if (!ov) {
        ov = [[UIImageView alloc] initWithFrame:self.bounds];
        ov.tag = Orb_FOLDER_OVERLAY_TAG;
        ov.userInteractionEnabled = NO;
        ov.contentMode = UIViewContentModeScaleAspectFill;
        ov.clipsToBounds = YES;
        ov.layer.cornerCurve = kCACornerCurveContinuous;
        [self addSubview:ov];
    }
    ov.frame = self.bounds;
    ov.layer.cornerRadius = self.bounds.size.width * 0.225;
    NSString *old = objc_getAssociatedObject(ov, kExactTimeKey);
    if (![old isEqualToString:bid]) {
        ov.image = AppIconImage(bid);
        objc_setAssociatedObject(ov, kExactTimeKey, bid, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [self bringSubviewToFront:ov];
}

// --- Home bar ---
static void (*orig_Pill_didMove)(UIView *, SEL);
static void new_Pill_didMove(UIView *self, SEL _cmd) {
    orig_Pill_didMove(self, _cmd);
    if (B(@"hideHomebarGlobally")) Hide(self);
}
static void (*orig_Pill_layout)(UIView *, SEL);
static void new_Pill_layout(UIView *self, SEL _cmd) { orig_Pill_layout(self, _cmd); if (B(@"hideHomebarGlobally")) Hide(self); }
static void (*orig_Pill_setAlpha)(UIView *, SEL, CGFloat);
static void new_Pill_setAlpha(UIView *self, SEL _cmd, CGFloat a) { orig_Pill_setAlpha(self, _cmd, B(@"hideHomebarGlobally") ? 0 : a); }

static void (*orig_Affordance_layout)(UIView *, SEL);
static void new_Affordance_layout(UIView *self, SEL _cmd) { orig_Affordance_layout(self, _cmd); if (B(@"hideHomebarGlobally")) Hide(self); }
static void (*orig_Affordance_setAlpha)(UIView *, SEL, CGFloat);
static void new_Affordance_setAlpha(UIView *self, SEL _cmd, CGFloat a) { orig_Affordance_setAlpha(self, _cmd, B(@"hideHomebarGlobally") ? 0 : a); }
static void (*orig_Grabber_layout)(UIView *, SEL);
static void new_Grabber_layout(UIView *self, SEL _cmd) {
    orig_Grabber_layout(self, _cmd);
    if (!B(@"hideHomebarGlobally")) return;
    for (UIView *sv in self.subviews) Hide(sv);   // hide the visuals, keep the grabber view itself for gestures
}

// --- Dock style: 0 default, 1 dark, 2 light, 3 transparent, 4 off (whole dock hidden) ---
#define Orb_DOCK_BLUR_TAG 0x16D0
static BOOL IsDockIconContent(UIView *v) {
    NSString *n = NSStringFromClass(v.class);
    return [n containsString:@"IconList"] || [n containsString:@"IconView"] || [n containsString:@"ScrollView"];
}
static const void *kDockHiddenByUs = &kDockHiddenByUs;
static void DockHideLayer(UIView *v) {
    if (!v.hidden) v.hidden = YES;
    Hide(v);
    objc_setAssociatedObject(v, kDockHiddenByUs, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
static void DockRestoreLayers(UIView *dock) {
    for (UIView *sv in dock.subviews)
        if (objc_getAssociatedObject(sv, kDockHiddenByUs)) {
            sv.hidden = NO; sv.alpha = 1;
            objc_setAssociatedObject(sv, kDockHiddenByUs, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
}
// SpringBoard changes the dock background's alpha on its own (e.g. during transitions)
static void (*orig_Dock_setBackgroundAlpha)(UIView *, SEL, CGFloat);
static void new_Dock_setBackgroundAlpha(UIView *self, SEL _cmd, CGFloat a) {
    NSInteger style = [gPrefs[@"dockStyle"] integerValue];
    orig_Dock_setBackgroundAlpha(self, _cmd, (style >= 1 && style <= 4) ? 0 : a);
}
static void (*orig_Dock_setAlpha)(UIView *, SEL, CGFloat);
static void new_Dock_setAlpha(UIView *self, SEL _cmd, CGFloat a) { orig_Dock_setAlpha(self, _cmd, [gPrefs[@"dockStyle"] integerValue] == 4 ? 0 : a); }
static void (*orig_Dock_layout)(UIView *, SEL);
static void new_Dock_layout(UIView *self, SEL _cmd) {
    orig_Dock_layout(self, _cmd);
    NSInteger style = [gPrefs[@"dockStyle"] integerValue];
    UIVisualEffectView *blur = (UIVisualEffectView *)[self viewWithTag:Orb_DOCK_BLUR_TAG];
    if (style == 4) {   // Off: hide the whole dock and stop it catching touches
        Hide(self);
        if (self.userInteractionEnabled) self.userInteractionEnabled = NO;
        return;
    }
    if (!self.userInteractionEnabled) self.userInteractionEnabled = YES;
    if (self.alpha == 0) self.alpha = 1;
    if (style <= 0) { [blur removeFromSuperview]; DockRestoreLayers(self); return; }

    // Hide every background layer of the dock; keep only the icons (and our own blur).
    CGRect bgFrame = CGRectNull; CGFloat radius = 0;
    for (UIView *sv in self.subviews) {
        if (sv == blur || IsDockIconContent(sv)) continue;
        if (CGRectIsNull(bgFrame) || sv.frame.size.width * sv.frame.size.height > bgFrame.size.width * bgFrame.size.height) {
            bgFrame = sv.frame; radius = sv.layer.cornerRadius;
        }
        DockHideLayer(sv);
    }
    if (style == 3) { [blur removeFromSuperview]; return; }   // Clear

    UIBlurEffectStyle bs = style == 1 ? UIBlurEffectStyleSystemMaterialDark : UIBlurEffectStyleSystemMaterialLight;
    if (!blur) {
        blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:bs]];
        blur.tag = Orb_DOCK_BLUR_TAG;
        blur.userInteractionEnabled = NO;
        blur.clipsToBounds = YES;
        blur.layer.cornerCurve = kCACornerCurveContinuous;
        [self insertSubview:blur atIndex:0];
    }
    if ([objc_getAssociatedObject(blur, kExactTimeKey) integerValue] != style) {
        blur.effect = [UIBlurEffect effectWithStyle:bs];
        objc_setAssociatedObject(blur, kExactTimeKey, @(style), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    blur.frame = CGRectIsNull(bgFrame) ? self.bounds : bgFrame;
    blur.layer.cornerRadius = radius > 0 ? radius : 34;
}

// --- iPad floating dock (SBFloatingDockView): same styles. Its background is a material view somewhere
// inside the dock (the platter), next to the icon lists, so find it instead of assuming the layout.
static BOOL DockViewHasIcons(UIView *v, int depth) {
    if (IsDockIconContent(v)) return YES;
    if (depth > 6) return NO;
    for (UIView *sv in v.subviews) if (DockViewHasIcons(sv, depth + 1)) return YES;
    return NO;
}
static BOOL IsDockMaterial(UIView *v) {
    NSString *n = NSStringFromClass(v.class);
    return [n containsString:@"MTMaterialView"] || [n containsString:@"BackdropView"] || [v isKindOfClass:UIVisualEffectView.class];
}
static void FloatingDockStyle(UIView *v, NSInteger style, int depth) {
    if (depth > 6 || v.tag == Orb_DOCK_BLUR_TAG) return;
    for (UIView *sv in [v.subviews copy]) {
        if (sv.tag == Orb_DOCK_BLUR_TAG) {   // our blur: keep it only for Dark/Light, matching the platter
            if (style != 1 && style != 2) [sv removeFromSuperview];
            continue;
        }
        if (IsDockMaterial(sv) && !DockViewHasIcons(sv, 0)) {
            if (style <= 0) {
                if (objc_getAssociatedObject(sv, kDockHiddenByUs)) { sv.hidden = NO; sv.alpha = 1; objc_setAssociatedObject(sv, kDockHiddenByUs, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
                continue;
            }
            DockHideLayer(sv);
            if (style == 1 || style == 2) {
                UIBlurEffectStyle bs = style == 1 ? UIBlurEffectStyleSystemMaterialDark : UIBlurEffectStyleSystemMaterialLight;
                UIVisualEffectView *blur = nil;
                for (UIView *x in v.subviews) if (x.tag == Orb_DOCK_BLUR_TAG) { blur = (UIVisualEffectView *)x; break; }
                if (!blur) {
                    blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:bs]];
                    blur.tag = Orb_DOCK_BLUR_TAG;
                    blur.userInteractionEnabled = NO;
                    blur.clipsToBounds = YES;
                    blur.layer.cornerCurve = kCACornerCurveContinuous;
                    [v insertSubview:blur belowSubview:sv];
                }
                if ([objc_getAssociatedObject(blur, kExactTimeKey) integerValue] != style) {
                    blur.effect = [UIBlurEffect effectWithStyle:bs];
                    objc_setAssociatedObject(blur, kExactTimeKey, @(style), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
                blur.frame = sv.frame;
                blur.layer.cornerRadius = sv.layer.cornerRadius > 0 ? sv.layer.cornerRadius : 26;
            }
            continue;
        }
        if (!IsDockIconContent(sv)) FloatingDockStyle(sv, style, depth + 1);
    }
}
static void (*orig_FloatingDock_layout)(UIView *, SEL);
// iPad: "No Dock Inside Apps" - the floating dock that slides up inside apps stays hidden;
// the Home Screen dock is unchanged.
static __weak UIView *gFloatingDock;
static BOOL FloatingDockHiddenNow(void) {
    return [gPrefs[@"dockStyle"] integerValue] == 4 || (B(@"noDockInApps") && gAppOnScreen);
}
static void (*orig_FloatingDock_setAlpha)(UIView *, SEL, CGFloat);
static void new_FloatingDock_setAlpha(UIView *self, SEL _cmd, CGFloat a) {
    orig_FloatingDock_setAlpha(self, _cmd, FloatingDockHiddenNow() ? 0 : a);
}
static void new_FloatingDock_layout(UIView *self, SEL _cmd) {
    orig_FloatingDock_layout(self, _cmd);
    gFloatingDock = self;
    NSInteger style = [gPrefs[@"dockStyle"] integerValue];
    if (FloatingDockHiddenNow()) { Hide(self); if (self.userInteractionEnabled) self.userInteractionEnabled = NO; return; }
    if (!self.userInteractionEnabled) self.userInteractionEnabled = YES;
    if (self.alpha == 0) self.alpha = 1;
    FloatingDockStyle(self, style, 0);
}
static void FloatingDockRefresh(void) {
    UIView *d = gFloatingDock;
    if (!d) return;
    if (FloatingDockHiddenNow()) { Hide(d); d.userInteractionEnabled = NO; }
    else { if (d.alpha == 0) d.alpha = 1; d.userInteractionEnabled = YES; }
    [d setNeedsLayout];
}
static void (*orig_FloatingPlatter_layout)(UIView *, SEL);
static void new_FloatingPlatter_layout(UIView *self, SEL _cmd) {
    orig_FloatingPlatter_layout(self, _cmd);
    NSInteger style = [gPrefs[@"dockStyle"] integerValue];
    if (style != 4) FloatingDockStyle(self, style, 0);
}

// --- Screenshot sound ---
// Charging chime: SpringBoard decides to play it in one of these (names vary by iOS version);
// the sound itself (1106) is also blocked in IsShutter as a fallback.
static IMP orig_chime[4];
static void new_chime0(id self, SEL _cmd) { if (B(@"disableChargingSound")) return; ((void (*)(id, SEL))orig_chime[0])(self, _cmd); }
static void new_chime1(id self, SEL _cmd) { if (B(@"disableChargingSound")) return; ((void (*)(id, SEL))orig_chime[1])(self, _cmd); }
static void new_chime2(id self, SEL _cmd) { if (B(@"disableChargingSound")) return; ((void (*)(id, SEL))orig_chime[2])(self, _cmd); }
static void new_chime3(id self, SEL _cmd) { if (B(@"disableChargingSound")) return; ((void (*)(id, SEL))orig_chime[3])(self, _cmd); }
static void HookChargingChime(void) {
    SEL sels[4] = { @selector(playConnectedToPowerSoundIfNecessary), NSSelectorFromString(@"_playConnectedToPowerSound"),
                    NSSelectorFromString(@"playChargingChimeIfAppropriate"), NSSelectorFromString(@"_playChargingChimeIfAppropriate") };
    IMP news[4] = { (IMP)new_chime0, (IMP)new_chime1, (IMP)new_chime2, (IMP)new_chime3 };
    for (int i = 0; i < 4; i++) Hook("SBUIController", sels[i], news[i], &orig_chime[i]);
}

static void (*orig_playScreenshotSound)(id, SEL);
static void new_playScreenshotSound(id self, SEL _cmd) { if (B(@"disableSSSound")) return; orig_playScreenshotSound(self, _cmd); }
// iOS 16: +[SSScreenCapturer playScreenshotSound] (ScreenshotServices, a class method). The framework can load
// after the tweak, so try again when it shows up.
static void (*orig_ssPlayScreenshotSound)(id, SEL);
static void new_ssPlayScreenshotSound(id self, SEL _cmd) { if (B(@"disableSSSound")) return; orig_ssPlayScreenshotSound(self, _cmd); }
static void TryHookSSCapturerSound(void) {
    static BOOL done;
    if (done || !objc_getClass("SSScreenCapturer")) return;
    done = HookClass("SSScreenCapturer", @selector(playScreenshotSound), (IMP)new_ssPlayScreenshotSound, (IMP *)&orig_ssPlayScreenshotSound);
}
static void ScreenshotServicesAdded(const struct mach_header *mh, intptr_t slide) {
    Dl_info info;
    if (!dladdr(mh, &info) || !info.dli_fname || !strstr(info.dli_fname, "ScreenshotServices")) return;
    dispatch_async(dispatch_get_main_queue(), ^{ TryHookSSCapturerSound(); if (gIsSpringBoard) WriteReport(); });
}
static void HookScreenshotSound(NSArray *hints) {
    HookAnywhere(@selector(playScreenshotSound), hints, (IMP)new_playScreenshotSound, (IMP *)&orig_playScreenshotSound);
    if (!gBefore17) return;
    TryHookSSCapturerSound();
    if (!objc_getClass("SSScreenCapturer")) _dyld_register_func_for_add_image(ScreenshotServicesAdded);
}

// Shutter sound (1108) used for screenshots on iOS 16/17. Only blocked while a screenshot is being taken
// in SpringBoard/ScreenshotServicesService, which are the only processes this is installed in.
// Screenshot context (SpringBoard, ScreenshotServicesService): 1108 when "Disable Screenshot Sound" is on.
// Camera context (Camera app, cameracaptured, mediaserverd): photo 1108, video start/stop 1117/1118/1119.
static BOOL gSoundScreenshot, gSoundCamera;
static BOOL IsShutter(SystemSoundID sid) {
    if (gSoundScreenshot && B(@"disableSSSound") && sid == 1108) return YES;
    if (gIsSpringBoard && B(@"disableChargingSound") && sid == 1106) return YES; // "connected to power" chime
    if (gSoundCamera && B(@"disableCameraShutter") && (sid == 1108 || sid == 1117 || sid == 1118 || sid == 1119)) return YES;
    return NO;
}
static void (*orig_PlaySystemSound)(SystemSoundID);
static void new_PlaySystemSound(SystemSoundID sid) {
    if (IsShutter(sid)) return;
    orig_PlaySystemSound(sid);
}
static void (*orig_PlaySystemSoundCompletion)(SystemSoundID, void (^)(void));
static void new_PlaySystemSoundCompletion(SystemSoundID sid, void (^done)(void)) {
    if (IsShutter(sid)) { if (done) done(); return; }
    orig_PlaySystemSoundCompletion(sid, done);
}
static void (*orig_PlayAlertWithOptions)(SystemSoundID, CFDictionaryRef, void (^)(void));
static void new_PlayAlertWithOptions(SystemSoundID sid, CFDictionaryRef opts, void (^done)(void)) {
    if (IsShutter(sid)) { if (done) done(); return; }
    orig_PlayAlertWithOptions(sid, opts, done);
}
static void (*orig_PlaySystemSoundWithOptions)(SystemSoundID, CFDictionaryRef, void (^)(void));
static void new_PlaySystemSoundWithOptions(SystemSoundID sid, CFDictionaryRef opts, void (^done)(void)) {
    if (IsShutter(sid)) { if (done) done(); return; }
    orig_PlaySystemSoundWithOptions(sid, opts, done);
}
static void HookShutterSound(void) {
    MSHookFunction((void *)AudioServicesPlaySystemSound, (void *)new_PlaySystemSound, (void **)&orig_PlaySystemSound);
    MSHookFunction((void *)AudioServicesPlaySystemSoundWithCompletion, (void *)new_PlaySystemSoundCompletion, (void **)&orig_PlaySystemSoundCompletion);
    void *withOpts = dlsym(RTLD_DEFAULT, "AudioServicesPlaySystemSoundWithOptions");
    if (withOpts) MSHookFunction(withOpts, (void *)new_PlaySystemSoundWithOptions, (void **)&orig_PlaySystemSoundWithOptions);
    void *alertOpts = dlsym(RTLD_DEFAULT, "AudioServicesPlayAlertSoundWithOptions");
    if (alertOpts) MSHookFunction(alertOpts, (void *)new_PlayAlertWithOptions, (void **)&orig_PlayAlertWithOptions);
}

// Third-party camera (WhatsApp, Messenger...): AVCapturePhotoOutput asks the capture service for a shutter sound
// through a private "shutterSound" value. We try to set it to 0 only inside capturePhotoWithSettings:delegate:.
// If iOS rejects that (it threw an exception in 1.5.3), we retry the normal capture and never try again.
static BOOL gSilenceNow, gSilenceRejected;
static unsigned int (*orig_shutterSoundA)(id, SEL);
static unsigned int (*orig_shutterSoundB)(id, SEL);
static unsigned int new_shutterSoundA(id self, SEL _cmd) { return gSilenceNow ? 0 : orig_shutterSoundA(self, _cmd); }
static unsigned int new_shutterSoundB(id self, SEL _cmd) { return gSilenceNow ? 0 : orig_shutterSoundB(self, _cmd); }
static void HookShutterSettings(void) {
    static BOOL a, b;
    if (!a && objc_getClass("FigCaptureStillImageSettings") && class_getInstanceMethod(objc_getClass("FigCaptureStillImageSettings"), @selector(shutterSound)))
        a = Hook("FigCaptureStillImageSettings", @selector(shutterSound), (IMP)new_shutterSoundA, (IMP *)&orig_shutterSoundA);
    if (!b && objc_getClass("AVCapturePhotoSettings") && class_getInstanceMethod(objc_getClass("AVCapturePhotoSettings"), @selector(shutterSound)))
        b = Hook("AVCapturePhotoSettings", @selector(shutterSound), (IMP)new_shutterSoundB, (IMP *)&orig_shutterSoundB);
}
static void (*orig_capturePhoto)(id, SEL, id, id);
static void new_capturePhoto(id self, SEL _cmd, id settings, id delegate) {
    if (!B(@"disableCameraShutter") || gSilenceRejected) { orig_capturePhoto(self, _cmd, settings, delegate); return; }
    HookShutterSettings(); // capture classes may load late
    gSilenceNow = YES;
    @try {
        orig_capturePhoto(self, _cmd, settings, delegate);
        gSilenceNow = NO;
    } @catch (NSException *e) {
        gSilenceNow = NO;
        gSilenceRejected = YES; // iOS refused the silent settings: take the photo normally from now on
        orig_capturePhoto(self, _cmd, settings, delegate);
    }
}
static void InitThirdPartyShutter(void) {
    gSoundCamera = YES;
    HookShutterSound();
    HookShutterSettings();
    Hook("AVCapturePhotoOutput", @selector(capturePhotoWithSettings:delegate:), (IMP)new_capturePhoto, (IMP *)&orig_capturePhoto);
}

// --- Flashlight timeout ---
static NSUInteger gFlashGeneration;
// iOS 16: -[SBUIFlashlightController setLevel:(unsigned long long)]; some versions use a float.
// Read the real argument type so the hook reads the right register.
static BOOL FlashLevelIsInteger(void) {
    static int known = -1;
    if (known < 0) {
        Class c = objc_getClass("SBUIFlashlightController");
        Method m = c ? class_getInstanceMethod(c, NSSelectorFromString(@"setLevel:")) : NULL;
        if (!m) return YES; // not loaded (yet): don't remember
        char t[8] = {0};
        method_getArgumentType(m, 2, t, sizeof(t));
        known = (t[0] == 'f' || t[0] == 'd') ? 0 : 1;
    }
    return known == 1;
}
static void ScheduleFlashlightOff(id controller) {
    if (!B(@"useFlashlightTimeout")) return;
    NSInteger secs = [gPrefs[@"flashlightTimeout"] integerValue];
    if (secs <= 0) secs = 60;
    NSUInteger gen = ++gFlashGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(secs * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (gen != gFlashGeneration || !B(@"useFlashlightTimeout")) return;
        SEL off = NSSelectorFromString(@"turnFlashlightOffForReason:");
        if ([controller respondsToSelector:off]) ((void (*)(id, SEL, id))objc_msgSend)(controller, off, @"Orbit timeout");
        else if ([controller respondsToSelector:NSSelectorFromString(@"setLevel:")]) {
            if (FlashLevelIsInteger()) ((void (*)(id, SEL, unsigned long long))objc_msgSend)(controller, NSSelectorFromString(@"setLevel:"), 0);
            else ((void (*)(id, SEL, float))objc_msgSend)(controller, NSSelectorFromString(@"setLevel:"), 0.0f);
        }
    });
}
static void (*orig_flashOn)(id, SEL, id);
static void new_flashOn(id self, SEL _cmd, id reason) { orig_flashOn(self, _cmd, reason); ScheduleFlashlightOff(self); }
static void (*orig_flashOff)(id, SEL, id);
static void new_flashOff(id self, SEL _cmd, id reason) { gFlashGeneration++; orig_flashOff(self, _cmd, reason); }
static void (*orig_flashSetLevel)(id, SEL, float);
static void new_flashSetLevel(id self, SEL _cmd, float level) {
    orig_flashSetLevel(self, _cmd, level);
    if (level > 0) ScheduleFlashlightOff(self); else gFlashGeneration++;
}
static void (*orig_flashSetLevelInt)(id, SEL, unsigned long long);
static void new_flashSetLevelInt(id self, SEL _cmd, unsigned long long level) {
    orig_flashSetLevelInt(self, _cmd, level);
    if (level > 0) ScheduleFlashlightOff(self); else gFlashGeneration++;
}

#pragma mark - Keyboard (all apps): dictation key -> dismiss keyboard

static void DismissKeyboard(void) {
    [UIApplication.sharedApplication sendAction:@selector(resignFirstResponder) to:nil from:nil forEvent:nil];
}

static void (*orig_dictPressed)(id, SEL, id, id);
static void new_dictPressed(id self, SEL _cmd, id btn, id ev) {
    if (B(@"replaceDictationKey")) { DismissKeyboard(); return; }
    orig_dictPressed(self, _cmd, btn, ev);
}
static void (*orig_dictPressed2)(id, SEL, id, id, BOOL);
static void new_dictPressed2(id self, SEL _cmd, id btn, id ev, BOOL running) {
    if (B(@"replaceDictationKey")) { DismissKeyboard(); return; }
    orig_dictPressed2(self, _cmd, btn, ev, running);
}

// As large as the globe on the other side and level with it. iOS lines the two up by the lower edge of their pictures, and the globe's
// is 31.7 points high: the plain symbol (25 x 19.7) came out smaller and 5.5 points too low. So it is drawn in the middle of an equal one.
static UIImage *DismissImage(void) {
    static UIImage *made;
    if (made) return made;
    UIImage *i = [UIImage systemImageNamed:@"keyboard.chevron.compact.down" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:22 weight:UIImageSymbolWeightRegular]];
    if (!i) return nil;
    CGFloat side = 95 / 3.0;
    UIImage *d = [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side)] imageWithActions:^(UIGraphicsImageRendererContext *c) {
        CGFloat fit = MIN(1, side / MAX(i.size.width, 1)), w = i.size.width * fit, h = i.size.height * fit;
        [i drawInRect:CGRectMake((side - w) / 2, (side - h) / 2 + .5, w, h)];
    }];
    return made = [d imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

static void SetDismissImage(UIView *root) {
    UIImage *img = DismissImage();
    if (!img) return;
    for (UIView *sv in root.subviews) {
        if ([sv isKindOfClass:UIButton.class]) {
            UIButton *b = (UIButton *)sv;
            if ([b imageForState:UIControlStateNormal] != img) {
                [b setImage:img forState:UIControlStateNormal];
                [b setImage:img forState:UIControlStateHighlighted];
            }
        } else if ([sv isKindOfClass:UIImageView.class]) {
            ((UIImageView *)sv).image = img;
        } else SetDismissImage(sv);
    }
}

static void (*orig_dock_layout)(UIViewController *, SEL);
static void new_dock_layout(UIViewController *self, SEL _cmd) {
    orig_dock_layout(self, _cmd);
    if (!B(@"replaceDictationKey")) return;
    id item = Get(self, @"dictationDockItem");
    UIView *v = Get(item, @"button") ?: Get(item, @"view");
    if ([v isKindOfClass:UIView.class]) SetDismissImage(v.superview ? v : v);
    if ([v isKindOfClass:UIButton.class]) {
        UIImage *img = DismissImage();
        if (img && [(UIButton *)v imageForState:UIControlStateNormal] != img) [(UIButton *)v setImage:img forState:UIControlStateNormal];
    }
}

static void InitKeyboard(void) {
    Hook("UISystemKeyboardDockController", @selector(dictationItemButtonWasPressed:withEvent:), (IMP)new_dictPressed, (IMP *)&orig_dictPressed);
    Hook("UISystemKeyboardDockController", @selector(dictationItemButtonWasPressed:withEvent:isRunningButton:), (IMP)new_dictPressed2, (IMP *)&orig_dictPressed2);
    Hook("UISystemKeyboardDockController", @selector(viewDidLayoutSubviews), (IMP)new_dock_layout, (IMP *)&orig_dock_layout);
}


#pragma mark - Settings: CarPlay popup on the iPhone screen

// When CarPlay connects, the CarPlay service asks SpringBoard to show a full-screen splash on the phone
// (a remote overlay). With the switch on, that request is dropped, so the splash never appears.
// Read object-returning getters safely (real methods only, no KVC / ivars).
static NSString *SafeInfo(id obj, NSArray<NSString *> *keys) {
    NSMutableArray *out = [NSMutableArray array];
    if (!obj) return @"";
    for (NSString *k in keys) {
        SEL sel = NSSelectorFromString(k);
        Method m = class_getInstanceMethod(object_getClass(obj), sel);
        if (!m || method_getNumberOfArguments(m) != 2) continue;
        char rt[8] = {0};
        method_getReturnType(m, rt, sizeof(rt));
        if (rt[0] != '@') continue;
        id val = nil;
        @try { val = ((id (*)(id, SEL))objc_msgSend)(obj, sel); } @catch (NSException *e) { continue; }
        if (!val) continue;
        NSString *d = [[val description] stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
        if (d.length > 300) d = [d substringToIndex:300];
        [out addObject:[NSString stringWithFormat:@"%@=%@", k, d]];
    }
    NSString *desc = [[obj description] stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
    if (desc.length > 300) desc = [desc substringToIndex:300];
    [out addObject:desc];
    return [out componentsJoinedByString:@" | "];
}

// SpringBoard is asked to present a remote overlay (remote alert). The CarPlay splash comes this way:
// skip the request for the CarPlay service, so the overlay is never put on screen.
// The original returns a value that callers use (the screenshot editor and other remote overlays):
// always pass it through, or SpringBoard crashes in -[SBRemoteTransientOverlayHostContentAdapter _performButtonEvents:].
static uint64_t (*orig_presentOverlayRequest)(id, SEL, id, id, id);
static uint64_t new_presentOverlayRequest(id self, SEL _cmd, id manager, id request, id session) {
    if (!B(@"disableCarPlayPopup")) return orig_presentOverlayRequest(self, _cmd, manager, request, session);
    NSArray *keys = @[@"serviceName", @"serviceBundleIdentifier", @"bundleIdentifier", @"definition", @"remoteAlertDefinition",
                      @"viewControllerClassName", @"configurationIdentifier", @"identifier"];
    NSString *info = [NSString stringWithFormat:@"session{%@} request{%@}", SafeInfo(session, keys), SafeInfo(request, keys)];
    BOOL carplay = [info rangeOfString:@"carplay" options:NSCaseInsensitiveSearch].location != NSNotFound
                || [info rangeOfString:@"carkit" options:NSCaseInsensitiveSearch].location != NSNotFound;
    if (carplay) { Log(@"CarPlay popup blocked"); return 0; }
    return orig_presentOverlayRequest(self, _cmd, manager, request, session);
}

static void HookCarPlayPopup(void) {
    // Not hooked at all while the switch is off (respring after turning it on).
    if (!B(@"disableCarPlayPopup")) { Log(@"skipped -[SpringBoard remoteTransientOverlaySessionManager:performPresentationRequest:forSession:] (Disable CarPlay Popup is off)"); return; }
    Hook("SpringBoard", @selector(remoteTransientOverlaySessionManager:performPresentationRequest:forSession:),
         (IMP)new_presentOverlayRequest, (IMP *)&orig_presentOverlayRequest);
}

static void InitSpringBoardSection(void) {
    Hook("SBHomeScreenView", @selector(didMoveToWindow), (IMP)new_HomeScreen_didMove, (IMP *)&orig_HomeScreen_didMove);
    Hook("SBIconView", @selector(applicationShortcutItems), (IMP)new_IconView_shortcuts, (IMP *)&orig_IconView_shortcuts);
    HookAnywhere(@selector(iconView:shouldActivateApplicationShortcutItem:atIndex:), @[@"SpringBoard", @"SpringBoardHome"],
                 (IMP)new_shouldActivateShortcut, (IMP *)&orig_shouldActivateShortcut);
    Hook("SpringBoard", @selector(frontDisplayDidChange:), (IMP)new_frontDisplayDidChange, (IMP *)&orig_frontDisplayDidChange);
    Hook("SBFolderIconImageView", @selector(layoutSubviews), (IMP)new_FolderImage_layout, (IMP *)&orig_FolderImage_layout);
    Hook("MTLumaDodgePillView", @selector(didMoveToWindow), (IMP)new_Pill_didMove, (IMP *)&orig_Pill_didMove);
    Hook("MTLumaDodgePillView", @selector(layoutSubviews), (IMP)new_Pill_layout, (IMP *)&orig_Pill_layout);
    Hook("MTLumaDodgePillView", @selector(setAlpha:), (IMP)new_Pill_setAlpha, (IMP *)&orig_Pill_setAlpha);
    Hook("SBDockView", @selector(layoutSubviews), (IMP)new_Dock_layout, (IMP *)&orig_Dock_layout);
    Hook("SBDockView", @selector(setAlpha:), (IMP)new_Dock_setAlpha, (IMP *)&orig_Dock_setAlpha);
    Hook("SBDockView", @selector(setBackgroundAlpha:), (IMP)new_Dock_setBackgroundAlpha, (IMP *)&orig_Dock_setBackgroundAlpha);
    if (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad) {   // iPad floating dock
        Hook("SBFloatingDockView", @selector(layoutSubviews), (IMP)new_FloatingDock_layout, (IMP *)&orig_FloatingDock_layout);
        Hook("SBFloatingDockView", @selector(setAlpha:), (IMP)new_FloatingDock_setAlpha, (IMP *)&orig_FloatingDock_setAlpha);
        Hook("SBFloatingDockPlatterView", @selector(layoutSubviews), (IMP)new_FloatingPlatter_layout, (IMP *)&orig_FloatingPlatter_layout);
    }
    Hook("CSHomeAffordanceView", @selector(layoutSubviews), (IMP)new_Affordance_layout, (IMP *)&orig_Affordance_layout);
    Hook("CSHomeAffordanceView", @selector(setAlpha:), (IMP)new_Affordance_setAlpha, (IMP *)&orig_Affordance_setAlpha);
    Hook("SBHomeGrabberView", @selector(layoutSubviews), (IMP)new_Grabber_layout, (IMP *)&orig_Grabber_layout);
    Hook("SBHIconManager", @selector(iconView:applicationShortcutItemsWithProposedItems:), (IMP)new_proposedItems, (IMP *)&orig_proposedItems);
    Hook("SBUIFlashlightController", @selector(turnFlashlightOnForReason:), (IMP)new_flashOn, (IMP *)&orig_flashOn);
    Hook("SBUIFlashlightController", @selector(turnFlashlightOffForReason:), (IMP)new_flashOff, (IMP *)&orig_flashOff);
    if (FlashLevelIsInteger()) Hook("SBUIFlashlightController", @selector(setLevel:), (IMP)new_flashSetLevelInt, (IMP *)&orig_flashSetLevelInt);
    else Hook("SBUIFlashlightController", @selector(setLevel:), (IMP)new_flashSetLevel, (IMP *)&orig_flashSetLevel);
    HookScreenshotSound(@[@"SpringBoard", @"Screenshot"]);
    HookShutterSound();
    HookChargingChime();
    HookCarPlayPopup();
}


#pragma mark - App Switcher: Clear All

static NSArray *kNavigationApps(void) {
    return @[@"com.apple.Maps", @"com.google.Maps", @"com.waze.iphone", @"com.sygic.aura", @"com.here.app.maps",
             @"com.tomtom.gplay.navapp", @"com.tomtom.go", @"ru.yandex.mobile.navigator", @"ru.yandex.yandexnavi",
             @"com.citymapper.citymapper", @"com.mapswithme.full", @"app.organicmaps"];
}

static id SwitcherCoordinator(void) {
    for (NSString *n in @[@"SBMainSwitcherControllerCoordinator", @"SBMainSwitcherViewController"]) {
        Class c = NSClassFromString(n);
        id shared = c ? Call0(c, @"sharedInstance") : nil;
        if (shared) return shared;
    }
    return nil;
}

static NSArray *RecentLayouts(void) {
    id layouts = Call0(SwitcherCoordinator(), @"recentAppLayouts");
    if ([layouts isKindOfClass:NSOrderedSet.class]) layouts = [layouts array];
    return [layouts isKindOfClass:NSArray.class] ? layouts : @[];
}

static BOOL SwitcherVisible(void) {
    id co = SwitcherCoordinator();
    for (NSString *k in @[@"isMainSwitcherVisible", @"isAnySwitcherVisible"]) {
        SEL sel = NSSelectorFromString(k);
        if ([co respondsToSelector:sel]) return ((BOOL (*)(id, SEL))objc_msgSend)(co, sel);
    }
    return NO;
}

static NSArray *LayoutBundleIDs(id layout) {
    NSMutableArray *ids = [NSMutableArray array];
    id items = Call0(layout, @"allItems");
    if ([items isKindOfClass:NSSet.class]) items = [items allObjects];
    if ([items isKindOfClass:NSArray.class])
        for (id it in items) {
            NSString *b = Call0(it, @"bundleIdentifier");
            if ([b isKindOfClass:NSString.class] && b.length) [ids addObject:b];
        }
    return ids;
}

static NSSet *ProtectedBundleIDs(void) {
    NSMutableSet *set = [NSMutableSet set];
    for (NSString *k in gPrefs)
        if ([k isKindOfClass:NSString.class] && [k hasPrefix:@"exclude-"] && [gPrefs[k] respondsToSelector:@selector(boolValue)] && [gPrefs[k] boolValue])
            [set addObject:[k substringFromIndex:8]];
    if (B(@"clearIgnoreMedia")) {
        Class mc = objc_getClass("SBMediaController");
        id media = mc ? Call0(mc, @"sharedInstance") : nil;
        NSString *bid = Call0(Call0(media, @"nowPlayingApplication"), @"bundleIdentifier");
        if ([bid isKindOfClass:NSString.class]) [set addObject:bid];
    }
    if (B(@"clearIgnoreNav")) [set addObjectsFromArray:kNavigationApps()];
    return set;
}

static void ClearAllApps(void) {
    if (B(@"clearHaptic")) { // Orbit -> App Switcher -> Vibrate on Clear
        UIImpactFeedbackGenerator *g = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
        [g prepare];
        [g impactOccurred];
    }
    id co = SwitcherCoordinator();
    SEL del = NSSelectorFromString(@"_deleteAppLayoutsMatchingBundleIdentifier:");
    if (![co respondsToSelector:del]) { Log(@"clear all: MISSING -%@ on %@", NSStringFromSelector(del), NSStringFromClass([co class])); WriteReport(); return; }
    NSSet *keep = ProtectedBundleIDs();
    NSMutableSet *closed = [NSMutableSet set];
    for (id layout in [RecentLayouts() copy]) {
        NSArray *ids = LayoutBundleIDs(layout);
        BOOL protect = NO;
        for (NSString *b in ids) if ([keep containsObject:b]) { protect = YES; break; }
        if (protect) continue;
        for (NSString *b in ids) {
            if ([closed containsObject:b]) continue;
            [closed addObject:b];
            ((void (*)(id, SEL, id))objc_msgSend)(co, del, b);
        }
    }
}

@interface OrbSwitcherHandler : NSObject
@property (nonatomic, weak) UIViewController *presenter;
@end
@implementation OrbSwitcherHandler
- (void)tapped:(UIButton *)sender {
    if (!B(@"clearConfirm") || !self.presenter || self.presenter.presentedViewController) { ClearAllApps(); return; }
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Clear All Apps"
                                                               message:@"Close all apps in the App Switcher?"
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"Clear All" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) { ClearAllApps(); }]];
    [self.presenter presentViewController:a animated:YES completion:nil];
}
@end

static UIButton *gClearButton;
static OrbSwitcherHandler *gSwitcherHandler;

static UIButton *ClearButton(void) {
    if (gClearButton) return gClearButton;
    gSwitcherHandler = [OrbSwitcherHandler new];
    UIButtonConfiguration *c = [UIButtonConfiguration filledButtonConfiguration];
    c.title = @"Clear All";
    c.image = [UIImage systemImageNamed:@"xmark.circle.fill"];
    c.imagePadding = 6;
    c.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    c.baseBackgroundColor = [UIColor colorWithWhite:0 alpha:0.45];
    c.baseForegroundColor = UIColor.whiteColor;
    c.contentInsets = NSDirectionalEdgeInsetsMake(10, 16, 10, 16);
    UIButton *b = [UIButton buttonWithConfiguration:c primaryAction:nil];
    [b addTarget:gSwitcherHandler action:@selector(tapped:) forControlEvents:UIControlEventTouchUpInside];
    b.alpha = 0;
    b.hidden = YES;
    gClearButton = b;
    return b;
}

// Button look: 0 icon + text, 1 icon only, 2 text only (text is "Clear All" or the custom text)
static void ApplyClearButtonStyle(UIButton *b) {
    NSInteger style = [gPrefs[@"clearButtonStyle"] integerValue];
    NSString *custom = S(@"clearButtonText");
    NSString *text = (B(@"useCustomClearText") && custom.length) ? custom : @"Clear All";
    NSString *title = style == 1 ? nil : text;
    BOOL showIcon = style != 2;
    UIButtonConfiguration *c = b.configuration;
    if (!c) return;
    BOOL sameTitle = (title == nil && c.title == nil) || [c.title isEqualToString:title];
    BOOL sameIcon = showIcon == (c.image != nil);
    if (sameTitle && sameIcon) return;
    c.title = title;
    c.image = showIcon ? [UIImage systemImageNamed:@"xmark.circle.fill"] : nil;
    c.imagePadding = (showIcon && title) ? 6 : 0;
    c.contentInsets = style == 1 ? NSDirectionalEdgeInsetsMake(12, 12, 12, 12) : NSDirectionalEdgeInsetsMake(10, 16, 10, 16);
    b.configuration = c;
    b.accessibilityLabel = text;
}

// Lowest edge of the App Switcher cards (in vc.view coordinates), or 0 if not found
static CGFloat SwitcherCardsBottom(UIView *root) {
    CGFloat H = root.bounds.size.height, W = root.bounds.size.width, bottom = 0;
    NSMutableArray *stack = [NSMutableArray arrayWithObject:root];
    NSUInteger visited = 0;
    while (stack.count && visited < 400) {
        UIView *v = stack.lastObject; [stack removeLastObject]; visited++;
        for (UIView *sv in v.subviews) {
            if (sv.hidden || sv.alpha < 0.05 || sv == gClearButton) continue;
            NSString *n = NSStringFromClass(sv.class);
            if ([n containsString:@"ItemContainer"]) {
                CGRect r = [sv convertRect:sv.bounds toView:root];
                if (r.size.height > H * 0.35 && CGRectGetMaxX(r) > 0 && r.origin.x < W && CGRectGetMaxY(r) > bottom) bottom = CGRectGetMaxY(r);
                continue; // don't descend into the card itself
            }
            [stack addObject:sv];
        }
    }
    return bottom;
}

static void UpdateClearButton(UIViewController *vc) {
    if (!B(@"switcherClearButton")) { if (gClearButton) { gClearButton.hidden = YES; gClearButton.alpha = 0; } return; }
    if (!vc.view.window) return;
    BOOL show = SwitcherVisible() && RecentLayouts().count > 0;
    UIButton *b = ClearButton();
    if (show) {
        gSwitcherHandler.presenter = vc;
        ApplyClearButtonStyle(b);
        if (b.superview != vc.view) [vc.view addSubview:b];
        [vc.view bringSubviewToFront:b];
        CGSize sz = [b sizeThatFits:CGSizeMake(300, 60)];
        UIEdgeInsets safe = vc.view.safeAreaInsets;
        CGFloat W = vc.view.bounds.size.width, H = vc.view.bounds.size.height;
        NSInteger pos = [gPrefs[@"clearButtonPosition"] integerValue];
        CGRect f;
        if (pos == 2) {
            // Centered between the bottom of the cards and the bottom edge of the screen
            CGFloat cards = SwitcherCardsBottom(vc.view);
            CGFloat y = cards > 0 ? cards + (H - cards - sz.height) / 2 : H - safe.bottom - sz.height - 28;
            f = CGRectMake((W - sz.width) / 2, y, sz.width, sz.height);
        } else {
            // Right under the Dynamic Island (island bottom is about 48 pt from the top on iPhone 15 Pro)
            CGFloat x = pos == 1 ? W - sz.width - 20 : 20;
            CGFloat y = safe.top >= 50 ? 11 + 37 + 6 : MAX(safe.top + 8 - 28, 8);
            // iPad: the status bar stays visible in the switcher, so go below it
            if (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad) y = MAX(safe.top, 24) + 8;
            f = CGRectMake(x, y, sz.width, sz.height);
        }
        if (!CGRectEqualToRect(b.frame, f)) b.frame = f;
        if (b.hidden) {
            b.hidden = NO;
            [UIView animateWithDuration:0.2 animations:^{ b.alpha = 1; }];
        }
    } else if (!b.hidden) {
        [UIView animateWithDuration:0.15 animations:^{ b.alpha = 0; } completion:^(BOOL done) { b.hidden = (b.alpha == 0); }];
    }
}

static void (*orig_Switcher_layout)(UIViewController *, SEL);
static void new_Switcher_layout(UIViewController *self, SEL _cmd) { orig_Switcher_layout(self, _cmd); UpdateClearButton(self); }
static void (*orig_Switcher_updateGrabber)(UIViewController *, SEL, BOOL);
static void new_Switcher_updateGrabber(UIViewController *self, SEL _cmd, BOOL animated) {
    orig_Switcher_updateGrabber(self, _cmd, animated);
    UpdateClearButton(self);
    __weak UIViewController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIViewController *s = weakSelf; if (s) UpdateClearButton(s);
    });
}

static void InitAppSwitcher(void) {
    Hook("SBFluidSwitcherViewController", @selector(viewDidLayoutSubviews), (IMP)new_Switcher_layout, (IMP *)&orig_Switcher_layout);
    Hook("SBFluidSwitcherViewController", NSSelectorFromString(@"_updateAppStatusBarAndHomeGrabberVisibilityAnimated:"),
         (IMP)new_Switcher_updateGrabber, (IMP *)&orig_Switcher_updateGrabber);
}


#pragma mark - Control Center

// Hide Toggle Hints: the text that appears when a connectivity toggle changes
static void (*orig_ccStatusUpdate)(id, SEL, id, id, BOOL);
static void new_ccStatusUpdate(id self, SEL _cmd, id text, id subtitle, BOOL animated) {
    if (B(@"hideCCHints")) return;
    orig_ccStatusUpdate(self, _cmd, text, subtitle, animated);
}
static void (*orig_ccStatusLabel_layout)(UIView *, SEL);
static void new_ccStatusLabel_layout(UIView *self, SEL _cmd) { orig_ccStatusLabel_layout(self, _cmd); if (B(@"hideCCHints")) Hide(self); }
static void (*orig_ccStatusLabel_setAlpha)(UIView *, SEL, CGFloat);
static void new_ccStatusLabel_setAlpha(UIView *self, SEL _cmd, CGFloat a) { orig_ccStatusLabel_setAlpha(self, _cmd, B(@"hideCCHints") ? 0 : a); }
static void (*orig_ccStatusLabel_setHidden)(UIView *, SEL, BOOL);
static void new_ccStatusLabel_setHidden(UIView *self, SEL _cmd, BOOL h) { orig_ccStatusLabel_setHidden(self, _cmd, B(@"hideCCHints") ? YES : h); }

// Disable Completely: Control Center can't be opened
static BOOL (*orig_allowsCC)(id, SEL, id *);
static BOOL new_allowsCC(id self, SEL _cmd, id *explanation) {
    if (B(@"disableCCGB")) return NO;
    return orig_allowsCC(self, _cmd, explanation);
}
static void (*orig_ccPresent)(id, SEL, BOOL, id);
static void new_ccPresent(id self, SEL _cmd, BOOL animated, id completion) {
    if (B(@"disableCCGB")) {
        if (completion) ((void (^)(void))completion)();
        return;
    }
    orig_ccPresent(self, _cmd, animated, completion);
}

// Use Rounded Modules - the same method as Lucent (where it was worked out):
// single buttons become circles, sliders and wide modules capsules (also when expanded),
// big tiles rounded squares with large corners. Only a module's outline and the full-size
// layers inside it are rounded, never a slider's fill-clipping view (rounding that one
// turns the fill into a blob). Expanded menus (other than sliders) keep iOS's own shape.
static Class gCCContainerClass;   // CCUIContentModuleContentContainerView: every module sits in one
static UIView *CCContainerOf(UIView *v) {
    if (!gCCContainerClass) return nil;
    for (UIView *s = v.superview; s; s = s.superview) if ([s isKindOfClass:gCCContainerClass]) return s;
    return nil;
}
static BOOL SameSize(CGSize a, CGSize b) { return fabs(a.width - b.width) < 2 && fabs(a.height - b.height) < 2; }
static BOOL ShapeIsAnimating(CALayer *l) {
    for (int i = 0; l && i < 6; i++, l = l.superlayer)
        for (NSString *k in l.animationKeys)
            if ([k hasPrefix:@"bounds"] || [k hasPrefix:@"position"] || [k hasPrefix:@"cornerRadius"] ||
                [k hasPrefix:@"transform"] || [k hasPrefix:@"frame"]) return YES;
    return NO;
}
static BOOL IsCCSliderName(UIView *v) {
    NSString *n = NSStringFromClass(v.class);
    return [n hasSuffix:@"SliderView"] && ![n hasPrefix:@"_"];
}

// A slider's fill is a full-size rounded material inside a clipping view whose top edge is the
// fill level, so it must be square. The volume slider keeps a hidden twin whose clipping view is
// rounded; when they swap the rounding can end up on the visible one. Square any fill-clipping
// view that is shorter than its slider.
static void SquareSliderFillClips(UIView *root, CGFloat fullHeight, int depth) {
    static Class mt;
    if (!mt) mt = objc_getClass("MTMaterialView");
    for (UIView *v in root.subviews) {
        if (mt && v.clipsToBounds && v.layer.cornerRadius > 0 && v.bounds.size.height < fullHeight - 1) {
            for (UIView *c in v.subviews)
                if ([c isKindOfClass:mt] && c.frame.origin.y < -0.5 && c.bounds.size.height > v.bounds.size.height + 1) {
                    v.layer.cornerRadius = 0;
                    break;
                }
        }
        if (depth > 0) SquareSliderFillClips(v, fullHeight, depth - 1);
    }
}
static CGFloat RoundCCRadius(CGSize sz) {
    CGFloat mn = MIN(sz.width, sz.height);
    if (mn <= 0) return 0;
    if (mn <= 80) return mn / 2;          // single buttons: circle; small sliders, wide tiles: capsule
    return MIN(mn * 0.3, 56);             // big tiles and expanded modules: rounded rectangle
}
// Set a radius the way UIKit / Materials do, so frosted views also round their inner backdrop layers.
static void SetContinuousRadius(UIView *v, CGFloat r) {
    static SEL sel;
    if (!sel) sel = NSSelectorFromString(@"_setContinuousCornerRadius:");
    if ([v respondsToSelector:sel]) ((void (*)(id, SEL, CGFloat))objc_msgSend)(v, sel, r);
    else v.layer.cornerRadius = r;
    if (fabs(v.layer.cornerRadius - r) > 0.5) v.layer.cornerRadius = r;
    v.layer.cornerCurve = kCACornerCurveContinuous;
}
// Whether a view's rounding differs from r: the layer's and UIKit's own continuous radius can differ,
// and some buttons pass the latter on to their "on" background (Screen Recording).
static BOOL RadiusDiffers(UIView *v, CGFloat r) {
    if (fabs(v.layer.cornerRadius - r) > 0.5) return YES;
    SEL get = NSSelectorFromString(@"_continuousCornerRadius");
    if ([v respondsToSelector:get]) {
        CGFloat c = ((CGFloat (*)(id, SEL))objc_msgSend)(v, get);
        if (c > 0 && fabs(c - r) > 0.5) return YES;
    }
    return NO;
}
static void RoundFullSize(UIView *v, CGSize full, CGFloat r, int depth) {
    // Small modules: every full-size layer is rounded (also ones without a radius yet);
    // big ones: only those already rounded, so square content is never cut.
    BOOL small = MIN(full.width, full.height) <= 80;
    for (UIView *s in v.subviews) {
        if (SameSize(s.bounds.size, full) && (small || s.layer.cornerRadius > 0) && RadiusDiffers(s, r))
            SetContinuousRadius(s, r);
        if (depth > 0) RoundFullSize(s, full, r, depth - 1);
    }
}
static void RoundSliders(UIView *v, int depth) {
    for (UIView *s in v.subviews) {
        if (IsCCSliderName(s)) {
            CGFloat r = MIN(s.bounds.size.width, s.bounds.size.height) / 2;   // sliders are capsules, by their own size
            if (r > 0) {
                if (RadiusDiffers(s, r)) SetContinuousRadius(s, r);
                RoundFullSize(s, s.bounds.size, r, 8);
                // same-size wrappers (the flashlight slider's) take the capsule too
                for (UIView *a = s.superview; a && a != v.superview; a = a.superview) {
                    if (!SameSize(a.bounds.size, s.bounds.size)) break;
                    if (a.layer.cornerRadius > 0 && RadiusDiffers(a, r)) SetContinuousRadius(a, r);
                    RoundFullSize(a, a.bounds.size, r, 3);
                    if (a == v) break;
                }
                SquareSliderFillClips(s, s.bounds.size.height, 8);
            }
            continue;
        }
        if (depth > 0) RoundSliders(s, depth - 1);
    }
}
static BOOL HasSlider(UIView *v, int depth) {
    for (UIView *s in v.subviews) {
        if (IsCCSliderName(s)) return YES;
        if (depth > 0 && HasSlider(s, depth - 1)) return YES;
    }
    return NO;
}
// The radius a module should have at its current size, or `stock` to keep iOS's own.
// Decided by size, so it is also right at the start of an expand/collapse animation.
static CGFloat DesiredCCRadius(UIView *container, CGFloat stock) {
    CGSize sz = container.bounds.size;
    CGFloat mn = MIN(sz.width, sz.height), mx = MAX(sz.width, sz.height);
    if (mn <= 0) return stock;
    if (mx / mn >= 1.8 && HasSlider(container, 5)) return mn / 2;   // slider tiles: capsule, small and expanded
    if (mx <= 170) return RoundCCRadius(sz);                         // grid tiles
    return stock;                                                   // expanded menus, calculator, music
}
// If v is a Control Center slider or one of its inner layers: the capsule radius for it, else -1.
static CGFloat SliderCapsuleRadius(UIView *v) {
    if (!B(@"useRoundedCCModules") || !gCCContainerClass) return -1;
    UIView *slider = nil;
    int i = 0;
    for (UIView *s = v; s && i < 8; s = s.superview, i++) {
        if ([s isKindOfClass:gCCContainerClass]) break;
        if (IsCCSliderName(s)) { slider = s; break; }
    }
    if (!slider || !CCContainerOf(slider)) return -1;
    CGFloat mn = MIN(slider.bounds.size.width, slider.bounds.size.height);
    return mn > 0 ? mn / 2 : -1;
}
static void RoundCCModule(UIView *container) {
    if (!B(@"useRoundedCCModules") || !container.window) return;
    CGSize full = container.bounds.size;
    if (ShapeIsAnimating(container.layer)) {   // look again once the expand/collapse has settled
        __weak UIView *weakContainer = container;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UIView *c = weakContainer;
            if (c) RoundCCModule(c);
        });
    }
    CGFloat r = DesiredCCRadius(container, -1);
    if (r < 0) { RoundSliders(container, 6); SquareSliderFillClips(container, full.height, 10); return; }
    if (r <= 0) return;
    if (RadiusDiffers(container, r)) SetContinuousRadius(container, r);
    // Small tiles clip their contents: some buttons (Screen Recording) re-apply their own corners.
    static char kClipKey;
    BOOL compact = MAX(full.width, full.height) <= 170;
    if (compact && !container.layer.masksToBounds) {
        container.layer.masksToBounds = YES;
        objc_setAssociatedObject(container, &kClipKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else if (!compact && objc_getAssociatedObject(container, &kClipKey)) {
        container.layer.masksToBounds = NO;
        objc_setAssociatedObject(container, &kClipKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    RoundFullSize(container, full, r, 10);
    RoundSliders(container, 6);
    SquareSliderFillClips(container, full.height, 10);
}

// The hooks that keep it that way
static void (*orig_ccContainer_layout)(UIView *, SEL);
static void new_ccContainer_layout(UIView *self, SEL _cmd) { orig_ccContainer_layout(self, _cmd); RoundCCModule(self); }
static void (*orig_ccContainer_moved)(UIView *, SEL);
static void new_ccContainer_moved(UIView *self, SEL _cmd) { orig_ccContainer_moved(self, _cmd); if (B(@"useRoundedCCModules")) [self setNeedsLayout]; }
// Control Center sets a tile's radius on grid layout and inside expand/collapse animations:
// give it the round value right there, so it animates straight between the right shapes.
static void (*orig_ccContainer_setRadius)(UIView *, SEL, CGFloat);
static void new_ccContainer_setRadius(UIView *self, SEL _cmd, CGFloat radius) {
    if (B(@"useRoundedCCModules")) { CGFloat r = DesiredCCRadius(self, -1); if (r > 0) radius = r; }
    orig_ccContainer_setRadius(self, _cmd, radius);
}
static void (*orig_ccSliderContent_layout)(UIView *, SEL);
static void new_ccSliderContent_layout(UIView *self, SEL _cmd) {
    orig_ccSliderContent_layout(self, _cmd);
    if (!B(@"useRoundedCCModules")) return;
    UIView *c = CCContainerOf(self);
    if (c) { RoundCCModule(c); SquareSliderFillClips(self, c.bounds.size.height, 3); }
}
static void (*orig_ccButton_layout)(UIView *, SEL);
static void new_ccButton_layout(UIView *self, SEL _cmd) {
    orig_ccButton_layout(self, _cmd);
    if (B(@"useRoundedCCModules")) { UIView *c = CCContainerOf(self); if (c) RoundCCModule(c); }
}
static void (*orig_ccButton_setSelected)(UIView *, SEL, BOOL);
static void new_ccButton_setSelected(UIView *self, SEL _cmd, BOOL sel) {
    orig_ccButton_setSelected(self, _cmd, sel);
    if (B(@"useRoundedCCModules")) { UIView *c = CCContainerOf(self); if (c) RoundCCModule(c); }
}
// Materials inside a module (slider tracks, the expanded music platter) lay out on their own.
static void (*orig_ccMaterial_layout)(UIView *, SEL);
static void new_ccMaterial_layout(UIView *self, SEL _cmd) {
    orig_ccMaterial_layout(self, _cmd);
    if (!B(@"useRoundedCCModules") || !self.window) return;
    UIView *c = CCContainerOf(self);
    if (c) RoundCCModule(c);
}
// Sliders set their inner layers' corners directly (also after an expand, without a layout pass):
// give those setters the capsule value.
static void ForceSliderCapsule(const char *clsName) {
    Class c = objc_getClass(clsName);
    SEL sel = NSSelectorFromString(@"_setContinuousCornerRadius:");
    if (!c || !class_getInstanceMethod(c, sel)) { Log(@"MISSING -[%s _setContinuousCornerRadius:]", clsName); return; }
    IMP *slot = calloc(1, sizeof(IMP));
    IMP imp = imp_implementationWithBlock(^(UIView *self, CGFloat r) {
        CGFloat cap = [self isKindOfClass:UIView.class] ? SliderCapsuleRadius(self) : -1;
        ((void (*)(id, SEL, CGFloat))*slot)(self, sel, cap > 0 ? cap : r);
    });
    MSHookMessageEx(c, sel, imp, slot);
    Log(@"hooked -[%s _setContinuousCornerRadius:] (slider capsule)", clsName);
}
static void HookRoundModules(void) {
    gCCContainerClass = objc_getClass("CCUIContentModuleContentContainerView");
    if (!gCCContainerClass) return;
    Hook("CCUIContentModuleContentContainerView", @selector(layoutSubviews), (IMP)new_ccContainer_layout, (IMP *)&orig_ccContainer_layout);
    Hook("CCUIContentModuleContentContainerView", @selector(didMoveToWindow), (IMP)new_ccContainer_moved, (IMP *)&orig_ccContainer_moved);
    Hook("CCUIContentModuleContentContainerView", NSSelectorFromString(@"_setContinuousCornerRadius:"), (IMP)new_ccContainer_setRadius, (IMP *)&orig_ccContainer_setRadius);
    if (objc_getClass("_CCUIBaseSliderContentView"))
        Hook("_CCUIBaseSliderContentView", @selector(layoutSubviews), (IMP)new_ccSliderContent_layout, (IMP *)&orig_ccSliderContent_layout);
    if (objc_getClass("CCUIButtonModuleView")) {
        Hook("CCUIButtonModuleView", @selector(layoutSubviews), (IMP)new_ccButton_layout, (IMP *)&orig_ccButton_layout);
        Hook("CCUIButtonModuleView", @selector(setSelected:), (IMP)new_ccButton_setSelected, (IMP *)&orig_ccButton_setSelected);
    }
    if (objc_getClass("MTMaterialView"))
        Hook("MTMaterialView", @selector(layoutSubviews), (IMP)new_ccMaterial_layout, (IMP *)&orig_ccMaterial_layout);
    for (NSString *cls in @[@"CCUIContinuousSliderView", @"CCUISteppedSliderView", @"_CCUIBaseSliderContentView", @"MTMaterialView"])
        ForceSliderCapsule(cls.UTF8String);
}

// For ControlCenter18's own Volume slider (below): drop leftover corner animations, then round.
static void DropCornerAnimations(CALayer *layer) {
    for (NSString *key in [layer.animationKeys copy])
        if ([key.lowercaseString containsString:@"corner"]) [layer removeAnimationForKey:key];
}
static void ApplyRadius(UIView *v, CGFloat r) {
    DropCornerAnimations(v.layer);
    if (v.layer.cornerRadius != r) v.layer.cornerRadius = r;
    for (NSString *k in @[@"setContinuousSliderCornerRadius:", @"setContinuousCornerRadius:", @"_setContinuousCornerRadius:"]) {
        SEL sel = NSSelectorFromString(k);
        if ([v respondsToSelector:sel]) ((void (*)(id, SEL, CGFloat))objc_msgSend)(v, sel, r);
    }
}
// ControlCenter18 (another tweak) draws its own Volume slider (C18VolumeView), often shaped by a mask outline.
static void CapsuleMasks(UIView *v, int depth) {
    if (depth > 4) return;
    CGSize sz = v.bounds.size;
    if (sz.width > 20 && sz.height > 20) {
        CGFloat r = RoundCCRadius(sz);
        ApplyRadius(v, r);
        CALayer *mask = v.layer.mask;
        if ([mask isKindOfClass:CAShapeLayer.class]) {
            CGRect b = mask.bounds.size.width > 0 ? mask.bounds : v.bounds;
            ((CAShapeLayer *)mask).path = [UIBezierPath bezierPathWithRoundedRect:b cornerRadius:RoundCCRadius(b.size)].CGPath;
        }
    }
    for (UIView *sv in v.subviews) {
        CGSize s2 = sv.bounds.size;
        if (s2.width >= sz.width - 16 && s2.height >= sz.height - 16) CapsuleMasks(sv, depth + 1);
    }
}
static void (*orig_c18Volume_layout)(UIView *, SEL);
static void new_c18Volume_layout(UIView *self, SEL _cmd) {
    orig_c18Volume_layout(self, _cmd);
    if (!B(@"useRoundedCCModules")) return;
    CapsuleMasks(self, 0);
    __weak UIView *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{ UIView *v = weakSelf; if (v && B(@"useRoundedCCModules")) CapsuleMasks(v, 0); });
}

// Bluetooth & WiFi: really power off when turned off from Control Center
static BOOL ControllerSelected(id ctl, BOOL *known) {
    for (NSString *k in @[@"isSelected", @"selected"]) {
        SEL sel = NSSelectorFromString(k);
        if ([ctl respondsToSelector:sel]) { *known = YES; return ((BOOL (*)(id, SEL))objc_msgSend)(ctl, sel); }
    }
    id button = Get(ctl, @"button");
    if ([button isKindOfClass:UIControl.class]) { *known = YES; return ((UIControl *)button).selected; }
    *known = NO;
    return NO;
}
static void PowerOffWiFi(void) {
    Class c = objc_getClass("SBWiFiManager");
    id m = c ? Call0(c, @"sharedInstance") : nil;
    SEL set = NSSelectorFromString(@"setWiFiEnabled:");
    if ([m respondsToSelector:set]) ((void (*)(id, SEL, BOOL))objc_msgSend)(m, set, NO);
    else { Log(@"control center: MISSING -[SBWiFiManager setWiFiEnabled:]"); WriteReport(); }
}
static void PowerOffBluetooth(void) {
    Class c = objc_getClass("BluetoothManager");
    id m = c ? Call0(c, @"sharedInstance") : nil;
    BOOL did = NO;
    if ([m respondsToSelector:NSSelectorFromString(@"setPowered:")]) { ((void (*)(id, SEL, BOOL))objc_msgSend)(m, NSSelectorFromString(@"setPowered:"), NO); did = YES; }
    if ([m respondsToSelector:NSSelectorFromString(@"setEnabled:")]) { ((void (*)(id, SEL, BOOL))objc_msgSend)(m, NSSelectorFromString(@"setEnabled:"), NO); did = YES; }
    if (!did) { Log(@"control center: MISSING BluetoothManager power methods"); WriteReport(); }
}
static BOOL WiFiPowered(void) {
    Class c = objc_getClass("SBWiFiManager");
    id m = c ? Call0(c, @"sharedInstance") : nil;
    SEL sel = NSSelectorFromString(@"wiFiEnabled");
    return [m respondsToSelector:sel] ? ((BOOL (*)(id, SEL))objc_msgSend)(m, sel) : NO;
}
static BOOL BluetoothPowered(void) {
    Class c = objc_getClass("BluetoothManager");
    id m = c ? Call0(c, @"sharedInstance") : nil;
    for (NSString *k in @[@"powered", @"enabled"]) {
        SEL sel = NSSelectorFromString(k);
        if ([m respondsToSelector:sel]) return ((BOOL (*)(id, SEL))objc_msgSend)(m, sel);
    }
    return NO;
}
// After the tap: if the button now shows "off" but the radio is still powered, really power it off.
static void AfterRadioTap(id ctl, BOOL wifi) {
    if (!B(@"disableRadiosOnTap")) return;
    __weak id weakCtl = ctl;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        id c = weakCtl;
        BOOL known = NO, selected = ControllerSelected(c, &known);
        BOOL powered = wifi ? WiFiPowered() : BluetoothPowered();
        if (known && !selected && powered) { if (wifi) PowerOffWiFi(); else PowerOffBluetooth(); }
    });
}
static void (*orig_wifiTapped)(id, SEL, id);
static void new_wifiTapped(id self, SEL _cmd, id sender) { orig_wifiTapped(self, _cmd, sender); AfterRadioTap(self, YES); }
static void (*orig_btTapped)(id, SEL, id);
static void new_btTapped(id self, SEL _cmd, id sender) { orig_btTapped(self, _cmd, sender); AfterRadioTap(self, NO); }

// The connectivity module is a bundle that loads the first time Control Center opens: hook it then.
static void TryHookCCModules(void) {
    static BOOL statusDone, labelDone, roundDone, wifiDone, btDone;
    if (!roundDone && objc_getClass("CCUIContentModuleContentContainerView") && objc_getClass("CCUIContinuousSliderView")) { HookRoundModules(); roundDone = YES; }
    static BOOL c18Done;
    if (!c18Done && objc_getClass("C18VolumeView")) { Hook("C18VolumeView", @selector(layoutSubviews), (IMP)new_c18Volume_layout, (IMP *)&orig_c18Volume_layout); c18Done = YES; }
    if (!statusDone && objc_getClass("CCUIStatusLabelViewController"))
        { Hook("CCUIStatusLabelViewController", NSSelectorFromString(@"updateStatusText:subtitle:animated:"), (IMP)new_ccStatusUpdate, (IMP *)&orig_ccStatusUpdate); statusDone = YES; }
    if (!labelDone && objc_getClass("CCUIStatusLabel")) {
        Hook("CCUIStatusLabel", @selector(layoutSubviews), (IMP)new_ccStatusLabel_layout, (IMP *)&orig_ccStatusLabel_layout);
        Hook("CCUIStatusLabel", @selector(setAlpha:), (IMP)new_ccStatusLabel_setAlpha, (IMP *)&orig_ccStatusLabel_setAlpha);
        Hook("CCUIStatusLabel", @selector(setHidden:), (IMP)new_ccStatusLabel_setHidden, (IMP *)&orig_ccStatusLabel_setHidden);
        labelDone = YES;
    }
    if (!wifiDone && objc_getClass("CCUIConnectivityWifiViewController"))
        { Hook("CCUIConnectivityWifiViewController", NSSelectorFromString(@"buttonTapped:"), (IMP)new_wifiTapped, (IMP *)&orig_wifiTapped); wifiDone = YES; }
    if (!btDone && objc_getClass("CCUIConnectivityBluetoothViewController"))
        { Hook("CCUIConnectivityBluetoothViewController", NSSelectorFromString(@"buttonTapped:"), (IMP)new_btTapped, (IMP *)&orig_btTapped); btDone = YES; }
}
static void CCImageAdded(const struct mach_header *mh, intptr_t slide) {
    Dl_info info;
    if (!dladdr(mh, &info) || !info.dli_fname || (!strstr(info.dli_fname, "ControlCenter") && !strstr(info.dli_fname, "MediaControls"))) return;
    dispatch_async(dispatch_get_main_queue(), ^{ TryHookCCModules(); WriteReport(); });
}

static void InitControlCenter(void) {
    HookAnywhere(NSSelectorFromString(@"_allowsCapabilityControlCenterWithExplanation:"), kSBImages(), (IMP)new_allowsCC, (IMP *)&orig_allowsCC);
    if (!Hook("SBControlCenterController", NSSelectorFromString(@"presentAnimated:withCompletionHandler:"), (IMP)new_ccPresent, (IMP *)&orig_ccPresent))
        Hook("SBControlCenterController", NSSelectorFromString(@"presentAnimated:completion:"), (IMP)new_ccPresent, (IMP *)&orig_ccPresent); // other iOS 16 spelling, if present
    TryHookCCModules();
    _dyld_register_func_for_add_image(CCImageAdded);
}

#pragma mark - Class probe (helps fix the next round)



#pragma mark - Call confirmation (Phone, FaceTime, WhatsApp)

static BOOL gCallBypass;   // set while a confirmed call is being placed, so it isn't asked twice

static UIViewController *TopViewController(void) {
    UIWindow *win = nil;
    for (UIScene *sc in UIApplication.sharedApplication.connectedScenes)
        if ([sc isKindOfClass:UIWindowScene.class])
            for (UIWindow *w in ((UIWindowScene *)sc).windows) if (w.isKeyWindow) win = w;
    UIViewController *vc = win.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}

// Ask, then run `go` only if the user taps Call. Returns NO if no alert could be shown (caller proceeds normally).
// timeout > 0: the popup closes by itself after that many seconds (WhatsApp gives up on a held call after a few seconds).
static BOOL ConfirmCallTimed(NSString *title, NSString *target, NSInteger timeout, void (^go)(void)) {
    UIViewController *vc = TopViewController();
    if (!vc) return NO;
    NSString *question = target.length ? [NSString stringWithFormat:@"Call %@?", target] : @"Start this call?";
    // Message as styled text: the countdown line gets space above it equal to the alert's bottom padding,
    // so it sits centered between the question and the line above the buttons.
    NSAttributedString *(^styled)(NSInteger) = ^NSAttributedString *(NSInteger left) {
        UIFont *font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
        NSMutableParagraphStyle *center = [NSMutableParagraphStyle new];
        center.alignment = NSTextAlignmentCenter;
        NSMutableAttributedString *m = [[NSMutableAttributedString alloc] initWithString:question
            attributes:@{NSFontAttributeName: font, NSForegroundColorAttributeName: UIColor.labelColor, NSParagraphStyleAttributeName: center}];
        if (timeout > 0) {
            NSMutableParagraphStyle *spaced = [center mutableCopy];
            spaced.paragraphSpacingBefore = 16;
            [m appendAttributedString:[[NSAttributedString alloc] initWithString:[NSString stringWithFormat:@"\nCloses in %ld", (long)left]
                attributes:@{NSFontAttributeName: font, NSForegroundColorAttributeName: UIColor.labelColor, NSParagraphStyleAttributeName: spaced}]];
        }
        return m;
    };
    void (^setMessage)(UIAlertController *, NSInteger) = ^(UIAlertController *al, NSInteger left) {
        @try { [al setValue:styled(left) forKey:@"attributedMessage"]; }
        @catch (__unused NSException *e) { al.message = timeout > 0 ? [NSString stringWithFormat:@"%@\nCloses in %ld", question, (long)left] : question; }
    };
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:question preferredStyle:UIAlertControllerStyleAlert];
    setMessage(a, timeout);
    [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"Call" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
        gCallBypass = YES; go(); gCallBypass = NO;
    }]];
    [vc presentViewController:a animated:YES completion:nil];
    if (timeout > 0) {
        __weak UIAlertController *weakA = a;
        for (NSInteger i = 1; i <= timeout; i++) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                UIAlertController *al = weakA;
                if (!al || !al.presentingViewController) return;          // already answered
                if (i < timeout) setMessage(al, timeout - i);
                else [al dismissViewControllerAnimated:YES completion:nil]; // time's up: nothing is called
            });
        }
    }
    return YES;
}
static BOOL ConfirmCall(NSString *title, NSString *target, void (^go)(void)) { return ConfirmCallTimed(title, target, 3, go); } // 3 s countdown for every call type

// What kind of call a TUDialRequest is: 0 none/unknown, 1 phone, 2 FaceTime
static NSInteger DialKind(id req, BOOL *video, NSString **target) {
    id provider = Call0(req, @"provider");
    BOOL ft = [provider respondsToSelector:@selector(isFaceTimeProvider)] && ((BOOL (*)(id, SEL))objc_msgSend)(provider, @selector(isFaceTimeProvider));
    BOOL tel = [provider respondsToSelector:@selector(isTelephonyProvider)] && ((BOOL (*)(id, SEL))objc_msgSend)(provider, @selector(isTelephonyProvider));
    *video = [req respondsToSelector:@selector(isVideo)] && ((BOOL (*)(id, SEL))objc_msgSend)(req, @selector(isVideo));
    id handle = Call0(req, @"handle");
    NSString *value = Call0(handle, @"value");
    *target = [value isKindOfClass:NSString.class] ? value : nil;
    if (ft) return 2;
    if (tel || !provider) return 1;
    return 0;
}

static BOOL ShouldConfirmDial(id req, NSString **title, NSString **target) {
    if (gCallBypass) return NO;
    BOOL video = NO;
    NSInteger kind = DialKind(req, &video, target);
    if (kind == 1 && B(@"confirmPhoneCalls")) { *title = @"Phone Call"; return YES; }
    if (kind == 2 && B(@"confirmFaceTimeCalls")) { *title = video ? @"FaceTime Video" : @"FaceTime Audio"; return YES; }
    return NO;
}

static void (*orig_launchForDial)(id, SEL, id, id);
static void new_launchForDial(id self, SEL _cmd, id req, id completion) {
    NSString *title = nil, *target = nil;
    id comp = [completion copy];   // the caller's completion can be a stack block: copy before keeping it
    if (ShouldConfirmDial(req, &title, &target) &&
        ConfirmCall(title, target, ^{ orig_launchForDial(self, _cmd, req, comp); })) return;
    orig_launchForDial(self, _cmd, req, completion);
}
static void (*orig_dialCompletion)(id, SEL, id, id);
static void new_dialCompletion(id self, SEL _cmd, id req, id completion) {
    NSString *title = nil, *target = nil;
    id comp = [completion copy];
    if (ShouldConfirmDial(req, &title, &target) &&
        ConfirmCall(title, target, ^{ orig_dialCompletion(self, _cmd, req, comp); })) return;
    orig_dialCompletion(self, _cmd, req, completion);
}

// WhatsApp: outgoing calls are CallKit "start call" transactions
static BOOL IsWhatsApp(void) {
    NSString *bid = NSBundle.mainBundle.bundleIdentifier;
    return [bid hasPrefix:@"net.whatsapp."];
}
// Returns the CallKit "start call" action in the list, if any
static id StartCallAction(NSArray *actions) {
    Class start = objc_getClass("CXStartCallAction");
    for (id a in actions) if (start && [a isKindOfClass:start]) return a;
    return nil;
}
static NSString *WhatsAppTitle(NSArray *actions) {
    if (gCallBypass || !B(@"confirmWhatsAppCalls") || !IsWhatsApp()) return nil;
    id start = StartCallAction(actions);
    if (!start) return nil;
    BOOL video = [start respondsToSelector:@selector(isVideo)] && ((BOOL (*)(id, SEL))objc_msgSend)(start, @selector(isVideo));
    return video ? @"WhatsApp Video" : @"WhatsApp Audio";
}
static void (*orig_cxRequest)(id, SEL, id, id);
static void new_cxRequest(id self, SEL _cmd, id transaction, id completion) {
    NSArray *actions = Call0(transaction, @"actions");
    NSString *title = [actions isKindOfClass:NSArray.class] ? WhatsAppTitle(actions) : nil;
    id comp = [completion copy];
    if (title && ConfirmCallTimed(title, nil, 3, ^{ orig_cxRequest(self, _cmd, transaction, comp); })) return;
    orig_cxRequest(self, _cmd, transaction, completion);
}
static void (*orig_cxRequestAction)(id, SEL, id, id);
static void new_cxRequestAction(id self, SEL _cmd, id action, id completion) {
    NSString *title = action ? WhatsAppTitle(@[action]) : nil;
    id comp = [completion copy];
    if (title && ConfirmCallTimed(title, nil, 3, ^{ orig_cxRequestAction(self, _cmd, action, comp); })) return;
    orig_cxRequestAction(self, _cmd, action, completion);
}
static void (*orig_cxRequestActions)(id, SEL, id, id);
static void new_cxRequestActions(id self, SEL _cmd, id actions, id completion) {
    NSString *title = [actions isKindOfClass:NSArray.class] ? WhatsAppTitle(actions) : nil;
    id comp = [completion copy];
    if (title && ConfirmCallTimed(title, nil, 3, ^{ orig_cxRequestActions(self, _cmd, actions, comp); })) return;
    orig_cxRequestActions(self, _cmd, actions, completion);
}

static void InitCallConfirm(void) {
    if (!B(@"confirmPhoneCalls") && !B(@"confirmFaceTimeCalls") && !B(@"confirmWhatsAppCalls")) return;
    if (B(@"confirmPhoneCalls") || B(@"confirmFaceTimeCalls")) {
        if (!objc_getClass("TUCallCenter")) dlopen("/System/Library/PrivateFrameworks/TelephonyUtilities.framework/TelephonyUtilities", RTLD_LAZY);
        if (objc_getClass("TUCallCenter")) {
            if (class_getInstanceMethod(objc_getClass("TUCallCenter"), NSSelectorFromString(@"launchAppForDialRequest:completion:")))
                Hook("TUCallCenter", NSSelectorFromString(@"launchAppForDialRequest:completion:"), (IMP)new_launchForDial, (IMP *)&orig_launchForDial);
            if (class_getInstanceMethod(objc_getClass("TUCallCenter"), NSSelectorFromString(@"dialWithRequest:completion:")))
                Hook("TUCallCenter", NSSelectorFromString(@"dialWithRequest:completion:"), (IMP)new_dialCompletion, (IMP *)&orig_dialCompletion);
        }
    }
    if (B(@"confirmWhatsAppCalls") && IsWhatsApp()) {
        if (!objc_getClass("CXCallController")) dlopen("/System/Library/Frameworks/CallKit.framework/CallKit", RTLD_LAZY);
        Hook("CXCallController", NSSelectorFromString(@"requestTransaction:completion:"), (IMP)new_cxRequest, (IMP *)&orig_cxRequest);
        Hook("CXCallController", NSSelectorFromString(@"requestTransactionWithAction:completion:"), (IMP)new_cxRequestAction, (IMP *)&orig_cxRequestAction);
        Hook("CXCallController", NSSelectorFromString(@"requestTransactionWithActions:completion:"), (IMP)new_cxRequestActions, (IMP *)&orig_cxRequestActions);
    }
}


#pragma mark - Miscellaneous: App Store Updates tab, Safari new tab button

// --- App Store: Arcade tab -> Updates ---
static BOOL IsArcadeTab(UIViewController *vc) {
    NSString *t = vc.tabBarItem.title;
    NSString *cls = NSStringFromClass(vc.class);
    UIViewController *top = [vc isKindOfClass:UINavigationController.class] ? ((UINavigationController *)vc).viewControllers.firstObject : nil;
    return [t isEqualToString:@"Arcade"] || [t isEqualToString:@"Updates"] || [cls containsString:@"rcade"] || [NSStringFromClass(top.class) containsString:@"rcade"];
}
static void OpenAppStoreUpdates(void) {
    NSURL *u = [NSURL URLWithString:@"itms-apps://apps.apple.com/updates"];
    [UIApplication.sharedApplication openURL:u options:@{} completionHandler:nil];
}
static void RelabelArcade(UITabBarController *tbc) {
    for (UIViewController *vc in tbc.viewControllers) {
        if (!IsArcadeTab(vc)) continue;
        UITabBarItem *item = vc.tabBarItem;
        if (![item.title isEqualToString:@"Updates"]) {
            item.title = @"Updates";
            item.image = [UIImage systemImageNamed:@"arrow.down.app"];
            item.selectedImage = [UIImage systemImageNamed:@"arrow.down.app.fill"];
        }
    }
}
static void (*orig_asTabs_layout)(UITabBarController *, SEL);
static void new_asTabs_layout(UITabBarController *self, SEL _cmd) {
    orig_asTabs_layout(self, _cmd);
    if (B(@"useArcadeUpdates")) RelabelArcade(self);
}
static void (*orig_asSetSelectedVC)(UITabBarController *, SEL, UIViewController *);
static void new_asSetSelectedVC(UITabBarController *self, SEL _cmd, UIViewController *vc) {
    if (B(@"useArcadeUpdates") && self.viewControllers.count && IsArcadeTab(vc)) { OpenAppStoreUpdates(); return; }
    orig_asSetSelectedVC(self, _cmd, vc);
}
static void (*orig_asPrivSetSelectedVC)(UITabBarController *, SEL, UIViewController *);
static void new_asPrivSetSelectedVC(UITabBarController *self, SEL _cmd, UIViewController *vc) {
    if (B(@"useArcadeUpdates") && self.viewControllers.count && IsArcadeTab(vc)) { OpenAppStoreUpdates(); return; }
    orig_asPrivSetSelectedVC(self, _cmd, vc);
}
static void (*orig_asSetSelectedIndex)(UITabBarController *, SEL, NSUInteger);
static void new_asSetSelectedIndex(UITabBarController *self, SEL _cmd, NSUInteger idx) {
    NSArray *vcs = self.viewControllers;
    if (B(@"useArcadeUpdates") && idx < vcs.count && IsArcadeTab(vcs[idx])) { OpenAppStoreUpdates(); return; }
    orig_asSetSelectedIndex(self, _cmd, idx);
}
static void InitAppStore(void) {
    if (!B(@"useArcadeUpdates")) return;
    Hook("UITabBarController", @selector(viewDidLayoutSubviews), (IMP)new_asTabs_layout, (IMP *)&orig_asTabs_layout);
    Hook("UITabBarController", @selector(setSelectedViewController:), (IMP)new_asSetSelectedVC, (IMP *)&orig_asSetSelectedVC);
    Hook("UITabBarController", NSSelectorFromString(@"_setSelectedViewController:"), (IMP)new_asPrivSetSelectedVC, (IMP *)&orig_asPrivSetSelectedVC);
    Hook("UITabBarController", @selector(setSelectedIndex:), (IMP)new_asSetSelectedIndex, (IMP *)&orig_asSetSelectedIndex);
}

// --- Safari: "+" (new tab) between Bookmarks and Tabs ---
#define Orb_SAFARI_PLUS_TAG 0x16AB
static NSArray<NSString *> *NewTabSelectorNames(void) {
    return @[@"newTab:", @"openNewTab:", @"newTabKeyPressed", @"newTabKeyPressed:", @"openNewTabKeyPressed:",
             @"_newTab:", @"newTabButtonPressed:", @"_newTabButtonPressed:", @"addTab:"];
}
static BOOL TryNewTabOn(id target, id sender) {
    if (!target) return NO;
    for (NSString *n in NewTabSelectorNames()) {
        SEL sel = NSSelectorFromString(n);
        if (![target respondsToSelector:sel]) continue;
        if ([n hasSuffix:@":"]) ((void (*)(id, SEL, id))objc_msgSend)(target, sel, sender);
        else ((void (*)(id, SEL))objc_msgSend)(target, sel);
        return YES;
    }
    return NO;
}
static NSArray *NewTabishMethods(id obj) {
    NSMutableArray *found = [NSMutableArray array];
    for (Class c = object_getClass(obj); c && c != NSObject.class && found.count < 12; c = class_getSuperclass(c)) {
        unsigned int n = 0;
        Method *ms = class_copyMethodList(c, &n);
        for (unsigned int i = 0; i < n; i++) {
            NSString *name = NSStringFromSelector(method_getName(ms[i]));
            if ([name.lowercaseString containsString:@"newtab"] || [name.lowercaseString containsString:@"newblanktab"])
                [found addObject:[NSString stringWithFormat:@"%@ %@", NSStringFromClass(c), name]];
        }
        free(ms);
    }
    return found;
}
@interface OrbSafariHandler : NSObject
@end
@implementation OrbSafariHandler
- (void)newTab:(id)sender {
    // 1. responder chain (Safari's keyboard "New Tab" command)
    for (NSString *n in NewTabSelectorNames()) {
        SEL sel = NSSelectorFromString(n);
        id target = [UIApplication.sharedApplication targetForAction:sel withSender:sender];
        if (target && target != self && TryNewTabOn(target, sender)) return;
    }
    // 2. Safari's browser controller from the root view controller
    UIViewController *root = TopViewController();
    while (root.presentingViewController) root = root.presentingViewController;
    id browser = Get(root, @"browserController") ?: Get(root, @"activeBrowserController");
    if (TryNewTabOn(browser, sender) || TryNewTabOn(Get(browser, @"tabController"), sender)) return;
    // 3. nothing found: show what exists so it can be fixed
    NSMutableArray *names = [NSMutableArray array];
    [names addObjectsFromArray:NewTabishMethods(root)];
    [names addObjectsFromArray:NewTabishMethods(browser)];
    [names addObjectsFromArray:NewTabishMethods(Get(browser, @"tabController"))];
    NSString *msg = [NSString stringWithFormat:@"root %@, browser %@\n%@", NSStringFromClass([root class]), NSStringFromClass([browser class]), [names componentsJoinedByString:@"\n"]];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Orbit: new tab not found" message:msg preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"Copy" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { UIPasteboard.generalPasteboard.string = msg; }]];
    [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
    [TopViewController() presentViewController:a animated:YES completion:nil];
}
@end
static OrbSafariHandler *gSafariHandler;

static BOOL IsSpaceItem(UIBarButtonItem *it) {
    // flexible/fixed spaces have no view, title or image
    return it.customView == nil && it.title.length == 0 && it.image == nil && it.action == NULL;
}
static NSArray *ItemsWithPlus(NSArray *items) {
    if (items.count < 5) return items;
    for (UIBarButtonItem *it in items) if (it.tag == Orb_SAFARI_PLUS_TAG) return items;
    NSInteger buttons = 0, last = -1;
    for (NSInteger i = 0; i < (NSInteger)items.count; i++) if (!IsSpaceItem(items[i])) { buttons++; last = i; }
    if (buttons < 4 || last < 0) return items;                       // not the main bottom toolbar
    if (!gSafariHandler) gSafariHandler = [OrbSafariHandler new];
    UIBarButtonItem *plus = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"plus"] style:UIBarButtonItemStylePlain
                                                            target:gSafariHandler action:@selector(newTab:)];
    plus.tag = Orb_SAFARI_PLUS_TAG;
    plus.accessibilityLabel = @"New Tab";
    UIBarButtonItem *flex = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:NULL];
    NSMutableArray *out = [items mutableCopy];
    [out insertObject:flex atIndex:last];       // ... Bookmarks, flex, [+], flex, Tabs
    [out insertObject:plus atIndex:last];
    return out;
}
static void (*orig_toolbarSetItems)(UIToolbar *, SEL, NSArray *, BOOL);
static void new_toolbarSetItems(UIToolbar *self, SEL _cmd, NSArray *items, BOOL animated) {
    NSString *n = NSStringFromClass(self.class);
    if (B(@"safariNewTabButton") && ([n containsString:@"SF"] || [n containsString:@"Browser"]))
        items = ItemsWithPlus(items);
    orig_toolbarSetItems(self, _cmd, items, animated);
}
static void InitSafari(void) {
    if (!B(@"safariNewTabButton")) return;
    Hook("UIToolbar", @selector(setItems:animated:), (IMP)new_toolbarSetItems, (IMP *)&orig_toolbarSetItems);
}



#pragma mark - Settings: group Tweaks, App Store apps and System apps into three pages

// Specifiers moved out of the Settings main list, per category: 0 Tweaks, 1 Apps, 2 System Apps.
static NSMutableArray *gCatSpecs[3];
static NSMutableArray *gStoreWallet; // App Store + Wallet, first section of System Apps
static NSString *const kOrbCat = @"orbCategory";

static NSString *CatName(int c) {
    NSString *keys[3] = { @"catNameTweaks", @"catNameApps", @"catNameSystem" };
    NSString *defs[3] = { @"Tweaks", @"Apps", @"System Apps" };
    return S(keys[c]) ?: defs[c];
}

static UIImage *CatIcon(int c) {
    NSString *sym[3] = { @"puzzlepiece.extension.fill", @"square.grid.2x2.fill", @"gearshape.fill" };
    UIColor *bg[3] = { UIColor.systemOrangeColor, UIColor.systemBlueColor, UIColor.systemGrayColor };
    CGFloat size = 29;
    NSString *symbol = sym[c];
    UIColor *color = bg[c];
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(size, size)];
    return [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [color setFill];
        [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, size, size) cornerRadius:6.5] fill];
        UIImage *g = [[UIImage systemImageNamed:symbol withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIImageSymbolWeightSemibold]]
                      imageWithTintColor:UIColor.whiteColor renderingMode:UIImageRenderingModeAlwaysOriginal];
        [g drawInRect:CGRectMake((size - g.size.width) / 2, (size - g.size.height) / 2, g.size.width, g.size.height)];
    }];
}

static BOOL PathIsJailbreak(NSString *p) {
    return [p isKindOfClass:NSString.class] && ([p containsString:@"/.jbroot-"] || [p hasPrefix:@"/var/jb/"] || [p containsString:@"/PreferenceLoader/"]);
}

static BOOL SpecIsTweak(id spec) {
    NSDictionary *pr = [spec respondsToSelector:@selector(properties)] ? [spec performSelector:@selector(properties)] : nil;
    if (pr[@"pl_bundle"] || pr[@"pl_filter"] || pr[@"pl_alt_plist_name"]) return YES;
    for (NSString *k in @[@"bundlePath", @"lazy-bundle", @"icon", @"iconPath"]) if (PathIsJailbreak(pr[k])) return YES;
    for (id v in pr.allValues) if ([v isKindOfClass:NSBundle.class] && PathIsJailbreak([v bundlePath])) return YES;
    Class dc = nil;
    @try { dc = [spec valueForKey:@"detailControllerClass"]; } @catch (NSException *e) {}
    if (dc && PathIsJailbreak([NSBundle bundleForClass:dc].bundlePath)) return YES;
    return NO;
}

static BOOL SpecIsOurs(id spec) {
    if (![spec respondsToSelector:@selector(propertyForKey:)]) return NO;
    return [[spec performSelector:@selector(propertyForKey:) withObject:kOrbCat] boolValue];
}

static BOOL SpecIsGroup(id spec) {
    @try { return [[spec valueForKey:@"cellType"] integerValue] == 0; } @catch (NSException *e) { return NO; }
}

// iOS slides rows in (VPN, Family) while the page opens. A row that is still on its way when the table is reloaded
// stays behind at its old place, on top of the list, until its animation is over: a second VPN row for half a second.
// A cell that the reloaded table doesn't count as one of its rows is such a leftover. The table shows it again by
// itself if it ever reuses it.
static void HideLeftoverRows(UITableView *tv) {
    if (![tv isKindOfClass:UITableView.class] || !tv.window) return;
    [tv layoutIfNeeded];
    NSArray *rows = tv.visibleCells;
    if (!rows.count) return;
    NSMutableArray<UIView *> *all = [tv.subviews mutableCopy];
    for (UIView *v in tv.subviews) if ([NSStringFromClass(v.class) containsString:@"WrapperView"]) [all addObjectsFromArray:v.subviews];
    for (UIView *v in all)
        if ([v isKindOfClass:UITableViewCell.class] && !v.hidden && ![rows containsObject:v] && ![tv indexPathForCell:(UITableViewCell *)v]) v.hidden = YES;
}

static void OrganizeSettings(id ctrl) {
    if (!B(@"groupSettingsApps")) return;
    NSArray *cur = [ctrl valueForKey:@"_specifiers"];
    if (![cur isKindOfClass:NSArray.class] || !cur.count) return;
    @try {
        for (int c = 0; c < 3; c++) if (!gCatSpecs[c]) gCatSpecs[c] = [NSMutableArray array];
        if (!gStoreWallet) gStoreWallet = [NSMutableArray array];
        // classify every non-group specifier; system-app groups also take their unknown neighbours
        NSMutableArray *kept = [NSMutableArray array];
        NSMutableArray *group = [NSMutableArray array]; // current group: header + items
        __block BOOL moved = NO;
        void (^flush)(void) = ^{
            if (!group.count) return;
            id header = SpecIsGroup(group.firstObject) ? group.firstObject : nil;
            NSArray *items = header ? [group subarrayWithRange:NSMakeRange(1, group.count - 1)] : [group copy];
            NSString *gid = header && [header respondsToSelector:@selector(identifier)] ? [header performSelector:@selector(identifier)] : nil;
            // Apple's group IDs on the Settings main page (iOS 16/17)
            BOOL appsGroup = [gid isEqualToString:@"THIRD_PARTY_GROUP"];
            BOOL systemGroup = [@[@"ACCOUNTS_GROUP", @"MEDIA_GROUP"] containsObject:gid ?: @""];
            NSMutableArray *stay = [NSMutableArray array];
            BOOL sectionStarted = NO;
            for (id sp in items) {
                if (SpecIsOurs(sp)) continue; // our own links: rebuilt below
                if (!SpecIsTweak(sp) && systemGroup && !appsGroup && !sectionStarted) {
                    // System Apps keeps Apple's sections: start a new one for this group
                    [gCatSpecs[2] addObject:((id (*)(id, SEL))objc_msgSend)(objc_getClass("PSSpecifier"), @selector(emptyGroupSpecifier))];
                    sectionStarted = YES;
                }
                NSString *sid = [sp respondsToSelector:@selector(identifier)] ? [sp performSelector:@selector(identifier)] : nil;
                if (!appsGroup && [@[@"STORE", @"PASSBOOK"] containsObject:sid ?: @""]) {
                    // App Store and Wallet go to the first System Apps section, wherever Apple placed them
                    if (![gStoreWallet containsObject:sp]) [gStoreWallet addObject:sp];
                    moved = YES;
                    continue;
                }
                int cat = SpecIsTweak(sp) ? 0 : appsGroup ? 1 : systemGroup ? 2 : -1;
                if (cat < 0) { [stay addObject:sp]; continue; }
                if (![gCatSpecs[cat] containsObject:sp]) [gCatSpecs[cat] addObject:sp];
                moved = YES;
            }
            // keep the third-party group header: iOS inserts App Store apps after it later
            if (appsGroup && header && !stay.count) { [kept addObject:header]; [group removeAllObjects]; return; }
            if (stay.count) { if (header) [kept addObject:header]; [kept addObjectsFromArray:stay]; }
            else if (header && !items.count) [kept addObject:header]; // empty group from Apple: leave it
            [group removeAllObjects];
        };
        for (id sp in cur) {
            if (SpecIsGroup(sp)) flush();
            if (!SpecIsOurs(sp)) [group addObject:sp];
        }
        flush();
        BOOL hasLinks = NO;
        for (id sp in cur) if (SpecIsOurs(sp)) { hasLinks = YES; break; }
        BOOL anyStored = gCatSpecs[0].count || gCatSpecs[1].count || gCatSpecs[2].count || gStoreWallet.count;
        if (!moved && (hasLinks || !anyStored)) return;
        // our three links go right after the first group (the Apple Account / search area)
        Class PSS = objc_getClass("PSSpecifier");
        Class catCtrl = objc_getClass("OrbCategoryListController");
        NSMutableArray *links = [NSMutableArray array];
        // links already on screen: keep the same objects in the same place so nothing moves
        NSMutableArray *existing = [NSMutableArray array];
        for (id sp in cur) if (SpecIsOurs(sp)) [existing addObject:sp];
        if (existing.count) {
            // links already on screen: only remove the rows that moved, one by one and without reloading
            // the table, so Apple's own animations (like the Family row sliding in) stay smooth
            NSMutableArray *gone = [NSMutableArray array];
            for (id sp in cur) if (!SpecIsOurs(sp) && ![kept containsObject:sp]) [gone addObject:sp];
            SEL rm = @selector(removeSpecifier:animated:);
            for (id sp in gone) {
                if ([ctrl respondsToSelector:rm]) ((void (*)(id, SEL, id, BOOL))objc_msgSend)(ctrl, rm, sp, NO);
            }
            return;
        }
        id hdr = ((id (*)(id, SEL))objc_msgSend)(PSS, @selector(emptyGroupSpecifier));
        [hdr performSelector:@selector(setProperty:forKey:) withObject:@YES withObject:kOrbCat];
        [links addObject:hdr];
        for (int c = 0; c < 3; c++) {
            id link = ((id (*)(id, SEL, id, id, SEL, SEL, Class, NSInteger, Class))objc_msgSend)(PSS,
                @selector(preferenceSpecifierNamed:target:set:get:detail:cell:edit:), CatName(c), nil, NULL, NULL, catCtrl, 2, Nil);
            [link performSelector:@selector(setProperty:forKey:) withObject:@(c + 1) withObject:kOrbCat];
            [link performSelector:@selector(setProperty:forKey:) withObject:CatIcon(c) withObject:@"iconImage"];
            [link performSelector:@selector(setIdentifier:) withObject:[NSString stringWithFormat:@"Orb_CAT_%d", c]];
            [links addObject:link];
        }
        // right after the Apple Account group if we can find it, else after the first group
        NSUInteger at = 0, acct = NSNotFound;
        for (NSUInteger i = 0; i < kept.count; i++) {
            if (!SpecIsGroup(kept[i])) continue;
            NSString *gid = [kept[i] respondsToSelector:@selector(identifier)] ? [kept[i] performSelector:@selector(identifier)] : nil;
            if ([gid isEqualToString:@"APPLE_ACCOUNT_GROUP"] || [gid isEqualToString:@"PRIMARY_APPLE_ACCOUNT_GROUP"]) acct = i;
        }
        NSUInteger from = acct != NSNotFound ? acct : 0;
        for (NSUInteger i = from + 1; i < kept.count; i++) if (SpecIsGroup(kept[i])) { at = i; break; }
        if (!at) at = kept.count;
        if (links.count > 1) [kept insertObjects:links atIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(at, links.count)]];
        if ([ctrl respondsToSelector:@selector(setSpecifiers:)]) [ctrl performSelector:@selector(setSpecifiers:) withObject:kept];
        else { [ctrl setValue:kept forKey:@"_specifiers"]; }
        UITableView *tv = [ctrl respondsToSelector:@selector(table)] ? [ctrl performSelector:@selector(table)] : nil;
        [UIView performWithoutAnimation:^{ [tv reloadData]; HideLeftoverRows(tv); }];
    } @catch (NSException *e) { Log(@"OrganizeSettings: %@", e); }
}

static void ScheduleOrganize(id ctrl) {
    if (!B(@"groupSettingsApps")) return;
    __weak id w = ctrl;
    dispatch_async(dispatch_get_main_queue(), ^{ OrganizeSettings(w); });
}

static id (*orig_Prefs_specifiers)(id, SEL);
static id new_Prefs_specifiers(id self, SEL _cmd) {
    BOOL fresh = [self valueForKey:@"_specifiers"] == nil;
    id r = orig_Prefs_specifiers(self, _cmd);
    if (fresh && B(@"groupSettingsApps")) {
        for (int c = 0; c < 3; c++) [gCatSpecs[c] removeAllObjects];
        [gStoreWallet removeAllObjects];
        ScheduleOrganize(self);
    }
    return r;
}
static void (*orig_Prefs_insertC1)(id, SEL, id, id, BOOL);
static void new_Prefs_insertC1(id self, SEL _cmd, id specs, id after, BOOL anim) { orig_Prefs_insertC1(self, _cmd, specs, after, anim); ScheduleOrganize(self); }
static void (*orig_Prefs_insertC2)(id, SEL, id, NSInteger, BOOL);
static void new_Prefs_insertC2(id self, SEL _cmd, id specs, NSInteger idx, BOOL anim) { orig_Prefs_insertC2(self, _cmd, specs, idx, anim); ScheduleOrganize(self); }
static void (*orig_Prefs_addSpecs)(id, SEL, id, BOOL);
static void new_Prefs_addSpecs(id self, SEL _cmd, id specs, BOOL anim) { orig_Prefs_addSpecs(self, _cmd, specs, anim); ScheduleOrganize(self); }
static void (*orig_Prefs_insertMoved)(id, SEL, BOOL);
static void new_Prefs_insertMoved(id self, SEL _cmd, BOOL anim) { orig_Prefs_insertMoved(self, _cmd, anim); ScheduleOrganize(self); }
static void (*orig_Prefs_insertOrdered)(id, SEL, id, BOOL);
static void new_Prefs_insertOrdered(id self, SEL _cmd, id spec, BOOL anim) { orig_Prefs_insertOrdered(self, _cmd, spec, anim); ScheduleOrganize(self); }
static void (*orig_Prefs_viewWillAppear)(id, SEL, BOOL);
static void new_Prefs_viewWillAppear(id self, SEL _cmd, BOOL a) { orig_Prefs_viewWillAppear(self, _cmd, a); ScheduleOrganize(self); }

// The page that shows one category.
static IMP sCatSuperViewDidLoad;
static id OrbCat_specifiers(id self, SEL _cmd) {
    id specs = [self valueForKey:@"_specifiers"];
    if (specs) return specs;
    id me = [self respondsToSelector:@selector(specifier)] ? [self performSelector:@selector(specifier)] : nil;
    int c = [[me performSelector:@selector(propertyForKey:) withObject:kOrbCat] intValue] - 1;
    NSMutableArray *out = [NSMutableArray array];
    if (c != 2) [out addObject:((id (*)(id, SEL))objc_msgSend)(objc_getClass("PSSpecifier"), @selector(emptyGroupSpecifier))];
    if (c >= 0 && c < 3) {
        NSArray *items = [gCatSpecs[c] sortedArrayUsingComparator:^NSComparisonResult(id a, id b) {
            return [[a performSelector:@selector(name)] localizedCaseInsensitiveCompare:[b performSelector:@selector(name)] ?: @""];
        }];
        if (c == 2) { // system apps: App Store + Wallet first, then Apple's own sections and order
            NSMutableArray *sys = [NSMutableArray array];
            if (gStoreWallet.count) {
                [sys addObject:((id (*)(id, SEL))objc_msgSend)(objc_getClass("PSSpecifier"), @selector(emptyGroupSpecifier))];
                [sys addObjectsFromArray:[gStoreWallet sortedArrayUsingComparator:^NSComparisonResult(id a, id b) {
                    // App Store before Wallet
                    return [[a performSelector:@selector(identifier)] isEqualToString:@"STORE"] ? NSOrderedAscending : NSOrderedDescending;
                }]];
            }
            [sys addObjectsFromArray:gCatSpecs[2]];
            items = sys;
        }
        [out addObjectsFromArray:items];
    }
    [self setValue:out forKey:@"_specifiers"];
    return out;
}
static void OrbCat_viewDidLoad(UIViewController *self, SEL _cmd) {
    if (sCatSuperViewDidLoad) ((void (*)(id, SEL))sCatSuperViewDidLoad)(self, _cmd);
    id me = [self respondsToSelector:@selector(specifier)] ? [self performSelector:@selector(specifier)] : nil;
    if ([me respondsToSelector:@selector(name)]) self.title = [me performSelector:@selector(name)];
}

static void InitSettingsGroups(void) {
    if (!B(@"groupSettingsApps")) return;
    Class base = objc_getClass("PSListController");
    if (base && !objc_getClass("OrbCategoryListController")) {
        sCatSuperViewDidLoad = class_getMethodImplementation(base, @selector(viewDidLoad));
        Class c = objc_allocateClassPair(base, "OrbCategoryListController", 0);
        class_addMethod(c, @selector(specifiers), (IMP)OrbCat_specifiers, "@@:");
        class_addMethod(c, @selector(viewDidLoad), (IMP)OrbCat_viewDidLoad, "v@:");
        objc_registerClassPair(c);
    }
    const char *root = objc_getClass("PSUIPrefsListController") ? "PSUIPrefsListController" : "PrefsListController";
    Hook(root, @selector(specifiers), (IMP)new_Prefs_specifiers, (IMP *)&orig_Prefs_specifiers);
    Hook(root, @selector(viewWillAppear:), (IMP)new_Prefs_viewWillAppear, (IMP *)&orig_Prefs_viewWillAppear);
    Class rc = objc_getClass(root);
    // insert methods live on PSListController; hook them only for the root class
    SEL s1 = @selector(insertContiguousSpecifiers:afterSpecifier:animated:);
    SEL s2 = @selector(insertContiguousSpecifiers:atIndex:animated:);
    SEL s3 = @selector(addSpecifiersFromArray:animated:);
    if (rc && class_getInstanceMethod(rc, s1)) MSHookMessageEx(rc, s1, (IMP)new_Prefs_insertC1, (IMP *)&orig_Prefs_insertC1);
    if (rc && class_getInstanceMethod(rc, s2)) MSHookMessageEx(rc, s2, (IMP)new_Prefs_insertC2, (IMP *)&orig_Prefs_insertC2);
    if (rc && class_getInstanceMethod(rc, s3)) MSHookMessageEx(rc, s3, (IMP)new_Prefs_addSpecs, (IMP *)&orig_Prefs_addSpecs);
    SEL s4 = @selector(insertMovedThirdPartySpecifiersAnimated:);
    SEL s5 = @selector(insertOrderedSpecifier:animated:);
    if (rc && class_getInstanceMethod(rc, s4)) MSHookMessageEx(rc, s4, (IMP)new_Prefs_insertMoved, (IMP *)&orig_Prefs_insertMoved);
    if (rc && class_getInstanceMethod(rc, s5)) MSHookMessageEx(rc, s5, (IMP)new_Prefs_insertOrdered, (IMP *)&orig_Prefs_insertOrdered);
}

#pragma mark - SpringBoard: hide Zetsu's items in the app icon menu

// Zetsu (windowed apps) adds a section to every app icon's long-press menu: its title ("Zestu"/"Zetsu")
// with Window and Split Views. Zetsu has no setting for it, so Orbit drops that section whenever SpringBoard
// builds a menu. Zetsu itself keeps working (Control Center module).
static BOOL IsZetsuElement(UIMenuElement *e) {
    NSString *ident = nil;
    if ([e isKindOfClass:UIMenu.class]) ident = ((UIMenu *)e).identifier;
    else if ([e isKindOfClass:UIAction.class]) ident = ((UIAction *)e).identifier;
    NSString *hay = [NSString stringWithFormat:@"%@ %@", e.title ?: @"", ident ?: @""].lowercaseString;
    for (NSString *w in @[@"zetsu", @"zestu", @"dcsyhi"]) if ([hay containsString:w]) return YES;
    return NO;
}
static NSArray *WithoutZetsu(NSArray *children) {
    if (!B(@"hideZetsuMenu") || !children.count) return children;
    NSMutableArray *keep = [NSMutableArray arrayWithCapacity:children.count];
    for (UIMenuElement *e in children) {
        if ([e isKindOfClass:UIMenuElement.class] && IsZetsuElement(e)) {
            static NSMutableSet *logged;
            if (!logged) logged = [NSMutableSet set];
            NSString *t = e.title ?: @"?";
            if (![logged containsObject:t]) { [logged addObject:t]; Log(@"zetsu: removed menu item '%@'", t); WriteReport(); }
            continue;
        }
        [keep addObject:e];
    }
    return keep.count == children.count ? children : keep;
}
static UIMenu *(*orig_menuWithTitle)(id, SEL, NSString *, UIImage *, UIMenuIdentifier, UIMenuOptions, NSArray *);
static UIMenu *new_menuWithTitle(id self, SEL _cmd, NSString *title, UIImage *image, UIMenuIdentifier ident, UIMenuOptions opts, NSArray *children) {
    return orig_menuWithTitle(self, _cmd, title, image, ident, opts, WithoutZetsu(children));
}
static UIMenu *(*orig_menuReplacingChildren)(UIMenu *, SEL, NSArray *);
static UIMenu *new_menuReplacingChildren(UIMenu *self, SEL _cmd, NSArray *children) {
    return orig_menuReplacingChildren(self, _cmd, WithoutZetsu(children));
}
static void InitHideZetsuMenu(void) {
    HookClass("UIMenu", @selector(menuWithTitle:image:identifier:options:children:), (IMP)new_menuWithTitle, (IMP *)&orig_menuWithTitle);
    Hook("UIMenu", @selector(menuByReplacingChildren:), (IMP)new_menuReplacingChildren, (IMP *)&orig_menuReplacingChildren);
}

#pragma mark - Init

#define CRASH_FILE @"/var/mobile/Library/Preferences/com.stefanncm.orbit.crashcount.txt"
static int ReadCrashCount(void) { return [[NSString stringWithContentsOfFile:CRASH_FILE encoding:NSUTF8StringEncoding error:nil] intValue]; }
static void WriteCrashCount(int n) { [[NSString stringWithFormat:@"%d", n] writeToFile:CRASH_FILE atomically:YES encoding:NSUTF8StringEncoding error:nil]; }

// Respring request from the settings page
static void RespringRequested(CFNotificationCenterRef c, void *o, CFStringRef n, const void *obj, CFDictionaryRef u) {
    WriteCrashCount(0); // a deliberate respring must not count as a crash
    dispatch_async(dispatch_get_main_queue(), ^{
        id app = UIApplication.sharedApplication;
        SEL relaunch = NSSelectorFromString(@"_relaunchSpringBoardNow");
        if ([app respondsToSelector:relaunch]) {
            ((void (*)(id, SEL))objc_msgSend)(app, relaunch);
            return;
        }
        Class actCls = objc_getClass("SBSRelaunchAction"), svcCls = objc_getClass("FBSSystemService");
        if (actCls && svcCls) {
            id action = ((id (*)(id, SEL, id, NSUInteger, id))objc_msgSend)(actCls, NSSelectorFromString(@"actionWithReason:options:targetURL:"), @"RestartRenderServer", 4, nil);
            id svc = ((id (*)(id, SEL))objc_msgSend)(svcCls, NSSelectorFromString(@"sharedService"));
            if (action && svc) {
                ((void (*)(id, SEL, id, id))objc_msgSend)(svc, NSSelectorFromString(@"sendActions:withResult:"), [NSSet setWithObject:action], nil);
                return;
            }
        }
        exit(0); // last resort: launchd restarts SpringBoard
    });
}

static void PrefsChanged(CFNotificationCenterRef c, void *o, CFStringRef n, const void *obj, CFDictionaryRef u) {
    if (!gIsSpringBoard) { dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{ LoadPrefs(); }); return; }
    LoadPrefs();
    FloatingDockRefresh();
    if (gIsSpringBoard) WriteCrashCount(0); // changing any Lynx setting re-arms the tweak after a crash-disable
}

__attribute__((constructor)) static void OrbitInit(void) {
    @autoreleasepool {
        // iOS 15, 16 and 17
        if (@available(iOS 15.0, *)) {} else return;
        gBefore17 = ![NSProcessInfo.processInfo isOperatingSystemAtLeastVersion:(NSOperatingSystemVersion){17, 0, 0}];
        gIOS15 = ![NSProcessInfo.processInfo isOperatingSystemAtLeastVersion:(NSOperatingSystemVersion){16, 0, 0}];
        if (gIOS15) {
            gDeferScans = YES;
            // queued first, so it runs before the deferred searches
            dispatch_async(dispatch_get_main_queue(), ^{ gDeferScans = NO; });
        }
        gReport = [NSMutableString string];
        NSString *bid = NSBundle.mainBundle.bundleIdentifier;
        gIsSpringBoard = [bid isEqualToString:@"com.apple.springboard"];
        LoadPrefs();
        Log(@"Orbit %s in %@ | iOS %@ | %@ | scheme %@ | jbroot %@", ORBIT_VERSION, bid, UIDevice.currentDevice.systemVersion, DeviceModel(), gScheme, JBRoot());
        Log(@"%lu prefs loaded, mirror %@, dylib %@", (unsigned long)gPrefs.count, MirrorPath(), gDylibPath);
        Log(@"hideVoicemailTab=%d hideThirdPartyCalls=%d", B(@"hideVoicemailTab"), B(@"hideThirdPartyCalls"));
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, PrefsChanged,
                                        CFSTR("com.stefanncm.orbit/prefs.changed"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);

        if (gIsSpringBoard) gSoundScreenshot = YES;
        if (gIsSpringBoard) {
            // Crash guard: if SpringBoard died 3 times in a row within 40s of starting, stop hooking.
            int crashes = ReadCrashCount();
            if (crashes >= 3) {
                Log(@"DISABLED: SpringBoard crashed %d times in a row. Change any Orbit setting and respring to re-enable.", crashes);
                WriteReport();
                return;
            }
            WriteCrashCount(crashes + 1);
            CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, RespringRequested,
                                            CFSTR("com.stefanncm.orbit/respring"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(40 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ WriteCrashCount(0); });
            InitSpringBoard();
            InitSpringBoardSection();
            InitAppSwitcher();
            InitControlCenter();
            InitCallConfirm();
            if (B(@"replaceDictationKey")) InitKeyboard();
            if (B(@"hideZetsuMenu")) InitHideZetsuMenu();
        }
        else {
            if ([bid isEqualToString:@"com.apple.mobilephone"]) InitPhone();
            if ([bid isEqualToString:@"com.apple.camera"] && B(@"disableCameraShutter")) { gSoundCamera = YES; HookShutterSound(); }
            else if (B(@"disableCameraShutter") && ![bid isEqualToString:@"com.apple.ScreenshotServicesService"]) InitThirdPartyShutter();
            if ([bid isEqualToString:@"com.apple.ScreenshotServicesService"]) gSoundScreenshot = YES;
            if ([bid isEqualToString:@"com.apple.ScreenshotServicesService"])
            { HookScreenshotSound(@[@"Screenshot"]); HookShutterSound(); }
            if (B(@"replaceDictationKey")) InitKeyboard();
            InitCallConfirm();
            if ([bid isEqualToString:@"com.apple.AppStore"]) InitAppStore();
            if ([bid isEqualToString:@"com.apple.mobilesafari"]) InitSafari();
            if ([bid isEqualToString:@"com.apple.Preferences"]) InitSettingsGroups();
            if (![bid isEqualToString:@"com.apple.mobilephone"]) return; // other apps: keyboard, calls, App Store, Safari
        }
        WriteReport();

    }
}
