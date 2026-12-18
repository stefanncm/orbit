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
#include <notify.h>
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

static void AudioPublishFront(id display);
static void (*orig_frontDisplayDidChange)(id, SEL, id);
static void new_frontDisplayDidChange(id self, SEL _cmd, id display) {
    orig_frontDisplayDidChange(self, _cmd, display);
    AudioPublishFront(display);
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
static void new_FloatingDock_layout(UIView *self, SEL _cmd) {
    orig_FloatingDock_layout(self, _cmd);
    NSInteger style = [gPrefs[@"dockStyle"] integerValue];
    if (style == 4) { Hide(self); if (self.userInteractionEnabled) self.userInteractionEnabled = NO; return; }
    if (!self.userInteractionEnabled) self.userInteractionEnabled = YES;
    if (self.alpha == 0) self.alpha = 1;
    FloatingDockStyle(self, style, 0);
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

static void SetDismissImage(UIView *root) {
    UIImage *img = [UIImage systemImageNamed:@"keyboard.chevron.compact.down"];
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
        UIImage *img = [UIImage systemImageNamed:@"keyboard.chevron.compact.down"];
        [(UIButton *)v setImage:img forState:UIControlStateNormal];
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

// Use Rounded Modules: 1x1 tiles -> circles, tall/wide tiles -> capsules, big squares -> rounded squares.
static const CGFloat kLargeModuleRadius = 36; // corners of a 2x2 tile (half a 1x1 tile)
static BOOL IsNarrow(CGSize sz) {        // sliders, Focus and other 1-wide modules (also expanded sliders)
    CGFloat mn = MIN(sz.width, sz.height), mx = MAX(sz.width, sz.height);
    return mn <= 160 && mx / mn > 1.6;
}
static CGFloat ModuleRadius(CGSize sz) {
    CGFloat mn = MIN(sz.width, sz.height);
    if (mn <= 110 || IsNarrow(sz)) return mn / 2;       // 1x1 circle, 1x2 / 2x1 capsule, expanded slider capsule
    return kLargeModuleRadius;                          // 2x2 tiles and expanded modules: rounded rectangle
}
// Control Center animates corners while a module expands and can leave that animation attached,
// so the screen keeps the animation's last value. Drop leftover corner animations.
static void DropCornerAnimations(CALayer *layer) {
    for (NSString *key in [layer.animationKeys copy])
        if ([key.lowercaseString containsString:@"corner"]) [layer removeAnimationForKey:key];
}
static void ApplyRadius(UIView *v, CGFloat r) {
    DropCornerAnimations(v.layer);
    if (v.layer.cornerRadius != r) v.layer.cornerRadius = r;
    if (v.layer.cornerCurve != kCACornerCurveCircular) v.layer.cornerCurve = kCACornerCurveCircular;
    for (NSString *k in @[@"setContinuousSliderCornerRadius:", @"setContinuousCornerRadius:", @"_setContinuousCornerRadius:", @"setGlyphCornerRadius:"]) {
        SEL sel = NSSelectorFromString(k);
        if ([v respondsToSelector:sel]) ((void (*)(id, SEL, CGFloat))objc_msgSend)(v, sel, r);
    }
}
// What a module is made of. On iOS 16 the glyph, label and CAPackage views are often as big as the tile,
// so rounding + clipping them cut icons and text. Only the backgrounds (materials, fills, highlights) get
// clipped; glyphs and text are never touched; plain containers only get a corner radius.
static BOOL ClassNameHas(UIView *v, NSArray<NSString *> *parts) {
    for (Class c = v.class; c && c != UIView.class; c = class_getSuperclass(c)) {
        NSString *n = NSStringFromClass(c);
        for (NSString *p in parts) if ([n rangeOfString:p options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    }
    return NO;
}
static BOOL IsGlyphLike(UIView *v) {
    if (!gBefore17) return NO; // iOS 17: Orbit17 rounded everything module-sized
    if ([v isKindOfClass:UILabel.class] || [v isKindOfClass:UIImageView.class]) return YES;
    return ClassNameHas(v, @[@"Glyph", @"PackageView", @"Label", @"Icon", @"Image", @"Title", @"Text"]);
}
static BOOL IsBackgroundLike(UIView *v) {
    if (!gBefore17) return YES;
    if ([v isKindOfClass:UIVisualEffectView.class]) return YES;
    return ClassNameHas(v, @[@"Material", @"Background", @"Backdrop", @"Platter", @"Highlight", @"Fill", @"Track", @"Slider"]);
}
// iOS 16 sliders hand their corner radius to the value fill too, so with a capsule radius the fill became a
// circle / got a rounded top. The fill must be flat and only cut by the slider's own capsule:
// flatten every layer as wide as the slider but shorter than it, and clip the slider.
static void FlattenFillLayers(CALayer *layer, CGSize slider, int depth) {
    if (depth > 5) return;
    for (CALayer *l in [layer.sublayers copy]) {
        if ([l.delegate isKindOfClass:UIView.class] && IsGlyphLike((UIView *)l.delegate)) continue;
        CGSize s2 = l.bounds.size;
        if (s2.width >= slider.width - 8 && s2.height < slider.height - 8 && s2.height > 0) {
            DropCornerAnimations(l);
            if (l.cornerRadius != 0) l.cornerRadius = 0;
        } else if (s2.height >= slider.height - 8 && s2.width < slider.width - 8 && s2.width > 0 && slider.width > slider.height) {
            // horizontal slider: fill grows sideways
            DropCornerAnimations(l);
            if (l.cornerRadius != 0) l.cornerRadius = 0;
        }
        FlattenFillLayers(l, slider, depth + 1);
    }
}
static void FixSliderFill(UIView *slider) {
    if (!gBefore17) return; // iOS 16 slider fill fix
    static BOOL busy; // ApplyRadius calls the slider's radius setters, which are hooked and come back here
    if (busy) return;
    CGSize sz = slider.bounds.size;
    if (sz.width < 20 || sz.height < 20) return;
    busy = YES;
    ApplyRadius(slider, ModuleRadius(sz));
    if (!slider.clipsToBounds) slider.clipsToBounds = YES;
    FlattenFillLayers(slider.layer, sz, 0);
    busy = NO;
}
static BOOL IsSliderView(UIView *v) { return gBefore17 && ClassNameHas(v, @[@"Slider"]) && !IsGlyphLike(v); }
static void FixSlidersIn(UIView *v, int depth) {
    if (!gBefore17) return;
    if (depth > 6) return;
    for (UIView *sv in v.subviews) {
        if (IsSliderView(sv)) FixSliderFill(sv);
        else FixSlidersIn(sv, depth + 1);
    }
}
static void RoundLayerOfModule(UIView *sv) {
    if (IsGlyphLike(sv)) return;
    ApplyRadius(sv, ModuleRadius(sv.bounds.size));
    if (IsBackgroundLike(sv) && !sv.clipsToBounds && ![sv isKindOfClass:UIVisualEffectView.class]) sv.clipsToBounds = YES;
}
// Round every background layer that is (nearly) as big as the module, each by its own size, so expanded sliders match.
static void RoundInnerLayers(UIView *v, CGSize size, int depth) {
    if (depth > 5) return;
    for (UIView *sv in v.subviews) {
        if (IsGlyphLike(sv)) continue;
        CGSize s2 = sv.bounds.size;
        if (s2.width >= size.width - 16 && s2.height >= size.height - 16 && s2.width > 20 && s2.height > 20) RoundLayerOfModule(sv);
        RoundInnerLayers(sv, size, depth + 1);
    }
}
static void RoundModuleView(UIView *v) {
    CGSize sz = v.bounds.size;
    if (sz.width < 20 || sz.height < 20) return; // rounded in every state, expanded (long press) included
    ApplyRadius(v, ModuleRadius(sz));
    if (!v.clipsToBounds) v.clipsToBounds = YES;
    RoundInnerLayers(v, sz, 0);
}
static void (*orig_ccContainer_layout)(UIView *, SEL);
// Sliders reset their own corner radius after the expand animation: force our value in their setters.
static void ForceRadiusSetter(const char *clsName, NSString *selName) {
    Class c = objc_getClass(clsName);
    SEL sel = NSSelectorFromString(selName);
    if (!c || !class_getInstanceMethod(c, sel)) return;
    IMP *slot = calloc(1, sizeof(IMP));
    IMP imp = imp_implementationWithBlock(^(UIView *self, CGFloat r) {
        if (B(@"useRoundedCCModules") && [self isKindOfClass:UIView.class] && self.bounds.size.width > 20 && self.bounds.size.height > 20)
            r = ModuleRadius(self.bounds.size);
        ((void (*)(id, SEL, CGFloat))*slot)(self, sel, r);
        if (B(@"useRoundedCCModules") && [self isKindOfClass:UIView.class] && IsSliderView(self)) FixSliderFill(self);
    });
    MSHookMessageEx(c, sel, imp, slot);
    Log(@"hooked -[%s %@] (forced radius)", clsName, selName);
}
static void HookSliderLayout(const char *clsName) {
    Class c = objc_getClass(clsName);
    if (!c || !class_getInstanceMethod(c, @selector(layoutSubviews))) return;
    SEL sel = @selector(layoutSubviews);
    IMP *slot = calloc(1, sizeof(IMP));
    IMP imp = imp_implementationWithBlock(^(UIView *self) {
        ((void (*)(id, SEL))*slot)(self, sel);
        if (B(@"useRoundedCCModules")) FixSliderFill(self);
    });
    MSHookMessageEx(c, sel, imp, slot);
    Log(@"hooked -[%s layoutSubviews] (slider fill)", clsName);
}
static void HookSliderRadiusSetters(void) {
    if (gBefore17) for (NSString *cls in @[@"CCUIContinuousSliderView", @"CCUISteppedSliderView"]) HookSliderLayout(cls.UTF8String);
    for (NSString *cls in @[@"CCUIContinuousSliderView", @"CCUISteppedSliderView", @"_CCUIBaseSliderContentView", @"CCUIContentModuleContentContainerView", @"CCUIButtonModuleView"])
        for (NSString *sel in @[@"setContinuousSliderCornerRadius:", @"setContinuousCornerRadius:", @"_setContinuousCornerRadius:"])
            ForceRadiusSetter(cls.UTF8String, sel);
}

// ControlCenter18 (another tweak) draws its own Volume slider (C18VolumeView), often shaped by a mask outline.
static void CapsuleMasks(UIView *v, int depth) {
    if (depth > 4) return;
    CGSize sz = v.bounds.size;
    if (sz.width > 20 && sz.height > 20) {
        CGFloat r = ModuleRadius(sz);
        ApplyRadius(v, r);
        CALayer *mask = v.layer.mask;
        if ([mask isKindOfClass:CAShapeLayer.class]) {
            CGRect b = mask.bounds.size.width > 0 ? mask.bounds : v.bounds;
            ((CAShapeLayer *)mask).path = [UIBezierPath bezierPathWithRoundedRect:b cornerRadius:ModuleRadius(b.size)].CGPath;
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

// The expanded Volume (iOS 16/17) is drawn by MediaControls (MRU...), not by ControlCenterUIKit sliders.
static void HookMediaVolumeLayout(const char *clsName) {
    Class c = objc_getClass(clsName);
    if (!c) return;
    SEL sel = @selector(layoutSubviews);
    IMP *slot = calloc(1, sizeof(IMP));
    IMP imp = imp_implementationWithBlock(^(UIView *self) {
        ((void (*)(id, SEL))*slot)(self, sel);
        if (!B(@"useRoundedCCModules")) return;
        CGSize sz = self.bounds.size;
        if (MIN(sz.width, sz.height) < 40) return;           // leave small inline sliders (lock screen, Now Playing) alone
        CapsuleMasks(self, 0);
        if (IsSliderView(self)) FixSliderFill(self); else FixSlidersIn(self, 0);
        __weak UIView *weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            UIView *v = weakSelf;
            if (v && B(@"useRoundedCCModules")) { CapsuleMasks(v, 0); if (IsSliderView(v)) FixSliderFill(v); else FixSlidersIn(v, 0); }
        });
    });
    MSHookMessageEx(c, sel, imp, slot);
    Log(@"hooked -[%s layoutSubviews] (media volume)", clsName);
}
static void HookMediaVolume(void) {
    for (NSString *cls in @[@"MRUContinuousSliderView", @"MediaControlsVolumeSlider", @"MediaControlsMasterVolumeSlider",
                            @"MRUVolumeView", @"MRUVolumeBackgroundView", @"MediaControlsVolumeContainerView"])
        HookMediaVolumeLayout(cls.UTF8String);
    for (NSString *cls in @[@"MRUContinuousSliderView", @"MediaControlsVolumeSlider", @"MRUVolumeView"])
        for (NSString *sel in @[@"setContinuousSliderCornerRadius:", @"setContinuousCornerRadius:", @"_setContinuousCornerRadius:", @"setCornerRadius:"])
            ForceRadiusSetter(cls.UTF8String, sel);
}

// The expanded platter is drawn next to the module content (same size), not inside it: round those too.
static void RoundModuleSiblings(UIView *content) {
    UIView *parent = content.superview;
    if (!parent) return;
    CGSize sz = content.bounds.size;
    CGFloat r = ModuleRadius(sz);
    for (UIView *sib in parent.subviews) {
        if (sib == content) continue;
        CGSize s2 = sib.bounds.size;
        if (fabs(s2.width - sz.width) < 16 && fabs(s2.height - sz.height) < 16 && s2.width > 20 && s2.height > 20 && !IsGlyphLike(sib)) {
            if (gBefore17) RoundLayerOfModule(sib);
            else { ApplyRadius(sib, r); if (!sib.clipsToBounds && ![sib isKindOfClass:UIVisualEffectView.class]) sib.clipsToBounds = YES; }
            RoundInnerLayers(sib, s2, 0);
        }
    }
    CGSize ps = parent.bounds.size;
    if (fabs(ps.width - sz.width) < 16 && fabs(ps.height - sz.height) < 16) ApplyRadius(parent, r);
}
static void new_ccContainer_layout(UIView *self, SEL _cmd) {
    orig_ccContainer_layout(self, _cmd);
    if (!B(@"useRoundedCCModules")) return;
    RoundModuleView(self);
    RoundModuleSiblings(self);
    FixSlidersIn(self, 0);
    __weak UIView *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIView *v = weakSelf;
        if (v && B(@"useRoundedCCModules")) { RoundModuleView(v); RoundModuleSiblings(v); FixSlidersIn(v, 0); }
    });
}
static void (*orig_ccModuleContainer_layout)(UIView *, SEL);
static void new_ccModuleContainer_layout(UIView *self, SEL _cmd) {
    orig_ccModuleContainer_layout(self, _cmd);
    if (!B(@"useRoundedCCModules")) return;
    // round the module's own background layers (same size as this container)
    CGSize sz = self.bounds.size;
    if (sz.width < 20 || sz.height < 20) return;
    for (UIView *sv in self.subviews) {
        CGSize s2 = sv.bounds.size;
        if (fabs(s2.width - sz.width) < 16 && fabs(s2.height - sz.height) < 16 && !IsGlyphLike(sv)) ApplyRadius(sv, ModuleRadius(s2));
    }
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
    static BOOL statusDone, labelDone, containerDone, wifiDone, btDone, sliderDone;
    if (!sliderDone && objc_getClass("CCUIContinuousSliderView")) { HookSliderRadiusSetters(); sliderDone = YES; }
    static BOOL mediaDone;
    if (!mediaDone && objc_getClass("MRUContinuousSliderView")) { HookMediaVolume(); mediaDone = YES; }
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
    if (!containerDone && objc_getClass("CCUIContentModuleContentContainerView")) {
        Hook("CCUIContentModuleContentContainerView", @selector(layoutSubviews), (IMP)new_ccContainer_layout, (IMP *)&orig_ccContainer_layout);
        if (objc_getClass("CCUIContentModuleContainerView"))
            Hook("CCUIContentModuleContainerView", @selector(layoutSubviews), (IMP)new_ccModuleContainer_layout, (IMP *)&orig_ccModuleContainer_layout);
        containerDone = YES;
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
        [UIView performWithoutAnimation:^{ [tv reloadData]; }];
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

#pragma mark - Miscellaneous: WhatsApp tabs and floating buttons

// WhatsApp prefixes its texts with invisible direction marks (U+200E etc.): strip them before comparing.
static NSString *WAClean(NSString *t) {
    if (![t isKindOfClass:NSString.class]) return @"";
    static NSCharacterSet *marks;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableCharacterSet *m = [NSMutableCharacterSet whitespaceAndNewlineCharacterSet];
        [m addCharactersInString:@"\u200E\u200F\u202A\u202B\u202C\u202D\u202E\u2066\u2067\u2068\u2069\uFEFF"];
        marks = m;
    });
    return [[t componentsSeparatedByCharactersInSet:marks] componentsJoinedByString:@""];
}
static BOOL WAContains(NSString *hay, NSString *needle) {
    return [WAClean(hay) rangeOfString:needle options:NSCaseInsensitiveSearch].location != NSNotFound;
}
static BOOL WATabMatches(UIViewController *vc, NSArray<NSString *> *titles, NSString *classHint) {
    NSString *t = vc.tabBarItem.title ?: vc.title;
    UIViewController *top = [vc isKindOfClass:UINavigationController.class] ? ((UINavigationController *)vc).viewControllers.firstObject : nil;
    NSString *cls = [NSString stringWithFormat:@"%@ %@", NSStringFromClass(vc.class), top ? NSStringFromClass(top.class) : @""];
    for (NSString *x in titles) if (WAContains(t, x) || WAContains(vc.tabBarItem.accessibilityIdentifier, x)) return YES;
    return classHint && [cls rangeOfString:classHint options:NSCaseInsensitiveSearch].location != NSNotFound;
}
static NSArray *WAFilterTabs(NSArray *vcs) {
    NSMutableArray *keep = [NSMutableArray array];
    for (UIViewController *vc in vcs) {
        if (B(@"hideWAUpdatesTab") && WATabMatches(vc, @[@"Updates", @"Status"], @"Status")) continue;
        if (B(@"hideWACommunitiesTab") && WATabMatches(vc, @[@"Communities"], @"Communit")) continue;
        [keep addObject:vc];
    }
    return keep.count ? keep : vcs;   // never leave WhatsApp without tabs
}
// Tab order chosen in Orbit -> WhatsApp -> Tab Order (waTabOrder: chats, updates, communities, calls, you)
static NSString *WATabKeyFor(NSString *title, NSString *ident, NSString *label, NSString *cls) {
    NSString *all = [NSString stringWithFormat:@"%@ %@ %@ %@", WAClean(title), WAClean(ident), WAClean(label), cls ?: @""];
    if ([all rangeOfString:@"Communit" options:NSCaseInsensitiveSearch].location != NSNotFound) return @"communities";
    if ([all rangeOfString:@"Updates" options:NSCaseInsensitiveSearch].location != NSNotFound
     || [all rangeOfString:@"Status" options:NSCaseInsensitiveSearch].location != NSNotFound) return @"updates";
    if ([all rangeOfString:@"Calls" options:NSCaseInsensitiveSearch].location != NSNotFound) return @"calls";
    if ([all rangeOfString:@"Chats" options:NSCaseInsensitiveSearch].location != NSNotFound) return @"chats";
    if ([all rangeOfString:@"Settings" options:NSCaseInsensitiveSearch].location != NSNotFound
     || [WAClean(title) caseInsensitiveCompare:@"You"] == NSOrderedSame) return @"you";
    return nil;
}
static NSArray *WAOrdered(NSArray *objs, NSString *(^keyOf)(id)) {
    NSArray *order = gPrefs[@"waTabOrder"];
    if (![order isKindOfClass:NSArray.class] || !order.count || objs.count < 2) return objs;
    NSMutableArray *withIdx = [NSMutableArray array];
    [objs enumerateObjectsUsingBlock:^(id o, NSUInteger i, BOOL *stop) {
        NSString *k = keyOf(o);
        NSUInteger pos = k ? [order indexOfObject:k] : NSNotFound;
        [withIdx addObject:@[@(pos == NSNotFound ? 1000 + i : pos), @(i), o]];
    }];
    [withIdx sortUsingComparator:^NSComparisonResult(NSArray *a, NSArray *b) {
        NSComparisonResult r = [a[0] compare:b[0]];
        return r != NSOrderedSame ? r : [a[1] compare:b[1]];
    }];
    NSMutableArray *out = [NSMutableArray array];
    for (NSArray *e in withIdx) [out addObject:e[2]];
    return out;
}
static NSArray *WAOrderVCs(NSArray *vcs) {
    return WAOrdered(vcs, ^NSString *(UIViewController *vc) {
        UIViewController *top = [vc isKindOfClass:UINavigationController.class] ? ((UINavigationController *)vc).viewControllers.firstObject : nil;
        NSString *cls = [NSString stringWithFormat:@"%@ %@", NSStringFromClass(vc.class), top ? NSStringFromClass(top.class) : @""];
        return WATabKeyFor(vc.tabBarItem.title ?: vc.title, vc.tabBarItem.accessibilityIdentifier, vc.tabBarItem.accessibilityLabel, cls);
    });
}
static NSArray *WAOrderItems(NSArray *items) {
    return WAOrdered(items, ^NSString *(UITabBarItem *it) {
        return WATabKeyFor(it.title, it.accessibilityIdentifier, it.accessibilityLabel, nil);
    });
}
static void (*orig_waSetVCs)(UITabBarController *, SEL, NSArray *, BOOL);
static void new_waSetVCs(UITabBarController *self, SEL _cmd, NSArray *vcs, BOOL animated) {
    orig_waSetVCs(self, _cmd, WAOrderVCs(WAFilterTabs(vcs)), animated);
}
static void (*orig_waSetVCs1)(UITabBarController *, SEL, NSArray *);
static void new_waSetVCs1(UITabBarController *self, SEL _cmd, NSArray *vcs) {
    orig_waSetVCs1(self, _cmd, WAOrderVCs(WAFilterTabs(vcs)));
}

// Floating AI buttons: WAAIFloatingActionButton.FloatingActionButtonView (both buttons use this class).
// "Muse" (AI character) has a MuseFABAvatarFramesView inside / label "Meet Muse..."; the purple one is "Meta AI".
static BOOL WAHasSubviewClass(UIView *v, NSString *part, int depth) {
    if (depth > 3) return NO;
    for (UIView *sv in v.subviews) {
        if ([NSStringFromClass(sv.class) containsString:part]) return YES;
        if (WAHasSubviewClass(sv, part, depth + 1)) return YES;
    }
    return NO;
}
static BOOL WAIsMuse(UIView *v) {
    NSString *label = v.accessibilityLabel ?: @"";
    return WAHasSubviewClass(v, @"Muse", 0) || [label rangeOfString:@"Muse" options:NSCaseInsensitiveSearch].location != NSNotFound;
}
static BOOL WAShouldHideFAB(UIView *v) {
    if (WAIsMuse(v)) return B(@"hideWAAIButton");
    NSString *d = [NSString stringWithFormat:@"%@ %@", v.accessibilityLabel ?: @"", v.accessibilityIdentifier ?: @""];
    BOOL meta = [d rangeOfString:@"Meta AI" options:NSCaseInsensitiveSearch].location != NSNotFound
             || [d rangeOfString:@"MetaAI" options:NSCaseInsensitiveSearch].location != NSNotFound;
    return meta && B(@"hideWAMetaAI");
}
static void WAHide(UIView *v) {
    if (!v.hidden) v.hidden = YES;
    if (v.alpha != 0) v.alpha = 0;
    if (v.userInteractionEnabled) v.userInteractionEnabled = NO;
}
static void HookWAFABClass(Class c) {
    // layoutSubviews and didMoveToWindow: re-check every time (the names are set after the view appears)
    for (NSString *selName in @[@"layoutSubviews", @"didMoveToWindow"]) {
        SEL sel = NSSelectorFromString(selName);
        IMP *slot = calloc(1, sizeof(IMP));
        IMP imp = imp_implementationWithBlock(^(UIView *self) {
            ((void (*)(id, SEL))*slot)(self, sel);
            if (WAShouldHideFAB(self)) WAHide(self);
        });
        MSHookMessageEx(c, sel, imp, slot);
    }
    // WhatsApp animates these buttons in and out: keep hidden ones hidden
    SEL setHidden = @selector(setHidden:);
    IMP *hslot = calloc(1, sizeof(IMP));
    IMP himp = imp_implementationWithBlock(^(UIView *self, BOOL h) {
        ((void (*)(id, SEL, BOOL))*hslot)(self, setHidden, (h || WAShouldHideFAB(self)));
    });
    MSHookMessageEx(c, setHidden, himp, hslot);
    SEL setAlpha = @selector(setAlpha:);
    IMP *aslot = calloc(1, sizeof(IMP));
    IMP aimp = imp_implementationWithBlock(^(UIView *self, CGFloat al) {
        ((void (*)(id, SEL, CGFloat))*aslot)(self, setAlpha, WAShouldHideFAB(self) ? 0 : al);
    });
    MSHookMessageEx(c, setAlpha, aimp, aslot);
    Log(@"hooked %@ (WhatsApp AI buttons)", NSStringFromClass(c));
}
static void TryHookWA(void) {
    static BOOL fabDone;
    if (!fabDone) {
        Class c = objc_getClass("WAAIFloatingActionButton.FloatingActionButtonView");
        if (c) { HookWAFABClass(c); fabDone = YES; }
    }
}
static void WAImageAdded(const struct mach_header *mh, intptr_t slide) {
    Dl_info info;
    if (!dladdr(mh, &info) || !info.dli_fname || !strstr(info.dli_fname, "WhatsApp")) return;
    dispatch_async(dispatch_get_main_queue(), ^{ TryHookWA(); });
}

// Tab bar fallback: drop the Updates / Communities buttons from the tab bar itself
static NSArray *WAFilterTabItems(NSArray *items) {
    NSMutableArray *keep = [NSMutableArray array];
    for (UITabBarItem *it in items) {
        BOOL updates = WAContains(it.title, @"Updates") || WAContains(it.accessibilityIdentifier, @"Updates") || WAContains(it.accessibilityLabel, @"Updates");
        BOOL comm = WAContains(it.title, @"Communities") || WAContains(it.accessibilityIdentifier, @"Communit") || WAContains(it.accessibilityLabel, @"Communities");
        if ((updates && B(@"hideWAUpdatesTab")) || (comm && B(@"hideWACommunitiesTab"))) continue;
        [keep addObject:it];
    }
    return keep.count ? keep : items;
}
static void (*orig_waTabBarSetItems)(UITabBar *, SEL, NSArray *, BOOL);
static void new_waTabBarSetItems(UITabBar *self, SEL _cmd, NSArray *items, BOOL animated) {
    orig_waTabBarSetItems(self, _cmd, WAOrderItems(WAFilterTabItems(items)), animated);
}

// "Find WhatsApp Buttons": list button-sized views on the right side of the screen
static void WACollect(UIView *v, NSMutableArray *out, CGFloat W) {
    for (UIView *sv in v.subviews) {
        if (sv.hidden || sv.alpha < 0.05) continue;
        CGRect r = [sv convertRect:sv.bounds toView:nil];
        CGSize sz = r.size;
        if (sz.width >= 30 && sz.height >= 30 && sz.width <= 120 && sz.height <= 120 && r.origin.x > W * 0.55)
            [out addObject:[NSString stringWithFormat:@"%@ %@ | %@ | %@", NSStringFromClass(sv.class), NSStringFromCGRect(r),
                            sv.accessibilityLabel ?: @"-", sv.accessibilityIdentifier ?: @"-"]];
        if (out.count < 60) WACollect(sv, out, W);
    }
}
static void WAShowButtonList(void) {
    UIViewController *top = TopViewController();
    UIWindow *win = top.view.window;
    if (!win) return;
    NSMutableArray *rows = [NSMutableArray array];
    WACollect(win, rows, win.bounds.size.width);
    UIViewController *root = win.rootViewController;
    NSMutableArray *tabs = [NSMutableArray array];
    if ([root isKindOfClass:UITabBarController.class])
        for (UIViewController *vc in ((UITabBarController *)root).viewControllers)
            [tabs addObject:[NSString stringWithFormat:@"%@ (%@)", vc.tabBarItem.title ?: @"-", NSStringFromClass(vc.class)]];
    // tab bar items (wherever the tab bar is)
    NSMutableArray *bars = [NSMutableArray array];
    NSMutableArray *stack = [NSMutableArray arrayWithObject:win];
    while (stack.count && bars.count < 2) {
        UIView *v = stack.lastObject; [stack removeLastObject];
        if ([v isKindOfClass:UITabBar.class]) { [bars addObject:v]; continue; }
        [stack addObjectsFromArray:v.subviews];
    }
    for (UITabBar *bar in bars)
        for (UITabBarItem *it in bar.items)
            [tabs addObject:[NSString stringWithFormat:@"item '%@' id=%@", WAClean(it.title), it.accessibilityIdentifier ?: @"-"]];
    NSString *msg = [NSString stringWithFormat:@"root %@\ntabs: %@\n\n%@", NSStringFromClass(root.class),
                     [tabs componentsJoinedByString:@", "], [rows componentsJoinedByString:@"\n"]];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Orbit: WhatsApp buttons" message:msg preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"Copy" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { UIPasteboard.generalPasteboard.string = msg; }]];
    [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
    [top presentViewController:a animated:YES completion:nil];
}

static void InitWhatsApp(void) {
    if (!IsWhatsApp()) return;
    if (B(@"hideWAUpdatesTab") || B(@"hideWACommunitiesTab")) {
        Hook("UITabBarController", @selector(setViewControllers:animated:), (IMP)new_waSetVCs, (IMP *)&orig_waSetVCs);
        Hook("UITabBarController", @selector(setViewControllers:), (IMP)new_waSetVCs1, (IMP *)&orig_waSetVCs1);
        Hook("UITabBar", @selector(setItems:animated:), (IMP)new_waTabBarSetItems, (IMP *)&orig_waTabBarSetItems);
    }
    if (B(@"hideWAMetaAI") || B(@"hideWAAIButton")) {
        TryHookWA();
        _dyld_register_func_for_add_image(WAImageAdded);
    }
    if (B(@"findWAButtons"))
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ WAShowButtonList(); });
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


#pragma mark - Audio: keep music playing

// Apps listed here may still pause the music (players, video apps, messengers). Orbit -> Audio -> Players.
static NSArray<NSString *> *OrbDefaultAudioPlayers(void) {
    return @[@"com.apple.Music", @"com.apple.podcasts", @"com.apple.mobilephone", @"com.apple.facetime", @"com.apple.MobileSMS", @"com.apple.VoiceMemos", @"com.apple.tv", @"com.apple.mobilesafari", @"com.apple.iBooks",
             @"com.google.ios.youtube", @"com.google.ios.youtubemusic", @"com.google.ios.youtubekids",
             @"com.spotify.client", @"com.soundcloud.TouchApp", @"com.aspiro.TIDAL", @"com.deezer.Deezer",
             @"com.amazon.mp3.AppStore", @"com.audible.iphone", @"com.shazam.Shazam",
             @"com.netflix.Netflix", @"com.amazon.aiv.AIVApp", @"com.disney.disneyplus", @"com.wbd.stream", @"com.hbo.hbonow",
             @"tv.twitch", @"org.videolan.vlc-ios", @"com.firecore.infuse", @"com.plexapp.plex", @"com.google.chrome.ios",
             @"com.zhiliaoapp.musically", @"com.burbn.instagram", @"com.facebook.Facebook", @"com.atebits.Tweetie2",
             @"net.whatsapp.WhatsApp", @"ph.telegra.Telegraph", @"com.facebook.Messenger", @"com.hammerandchisel.discord",
             @"com.skype.skype", @"us.zoom.videomeetings", @"com.microsoft.skype.teams"];
}
static NSString *gAudioBid;
// Audio log: games are sandboxed, so each app writes its own in its tmp folder (Filza: the app's data container -> tmp/Orbit-Audio.txt)
// Orbit -> Audio -> Debug Logging: off by default (no log files written)
static BOOL AudioDebug(void) { return B(@"audioDebug"); }
#define ADLog(...) do { if (AudioDebug()) { Log(__VA_ARGS__); WriteReport(); } } while (0)
static void ALog(NSString *fmt, ...) {
    if (!AudioDebug()) return;
    va_list ap; va_start(ap, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    Log(@"%@", line);
    static dispatch_queue_t q; static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("orbit.audiolog", DISPATCH_QUEUE_SERIAL); });
    NSString *stamp = [NSDateFormatter localizedStringFromDate:NSDate.date dateStyle:NSDateFormatterNoStyle timeStyle:NSDateFormatterMediumStyle];
    dispatch_async(q, ^{
        NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"Orbit-Audio.txt"];
        NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:path];
        if (!h) { [NSData.data writeToFile:path atomically:NO]; h = [NSFileHandle fileHandleForWritingAtPath:path]; }
        if (h.seekToEndOfFile > 200000) { [h truncateFileAtOffset:0]; }
        [h writeData:[[NSString stringWithFormat:@"%@ %@\n", stamp, line] dataUsingEncoding:NSUTF8StringEncoding]];
        [h closeFile];
    });
}
static BOOL AudioIsPlayerApp(void) {
    id list = gPrefs[@"audioPlayers"];
    NSArray *players = [list isKindOfClass:NSArray.class] ? list : OrbDefaultAudioPlayers();
    return gAudioBid && [players containsObject:gAudioBid];
}
// WebKit (web ads): videos in web views are played by WebKit's own processes (com.apple.WebKit.GPU /
// WebContent), not by the app. SpringBoard publishes whether the app on screen wants its audio mixed
// (0 = leave alone, 1 = a player app, 2 = mix) and WebKit's processes follow it.
#define ORB_WEBMIX_NOTIFY "com.stefanncm.orbit.webmix"
static BOOL gAudioWebKit;
static int gWebMixToken = -1;
static BOOL WebMixWanted(void) {
    if (gWebMixToken < 0 && notify_register_check(ORB_WEBMIX_NOTIFY, &gWebMixToken) != NOTIFY_STATUS_OK) { gWebMixToken = -1; return NO; }
    uint64_t v = 0; notify_get_state(gWebMixToken, &v);
    return v == 2;
}
static BOOL AudioActive(void) { return gAudioWebKit ? WebMixWanted() : (B(@"audioProtect") && !AudioIsPlayerApp()); }
// event: 0 Orbit loaded, 1 audio set up, 2 Orbit made it mix, 3 audio started
static NSString *gAudioExtKind;
static void AudioExtEvent(int event) {
    if (!gAudioWebKit || !gAudioExtKind) return;
    notify_post([NSString stringWithFormat:@"com.stefanncm.orbit.ext.%@.%d", gAudioExtKind, event].UTF8String);
}
// 0-100: how loud other apps are while the music plays (100 = normal, just mixed)
static float AudioOthersVolume(void) {
    if (!AudioActive()) return 100;
    id v = gPrefs[@"audioOthersVolume"];
    return [v respondsToSelector:@selector(floatValue)] ? MAX(0, MIN(100, [v floatValue])) : 100;
}

// Calls, voice chat and recording keep their normal behaviour.
static void AudioAdjust(NSString * __strong *cat, NSString *mode, NSUInteger *opts) {
    if (!AudioActive() || !*cat) return;
    if ([*cat isEqualToString:@"AVAudioSessionCategoryRecord"]) return;
    if ([mode isEqualToString:@"AVAudioSessionModeVoiceChat"] || [mode isEqualToString:@"AVAudioSessionModeVideoChat"]) return; // real calls
    NSString *before = *cat; NSUInteger beforeOpts = opts ? *opts : 0;
    if ([*cat isEqualToString:@"AVAudioSessionCategorySoloAmbient"]) *cat = @"AVAudioSessionCategoryAmbient";
    else if (opts && ![*cat isEqualToString:@"AVAudioSessionCategoryAmbient"]) *opts |= 1; // MixWithOthers (Playback, PlayAndRecord, MultiRoute and anything else)
    if (![before isEqualToString:*cat] || (opts && beforeOpts != *opts)) ALog(@"audio: %@ (opts %lu) -> %@ (opts %lu)", before, (unsigned long)beforeOpts, *cat, (unsigned long)(opts ? *opts : 0));
}
static void AudioFixSession(id s, NSString *why);
static id AudioSharedSession(void) { Class as = objc_getClass("AVAudioSession"); return as ? ((id (*)(id, SEL))objc_msgSend)(as, @selector(sharedInstance)) : nil; }
static void AudioLogSet(NSString *cat, NSString *mode, NSUInteger o) {
    AudioExtEvent(1);
    if (AudioActive()) ALog(@"audio: app sets %@%@%@ opts %lu", [cat stringByReplacingOccurrencesOfString:@"AVAudioSessionCategory" withString:@""],
                            mode ? @" / " : @"", mode ? [mode stringByReplacingOccurrencesOfString:@"AVAudioSessionMode" withString:@""] : @"", (unsigned long)o);
}
// setCategory:error: has no options, so Playback goes through the options variant
static BOOL (*orig_asSetCat)(id, SEL, NSString *, NSError **);
static BOOL (*orig_asSetCatOpts)(id, SEL, NSString *, NSUInteger, NSError **);
static BOOL new_asSetCat(id self, SEL _cmd, NSString *cat, NSError **err) {
    AudioLogSet(cat, nil, 0);
    if (AudioActive() && cat && ![cat isEqualToString:@"AVAudioSessionCategoryAmbient"] && ![cat isEqualToString:@"AVAudioSessionCategorySoloAmbient"] && ![cat isEqualToString:@"AVAudioSessionCategoryRecord"] && orig_asSetCatOpts) {
        NSUInteger o = 0; AudioAdjust(&cat, nil, &o);
        return orig_asSetCatOpts(self, @selector(setCategory:withOptions:error:), cat, o, err);
    }
    AudioAdjust(&cat, nil, NULL);
    return orig_asSetCat(self, _cmd, cat, err);
}
static BOOL new_asSetCatOpts(id self, SEL _cmd, NSString *cat, NSUInteger o, NSError **err) {
    AudioLogSet(cat, nil, o);
    AudioAdjust(&cat, nil, &o);
    return orig_asSetCatOpts(self, _cmd, cat, o, err);
}
static BOOL (*orig_asSetCatMode)(id, SEL, NSString *, NSString *, NSUInteger, NSError **);
static BOOL new_asSetCatMode(id self, SEL _cmd, NSString *cat, NSString *mode, NSUInteger o, NSError **err) {
    AudioLogSet(cat, mode, o);
    AudioAdjust(&cat, mode, &o);
    return orig_asSetCatMode(self, _cmd, cat, mode, o, err);
}
static BOOL (*orig_asSetCatPolicy)(id, SEL, NSString *, NSString *, NSUInteger, NSUInteger, NSError **);
static BOOL new_asSetCatPolicy(id self, SEL _cmd, NSString *cat, NSString *mode, NSUInteger policy, NSUInteger o, NSError **err) {
    AudioLogSet(cat, mode, o);
    AudioAdjust(&cat, mode, &o);
    return orig_asSetCatPolicy(self, _cmd, cat, mode, policy, o, err);
}

// --- Volume of other apps while the music plays (Orbit -> Audio -> slider, 0-100 %) ---
// Applied only while another app (the music) is playing; back to full volume when it stops.
static volatile float gAudioGain = 1.0f;
// Low-level audio (games, Unity, FMOD): wrap the render callback and scale what it produces.
typedef struct { AURenderCallback proc; void *refCon; AudioUnit unit; AudioUnitScope scope; AudioUnitElement el; AudioStreamBasicDescription fmt; int fmtAge; } OrbRenderWrap;
// The sample format comes from the buffer itself (bytes per sample = bytes / frames / channels):
// asking the audio unit for its format gave the wrong answer in some games and turned their sound into noise.
// 1 = float samples, 2 = integer samples, 0 = can't tell yet (silence)
static int OrbSampleKind(const float *f, UInt32 count) {
    UInt32 n = count < 128 ? count : 128, nonzero = 0;
    for (UInt32 k = 0; k < n; k++) {
        float v = f[k];
        if (v == 0.0f) continue;
        nonzero++;
        if (!isfinite(v) || fabsf(v) > 8.0f || fabsf(v) < 1e-30f) return 2;   // ints read as floats: NaN, huge or tiny
    }
    return nonzero >= 4 ? 1 : 0;
}
static void OrbScale(OrbRenderWrap *w, AudioBufferList *io, UInt32 frames, float g, AudioUnitRenderActionFlags *flags) {
    for (UInt32 i = 0; i < io->mNumberBuffers; i++) {
        void *d = io->mBuffers[i].mData; UInt32 n = io->mBuffers[i].mDataByteSize;
        if (!d || !n) continue;
        if (g <= 0.0001f) { memset(d, 0, n); continue; }
        UInt32 ch = io->mBuffers[i].mNumberChannels ?: 1;
        if (!frames || n % (frames * ch)) continue;
        UInt32 bps = n / (frames * ch);
        if (bps == 2) { SInt16 *x = d; for (UInt32 k = 0; k < n / 2; k++) x[k] = (SInt16)(x[k] * g); }
        else if (bps == 4) {
            if (w->fmtAge != 1 && w->fmtAge != 2) w->fmtAge = OrbSampleKind(d, n / 4);   // decided once there is sound
            if (w->fmtAge == 0) continue;
            if (w->fmtAge == 1) { float *f = d; for (UInt32 k = 0; k < n / 4; k++) f[k] *= g; }
            else { SInt32 *x = d; for (UInt32 k = 0; k < n / 4; k++) x[k] = (SInt32)((double)x[k] * g); }
        }
        // other sizes (24-bit packed, 64-bit): left untouched
    }
    if (g <= 0.0001f && flags) *flags |= kAudioUnitRenderAction_OutputIsSilence;
}
static OSStatus OrbRender(void *refCon, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, UInt32 bus, UInt32 frames, AudioBufferList *io) {
    OrbRenderWrap *w = (OrbRenderWrap *)refCon;
    OSStatus r = w->proc(w->refCon, flags, ts, bus, frames, io);
    float g = gAudioGain;
    if (g < 0.999f && io) OrbScale(w, io, frames, g, flags);
    return r;
}
static OSStatus (*orig_AUSetProperty)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, const void *, UInt32);
static OSStatus new_AUSetProperty(AudioUnit unit, AudioUnitPropertyID pid, AudioUnitScope scope, AudioUnitElement el, const void *data, UInt32 size) {
    if (pid == kAudioUnitProperty_SetRenderCallback && data && size >= sizeof(AURenderCallbackStruct) && AudioActive()) {
        const AURenderCallbackStruct *cb = data;
        if (cb->inputProc && cb->inputProc != OrbRender) {
            OrbRenderWrap *w = calloc(1, sizeof(OrbRenderWrap)); // kept for the life of the unit
            w->proc = cb->inputProc; w->refCon = cb->inputProcRefCon;
            w->unit = unit; w->scope = scope; w->el = el;
            AURenderCallbackStruct wrapped = { OrbRender, w };
            return orig_AUSetProperty(unit, pid, scope, el, &wrapped, sizeof(wrapped));
        }
    }
    return orig_AUSetProperty(unit, pid, scope, el, data, size);
}
// AVPlayer (videos, most ads) and AVAudioPlayer: their volume becomes the app's own volume x the slider.
static NSHashTable *gAudioPlayers;
static const void *kOrbWantVolume = &kOrbWantVolume;
static void (*orig_avpSetVolume)(id, SEL, float);
static void (*orig_aapSetVolume)(id, SEL, float);
static void AudioSetScaled(id p) {
    NSNumber *want = objc_getAssociatedObject(p, kOrbWantVolume);
    if (!want) return;
    float v = want.floatValue * gAudioGain;
    if (orig_avpSetVolume && [p isKindOfClass:objc_getClass("AVPlayer")]) orig_avpSetVolume(p, @selector(setVolume:), v);
    else if (orig_aapSetVolume && [p isKindOfClass:objc_getClass("AVAudioPlayer")]) orig_aapSetVolume(p, @selector(setVolume:), v);
}
static void AudioTrack(id p) {
    if (!AudioActive()) return;
    if (!gAudioPlayers) gAudioPlayers = [NSHashTable weakObjectsHashTable];
    if (!objc_getAssociatedObject(p, kOrbWantVolume))   // first time: what the app itself asked for
        objc_setAssociatedObject(p, kOrbWantVolume, [p valueForKey:@"volume"] ?: @1, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [gAudioPlayers addObject:p];
    if (gAudioGain < 0.999f) AudioSetScaled(p);
}
static void new_avpSetVolume(id self, SEL _cmd, float v) {
    objc_setAssociatedObject(self, kOrbWantVolume, @(v), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    orig_avpSetVolume(self, _cmd, v * gAudioGain);
}
static void new_aapSetVolume(id self, SEL _cmd, float v) {
    objc_setAssociatedObject(self, kOrbWantVolume, @(v), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    orig_aapSetVolume(self, _cmd, v * gAudioGain);
}
static void (*orig_avpSetRate)(id, SEL, float);
static void new_avpSetRate(id self, SEL _cmd, float r) { if (r != 0) { AudioFixSession(AudioSharedSession(), @"video start"); AudioTrack(self); } orig_avpSetRate(self, _cmd, r); }
static void (*orig_avpPlay)(id, SEL);
static void new_avpPlay(id self, SEL _cmd) { AudioFixSession(AudioSharedSession(), @"video play"); AudioTrack(self); orig_avpPlay(self, _cmd); }
static BOOL (*orig_aapPlay)(id, SEL);
static BOOL new_aapPlay(id self, SEL _cmd) { AudioFixSession(AudioSharedSession(), @"sound play"); AudioTrack(self); return orig_aapPlay(self, _cmd); }
// Web ads (WKWebView): their sound is played by a separate WebKit process that Orbit can't change, and
// WebKit stops other audio for any audible video. A muted page plays as "ambient", so while the music
// plays, web views in this app are muted (they get their sound back when the music stops).
static NSHashTable *gAudioWebViews;
static BOOL gAudioOtherPlaying;
static void AudioMuteWebView(id wv) {
    SEL sel = NSSelectorFromString(@"_setPageMuted:");
    if (![wv respondsToSelector:sel]) return;
    ((void (*)(id, SEL, NSUInteger))objc_msgSend)(wv, sel, gAudioOtherPlaying ? 1 : 0); // 1 = audio muted
}
static void (*orig_wkDidMoveToWindow)(UIView *, SEL);
static void new_wkDidMoveToWindow(UIView *self, SEL _cmd) {
    orig_wkDidMoveToWindow(self, _cmd);
    static Class wk; if (!wk) wk = objc_getClass("WKWebView");
    if (!AudioActive() || ![self isKindOfClass:wk]) return;
    // tell SpringBoard when a web view (ad) comes and goes: "Resume Music After Ads" waits for it to go
    notify_post(self.window ? "com.stefanncm.orbit.ad.shown" : "com.stefanncm.orbit.ad.hidden");
    if (!self.window) { ALog(@"audio: web view gone"); return; }
    if (!gAudioWebViews) gAudioWebViews = [NSHashTable weakObjectsHashTable];
    if (![gAudioWebViews containsObject:self]) {
        [gAudioWebViews addObject:self];
        if (gAudioOtherPlaying) ALog(@"audio: web view on screen while music plays -> muted");
    }
    AudioMuteWebView(self);
}
// Once a second while the app is on screen: is another app (the music) playing?
static BOOL gAudioTicking;
static void AudioTick(void) {
    float g = 1.0f;
    float pct = AudioOthersVolume();
    BOOL other = NO;
    if (AudioActive() && UIApplication.sharedApplication.applicationState != UIApplicationStateBackground) {
        Class as = objc_getClass("AVAudioSession");
        id session = as ? ((id (*)(id, SEL))objc_msgSend)(as, @selector(sharedInstance)) : nil;
        if ([session respondsToSelector:@selector(secondaryAudioShouldBeSilencedHint)] && ((BOOL (*)(id, SEL))objc_msgSend)(session, @selector(secondaryAudioShouldBeSilencedHint)))
            other = YES;
    }
    if (other && pct < 99.5f) g = pct / 100.0f;
    if (other != gAudioOtherPlaying) {
        gAudioOtherPlaying = other;
        ALog(@"audio: other audio %@", other ? @"playing" : @"stopped");
        for (id wv in gAudioWebViews.allObjects) AudioMuteWebView(wv);
    }
    if (fabsf(g - gAudioGain) > 0.001f) {
        ALog(@"audio: this app's volume %d%%%@", (int)lroundf(g * 100), g < 0.999f ? @" while other audio plays" : @"");
        gAudioGain = g;
        for (id p in gAudioPlayers.allObjects) AudioSetScaled(p);
    }
    // once a second, only while the app is on screen; starts again when it comes back (AudioStartTicking)
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) { gAudioTicking = NO; return; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ AudioTick(); });
}
static void AudioStartTicking(void) { if (gAudioTicking) return; gAudioTicking = YES; AudioTick(); }

// Safety net: right before the app's audio starts, make sure the session can't stop other audio,
// whatever set its category (an SDK, the old C API, something set before Orbit loaded).
static void AudioFixSession(id s, NSString *why) {
    if (!AudioActive() || !s || !orig_asSetCatMode) return;
    NSString *cat = [s valueForKey:@"category"], *mode = [s valueForKey:@"mode"];
    NSUInteger o = [[s valueForKey:@"categoryOptions"] unsignedIntegerValue], o2 = o;
    NSString *cat2 = cat;
    AudioAdjust(&cat2, mode, &o2);
    if ([cat2 isEqualToString:cat] && o2 == o) return;
    ALog(@"audio: %@ fixed the session (%@ %@ opts %lu)", why, cat, mode, (unsigned long)o);
    AudioExtEvent(2);
    orig_asSetCatMode(s, @selector(setCategory:mode:options:error:), cat2, mode ?: @"AVAudioSessionModeDefault", o2, NULL);
}
static BOOL (*orig_asSetActiveOpts)(id, SEL, BOOL, NSUInteger, NSError **);
static BOOL new_asSetActiveOpts(id self, SEL _cmd, BOOL active, NSUInteger o, NSError **err) {
    if (active) { AudioExtEvent(3); if (AudioActive()) ALog(@"audio: app activates its audio (opts %lu)", (unsigned long)o); AudioFixSession(self, @"activation"); }
    return orig_asSetActiveOpts(self, _cmd, active, o, err);
}
static BOOL (*orig_asSetActive)(id, SEL, BOOL, NSError **);
static BOOL new_asSetActive(id self, SEL _cmd, BOOL active, NSError **err) {
    if (active) AudioFixSession(self, @"activation");
    return orig_asSetActive(self, _cmd, active, err);
}
// Old C audio session API (still used by some game engines): 'acat' = category, 'cmix' = mix with others
static OSStatus (*orig_ASSetProperty)(UInt32, UInt32, const void *);
static OSStatus new_ASSetProperty(UInt32 pid, UInt32 size, const void *data) {
    if (AudioActive() && data && size == sizeof(UInt32)) {
        UInt32 v = *(const UInt32 *)data;
        if (pid == 0x61636174u && v == 0x736f6c6fu) { UInt32 amb = 0x616d6269u; ALog(@"audio: C API SoloAmbient -> Ambient"); return orig_ASSetProperty(pid, size, &amb); }
        if (pid == 0x61636174u && (v == 0x6d656469u || v == 0x706c6172u)) {
            OSStatus r = orig_ASSetProperty(pid, size, data);
            UInt32 one = 1; orig_ASSetProperty(0x636d6978u, sizeof(one), &one);
            ALog(@"audio: C API category %c%c%c%c -> mix with others", (char)(v >> 24), (char)(v >> 16), (char)(v >> 8), (char)v);
            return r;
        }
        if (pid == 0x636d6978u && v == 0) { UInt32 one = 1; return orig_ASSetProperty(pid, size, &one); }
    }
    return orig_ASSetProperty(pid, size, data);
}

static void TryHookAudio(void) {
    static BOOL session, player, audioPlayer;
    if (!session && objc_getClass("AVAudioSession")) {
        session = YES;
        Hook("AVAudioSession", @selector(setCategory:withOptions:error:), (IMP)new_asSetCatOpts, (IMP *)&orig_asSetCatOpts);
        Hook("AVAudioSession", @selector(setCategory:error:), (IMP)new_asSetCat, (IMP *)&orig_asSetCat);
        Hook("AVAudioSession", @selector(setCategory:mode:options:error:), (IMP)new_asSetCatMode, (IMP *)&orig_asSetCatMode);
        Hook("AVAudioSession", @selector(setCategory:mode:routeSharingPolicy:options:error:), (IMP)new_asSetCatPolicy, (IMP *)&orig_asSetCatPolicy);
        Hook("AVAudioSession", @selector(setActive:withOptions:error:), (IMP)new_asSetActiveOpts, (IMP *)&orig_asSetActiveOpts);
        Hook("AVAudioSession", @selector(setActive:error:), (IMP)new_asSetActive, (IMP *)&orig_asSetActive);
        // apps that never pick a category get SoloAmbient, which stops the music: start them as Ambient
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!AudioActive()) return;
            id s = ((id (*)(id, SEL))objc_msgSend)(objc_getClass("AVAudioSession"), @selector(sharedInstance));
            if ([[s valueForKey:@"category"] isEqualToString:@"AVAudioSessionCategorySoloAmbient"])
                ((BOOL (*)(id, SEL, NSString *, NSError **))objc_msgSend)(s, @selector(setCategory:error:), @"AVAudioSessionCategoryAmbient", NULL);
        });
    }
    if (!player && objc_getClass("AVPlayer")) {
        player = YES;
        Hook("AVPlayer", @selector(setRate:), (IMP)new_avpSetRate, (IMP *)&orig_avpSetRate);
        Hook("AVPlayer", @selector(play), (IMP)new_avpPlay, (IMP *)&orig_avpPlay);
        Hook("AVPlayer", @selector(setVolume:), (IMP)new_avpSetVolume, (IMP *)&orig_avpSetVolume);
    }
    static BOOL webView;
    if (!webView && objc_getClass("WKWebView")) {
        webView = YES;
        Hook("WKWebView", @selector(didMoveToWindow), (IMP)new_wkDidMoveToWindow, (IMP *)&orig_wkDidMoveToWindow);
    }
    if (!audioPlayer && objc_getClass("AVAudioPlayer")) {
        audioPlayer = YES;
        Hook("AVAudioPlayer", @selector(play), (IMP)new_aapPlay, (IMP *)&orig_aapPlay);
        Hook("AVAudioPlayer", @selector(setVolume:), (IMP)new_aapSetVolume, (IMP *)&orig_aapSetVolume);
    }
}
static void AudioImageAdded(const struct mach_header *mh, intptr_t slide) {
    Dl_info info;
    if (!dladdr(mh, &info) || !info.dli_fname) return;
    if (!strstr(info.dli_fname, "AVFAudio") && !strstr(info.dli_fname, "AVFoundation") && !strstr(info.dli_fname, "WebKit.framework")) return;
    dispatch_async(dispatch_get_main_queue(), ^{ TryHookAudio(); });
}
static void InitAudio(NSString *bid) {
    gAudioBid = bid;
    // only when the feature is on as the app starts (turning it on applies to apps opened afterwards),
    // and never in the player apps; after that, the switch and the mode are checked live
    if (!AudioActive()) return;
    Log(@"audio: keeping other apps' music playing in %@", bid);
    MSHookFunction((void *)AudioUnitSetProperty, (void *)new_AUSetProperty, (void **)&orig_AUSetProperty);
    void *asp = dlsym(RTLD_DEFAULT, "AudioSessionSetProperty");
    if (asp) MSHookFunction(asp, (void *)new_ASSetProperty, (void **)&orig_ASSetProperty);
    ALog(@"audio: Orbit %@ active in %@ (others at %d%% while music plays)", @ORBIT_VERSION, bid, (int)lroundf(AudioOthersVolume()));
    TryHookAudio();
    _dyld_register_func_for_add_image(AudioImageAdded);
    dispatch_async(dispatch_get_main_queue(), ^{ AudioStartTicking(); });
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) { AudioStartTicking(); }];
}

// SpringBoard: no notification sounds while music or a video is playing (banners and vibration stay)
static BOOL (*orig_ncPlaySound)(id, SEL, id, id);
static BOOL new_ncPlaySound(id self, SEL _cmd, id request, id dest) {
    if (B(@"audioSilenceNotifs")) {
        Class mc = objc_getClass("SBMediaController");
        id m = mc ? ((id (*)(id, SEL))objc_msgSend)(mc, @selector(sharedInstance)) : nil;
        if ([m respondsToSelector:@selector(isPlaying)] && ((BOOL (*)(id, SEL))objc_msgSend)(m, @selector(isPlaying))) return NO;
    }
    return orig_ncPlaySound(self, _cmd, request, dest);
}
static NSString *gAudioFront;
static uint64_t gAudioFrontState;
static void AudioFrontChanged(void);
static void AudioPublishFront(id display) {
    static int token = -1; static uint64_t last = 99;
    if (token < 0 && notify_register_check(ORB_WEBMIX_NOTIFY, &token) != NOTIFY_STATUS_OK) { token = -1; return; }
    NSString *front = [display respondsToSelector:@selector(bundleIdentifier)] ? [display bundleIdentifier] : nil;
    uint64_t v = 0;
    if (B(@"audioProtect") && front.length) {
        id list = gPrefs[@"audioPlayers"];
        NSArray *players = [list isKindOfClass:NSArray.class] ? list : OrbDefaultAudioPlayers();
        if ([players containsObject:front]) v = 1;
        else if (![front hasPrefix:@"com.apple."]) v = 2;   // games and other App Store apps
    }
    notify_set_state(token, v);
    gAudioFront = front; gAudioFrontState = v;
    if (v != last) { last = v; ADLog(@"audio: on screen %@ -> web audio %@", front ?: @"(home)", v == 2 ? @"mixed" : @"normal"); notify_post(ORB_WEBMIX_NOTIFY); }
    AudioFrontChanged();
}
// --- Resume the music after an ad stopped it (Orbit -> Audio -> Resume Music After Ads) ---
// Fallback for ads Orbit can't make share the audio. When the music stops while a game is on screen and
// another app's non-mixable audio is playing (the ad), wait until that audio ends, then press Play.
// Never after the user paused it (Control Center, Lock Screen, headphones through SpringBoard).
static CFAbsoluteTime gUserPausedAt;
static BOOL ResumeOn(void) { id v = gPrefs[@"audioResumeAfterAds"]; return [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : YES; } // on by default
// MediaRemote's send functions are not hooked any more: hooking them crashed SpringBoard (12/18, in
// MRMediaRemoteSendCommandToApp). Resuming only happens when an ad was seen around the stop, so a pause
// of your own (no ad) is left alone.
static BOOL OtherNonMixableAudio(void) {
    id s = AudioSharedSession();
    return [s respondsToSelector:@selector(secondaryAudioShouldBeSilencedHint)] && ((BOOL (*)(id, SEL))objc_msgSend)(s, @selector(secondaryAudioShouldBeSilencedHint));
}
static CFAbsoluteTime gAdShownAt, gAdHiddenAt;
static void AudioListenAds(void) {
    int t;
    notify_register_dispatch("com.stefanncm.orbit.ad.shown", &t, dispatch_get_main_queue(), ^(int tok) { gAdShownAt = CFAbsoluteTimeGetCurrent(); });
    notify_register_dispatch("com.stefanncm.orbit.ad.hidden", &t, dispatch_get_main_queue(), ^(int tok) { gAdHiddenAt = CFAbsoluteTimeGetCurrent(); });
}
static void AudioResumeWatch(CFAbsoluteTime stoppedAt, NSString *player, BOOL adSeen) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (!B(@"audioProtect") || !ResumeOn()) return;
    if (gUserPausedAt >= stoppedAt - 2) { ADLog(@"audio: not resuming %@ (paused by you)", player); return; }
    if ([gAudioFront isEqualToString:player]) return;                 // you opened the player itself
    Class mc = objc_getClass("SBMediaController");
    id m = mc ? ((id (*)(id, SEL))objc_msgSend)(mc, @selector(sharedInstance)) : nil;
    if ([m respondsToSelector:@selector(isPlaying)] && ((BOOL (*)(id, SEL))objc_msgSend)(m, @selector(isPlaying))) return; // already playing again
    BOOL ad = OtherNonMixableAudio();
    if (ad) adSeen = YES;
    BOOL webAd = gAdShownAt >= stoppedAt - 15;                          // an ad page came up around the stop
    BOOL webAdGone = webAd && gAdHiddenAt > stoppedAt && gAdHiddenAt >= gAdShownAt && now - gAdHiddenAt >= 1;
    if (!adSeen && !webAd && now - stoppedAt > 3) { ADLog(@"audio: %@ stopped, no ad seen -> not resuming", player); return; }
    if (now - stoppedAt > 180) { ADLog(@"audio: gave up resuming %@", player); return; }
    if ((adSeen && !ad) || webAdGone) {
        Boolean (*send)(uint32_t, CFDictionaryRef) = (Boolean (*)(uint32_t, CFDictionaryRef))dlsym(RTLD_DEFAULT, "MRMediaRemoteSendCommand");
        if (send) send(0, NULL);   // play
        NSString *t = [NSDateFormatter localizedStringFromDate:NSDate.date dateStyle:NSDateFormatterNoStyle timeStyle:NSDateFormatterMediumStyle];
        ADLog(@"audio %@: ad finished -> resumed %@", t, player);
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{ AudioResumeWatch(stoppedAt, player, adSeen); });
}

// Watching the music: iOS tells SpringBoard when it starts/stops (MediaRemote notification). On top of that,
// only while a game is on screen, a light check every second (in case a notification is late).
// silent = just remember the current state (used when the app on screen changes).
static void AudioCheckMedia(BOOL silent) {
    static int was = -1; static NSString *player; static CFAbsoluteTime playingSince;
    if (!B(@"audioProtect")) { was = -1; return; }
    Class mc = objc_getClass("SBMediaController");
    id m = mc ? ((id (*)(id, SEL))objc_msgSend)(mc, @selector(sharedInstance)) : nil;
    int now = [m respondsToSelector:@selector(isPlaying)] ? (int)((BOOL (*)(id, SEL))objc_msgSend)(m, @selector(isPlaying)) : -1;
    if (now == 1) {
        id app = [m respondsToSelector:@selector(nowPlayingApplication)] ? [m valueForKey:@"nowPlayingApplication"] : nil;
        NSString *bid = [app respondsToSelector:@selector(bundleIdentifier)] ? [app bundleIdentifier] : nil;
        if (![bid isEqualToString:player] || was != 1) playingSince = CFAbsoluteTimeGetCurrent();
        player = bid;
    }
    if (!silent && was != -1 && now != was) {
        NSString *t = [NSDateFormatter localizedStringFromDate:NSDate.date dateStyle:NSDateFormatterNoStyle timeStyle:NSDateFormatterMediumStyle];
        ADLog(@"audio %@: %@ %@ while %@ on screen (web audio %@)", t, player ?: @"music", now ? @"started" : @"STOPPED", gAudioFront ?: @"(home)", gAudioFrontState == 2 ? @"mixed" : @"normal");
        // Only resume a real player (on the Players list) that had been playing on its own for a while.
        // The ad itself, or the game, can briefly become "now playing": its stop must never start the music
        // (music you had paused would come back after the ad).
        id list = gPrefs[@"audioPlayers"];
        NSArray *players = [list isKindOfClass:NSArray.class] ? list : OrbDefaultAudioPlayers();
        BOOL realPlayer = player && [players containsObject:player] && ![player isEqualToString:gAudioFront];
        BOOL wasPlayingBefore = CFAbsoluteTimeGetCurrent() - playingSince >= 3;
        if (now == 0 && gAudioFrontState == 2 && !(realPlayer && wasPlayingBefore)) ADLog(@"audio: %@ stopped -> not a player that was playing, not resuming", player ?: @"?");
        if (now == 0 && gAudioFrontState == 2 && realPlayer && wasPlayingBefore && ResumeOn()) {
            CFAbsoluteTime at = CFAbsoluteTimeGetCurrent(); NSString *p = player;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{ AudioResumeWatch(at, p, NO); });
        }
    }
    was = now;
}
static BOOL gAudioPolling;
static void AudioPoll(void) {
    if (gAudioFrontState != 2 || !B(@"audioProtect")) { gAudioPolling = NO; return; }
    AudioCheckMedia(NO);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ AudioPoll(); });
}
static void AudioFrontChanged(void) {
    AudioCheckMedia(YES);
    if (gAudioFrontState == 2 && !gAudioPolling) { gAudioPolling = YES; dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ AudioPoll(); }); }
}
static void AudioListenMedia(void) {
    void (*reg)(dispatch_queue_t) = (void (*)(dispatch_queue_t))dlsym(RTLD_DEFAULT, "MRMediaRemoteRegisterForNowPlayingNotifications");
    if (reg) reg(dispatch_get_main_queue());
    for (NSString *n in @[@"kMRMediaRemoteNowPlayingApplicationIsPlayingDidChangeNotification", @"kMRMediaRemoteNowPlayingApplicationDidChangeNotification"])
        [NSNotificationCenter.defaultCenter addObserverForName:n object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) { AudioCheckMedia(NO); }];
    AudioCheckMedia(YES);
}
static void InitAudioWebKit(NSString *bid) {
    gAudioWebKit = YES;
    gAudioExtKind = [bid isEqualToString:@"com.apple.ios.StoreKitUIService"] ? @"StoreKit" : [bid stringByReplacingOccurrencesOfString:@"com.apple.WebKit." withString:@""];
    AudioExtEvent(0);
    TryHookAudio();   // only the audio session part matters here; it follows WebMixWanted()
    _dyld_register_func_for_add_image(AudioImageAdded);
}
static void AudioListenExt(void) {
    NSArray *what = @[@"Orbit loaded", @"sets its audio", @"Orbit made it mix", @"starts audio"];
    for (NSString *k in @[@"GPU", @"WebContent", @"StoreKit", @"Other"])
        for (int e = 0; e < 4; e++) {
            int t;
            NSString *msg = [NSString stringWithFormat:@"audio %@: %@", k, what[e]];
            notify_register_dispatch([NSString stringWithFormat:@"com.stefanncm.orbit.ext.%@.%d", k, e].UTF8String, &t, dispatch_get_main_queue(), ^(int tok) {
                if (!B(@"audioProtect") || !AudioDebug()) return;
                NSString *time = [NSDateFormatter localizedStringFromDate:NSDate.date dateStyle:NSDateFormatterNoStyle timeStyle:NSDateFormatterMediumStyle];
                ADLog(@"%@ %@ (on screen %@)", time, msg, gAudioFront ?: @"(home)");
            });
        }
}
static void InitAudioSpringBoard(void) {
    AudioListenExt();
    AudioListenAds();
    dispatch_async(dispatch_get_main_queue(), ^{ AudioListenMedia(); });
    Hook("SBNCSoundController", @selector(playSoundForNotificationRequest:presentingDestination:), (IMP)new_ncPlaySound, (IMP *)&orig_ncPlaySound);
}

static void PrefsChanged(CFNotificationCenterRef c, void *o, CFStringRef n, const void *obj, CFDictionaryRef u) {
    if (!gIsSpringBoard) { dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{ LoadPrefs(); }); return; }
    LoadPrefs();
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
            InitAudioSpringBoard();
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
            if ([bid hasPrefix:@"com.apple.WebKit."] || [bid isEqualToString:@"com.apple.ios.StoreKitUIService"]) { InitAudioWebKit(bid); return; }   // web ads, App Store sheets
            InitWhatsApp();
            // keep music playing: every app, but only processes that are real apps (not extensions or services)
            // only App Store apps (games, ad-supported apps): they live in /var/containers/Bundle/Application.
            // System services (InCallService, MediaRemoteUI, Spotlight, CarPlay, PosterBoard...) and jailbreak apps stay untouched.
            NSString *bp = NSBundle.mainBundle.bundlePath.stringByResolvingSymlinksInPath;
            if (bid && [bp hasSuffix:@".app"] && ([bp hasPrefix:@"/private/var/containers/Bundle/Application/"] || [bp hasPrefix:@"/var/containers/Bundle/Application/"])) InitAudio(bid);
            if (![bid isEqualToString:@"com.apple.mobilephone"]) return; // other apps: keyboard, calls, App Store, Safari
        }
        WriteReport();

    }
}
