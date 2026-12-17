// Orbit - Copyright (C) 2026 stefanncm
// Licensed under the GNU General Public License v3.0 or later. See LICENSE.

// Settings controller for Orbit.
// Built at runtime as a subclass of PSListController, so the build doesn't need
// the private Preferences framework (Settings has already loaded it).
#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <spawn.h>
#import <sys/wait.h>

static IMP sSuperViewDidLoad;

// The bundle this code was loaded from (a runtime-made class would otherwise
// resolve to the Settings app's own bundle, which has no Root.plist).
static NSBundle *OrbBundle(void) {
    static NSBundle *b;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Dl_info info;
        if (dladdr((const void *)&OrbBundle, &info) && info.dli_fname)
            b = [NSBundle bundleWithPath:@(info.dli_fname).stringByDeletingLastPathComponent];
    });
    return b;
}

static NSBundle *Orb_bundle(id self, SEL _cmd) { return OrbBundle(); }

static NSString *OrbPlistName(id self) {
    if ([NSStringFromClass([self class]) isEqualToString:@"OrbSubListController"]) {
        id spec = [self respondsToSelector:NSSelectorFromString(@"specifier")] ? ((id (*)(id, SEL))objc_msgSend)(self, NSSelectorFromString(@"specifier")) : nil;
        id name = spec ? ((id (*)(id, SEL, id))objc_msgSend)(spec, NSSelectorFromString(@"propertyForKey:"), @"plistName") : nil;
        if ([name isKindOfClass:NSString.class]) return name;
    }
    return @"Root";
}

// "Other Apps" page: one switch per installed app (key exclude-<bundle id>)
static id OrbCall(id obj, NSString *name) {
    SEL sel = NSSelectorFromString(name);
    if (!obj || ![obj respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(obj, sel);
}

static NSArray *OrbAppSpecifiers(id self) {
    Class specCls = objc_getClass("PSSpecifier");
    SEL make = NSSelectorFromString(@"preferenceSpecifierNamed:target:set:get:detail:cell:edit:");
    SEL setProp = NSSelectorFromString(@"setProperty:forKey:");
    NSMutableArray *specs = [NSMutableArray array];
    if (!specCls) return specs;

    // Which apps are already selected (read once)
    NSDictionary *current = nil;
    CFPreferencesAppSynchronize(CFSTR("com.stefanncm.orbit"));
    CFDictionaryRef all = CFPreferencesCopyMultiple(NULL, CFSTR("com.stefanncm.orbit"), kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    if (all) { current = (__bridge_transfer NSDictionary *)all; }

    id ws = OrbCall(objc_getClass("LSApplicationWorkspace"), @"defaultWorkspace");
    NSArray *apps = OrbCall(ws, @"allInstalledApplications");
    NSMutableArray *selected = [NSMutableArray array], *others = [NSMutableArray array];
    for (id proxy in apps) {
        NSString *bid = OrbCall(proxy, @"applicationIdentifier");
        NSString *name = OrbCall(proxy, @"localizedName");
        NSString *type = OrbCall(proxy, @"applicationType");
        NSArray *tags = OrbCall(proxy, @"appTags");
        if (![bid isKindOfClass:NSString.class] || ![name isKindOfClass:NSString.class] || !name.length) continue;
        if ([tags isKindOfClass:NSArray.class] && [tags containsObject:@"hidden"]) continue;
        if (![type isEqual:@"User"] && ![type isEqual:@"System"]) continue;
        id on = current[[@"exclude-" stringByAppendingString:bid]];
        BOOL isOn = [on respondsToSelector:@selector(boolValue)] && [on boolValue];
        [(isOn ? selected : others) addObject:@{@"bid": bid, @"name": name}];
    }
    NSComparator byName = ^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]]; };
    [selected sortUsingComparator:byName];
    [others sortUsingComparator:byName];

    SEL iconSel = NSSelectorFromString(@"_applicationIconImageForBundleIdentifier:format:scale:");
    void (^addSection)(NSString *, NSString *, NSArray *) = ^(NSString *title, NSString *footer, NSArray *rows) {
        id group = ((id (*)(id, SEL, id, id, SEL, SEL, Class, NSInteger, Class))objc_msgSend)(specCls, make, title, nil, NULL, NULL, Nil, 0, Nil);
        if (footer) ((void (*)(id, SEL, id, id))objc_msgSend)(group, setProp, footer, @"footerText");
        [specs addObject:group];
        for (NSDictionary *r in rows) {
            id spec = ((id (*)(id, SEL, id, id, SEL, SEL, Class, NSInteger, Class))objc_msgSend)(specCls, make, r[@"name"], self,
                         NSSelectorFromString(@"setPreferenceValue:specifier:"), NSSelectorFromString(@"readPreferenceValue:"), Nil, 6, Nil);
            ((void (*)(id, SEL, id, id))objc_msgSend)(spec, setProp, [@"exclude-" stringByAppendingString:r[@"bid"]], @"key");
            ((void (*)(id, SEL, id, id))objc_msgSend)(spec, setProp, @"com.stefanncm.orbit", @"defaults");
            ((void (*)(id, SEL, id, id))objc_msgSend)(spec, setProp, @"com.stefanncm.orbit/prefs.changed", @"PostNotification");
            ((void (*)(id, SEL, id, id))objc_msgSend)(spec, setProp, @NO, @"default");
            if ([UIImage respondsToSelector:iconSel]) {
                UIImage *img = ((id (*)(id, SEL, id, int, CGFloat))objc_msgSend)(UIImage.class, iconSel, r[@"bid"], 0, UIScreen.mainScreen.scale);
                if (img) ((void (*)(id, SEL, id, id))objc_msgSend)(spec, setProp, img, @"iconImage");
            }
            [specs addObject:spec];
        }
    };
    NSString *explain = @"Apps switched on here are never closed by Clear All. Newly selected apps move to this section the next time you open this page.";
    if (selected.count) {
        addSection(@"Never Closed", explain, selected);
        addSection(@"All Apps", nil, others);
    } else {
        addSection(@"", explain, @[]);   // explanation at the top when nothing is selected yet
        addSection(@"All Apps", nil, others);
    }
    return specs;
}

// A row whose plist entry has <key>hideOniOS16</key><true/> is a feature that can't exist on iOS 16:
// it's left out of the page. A group header left with no rows under it is dropped too.
static NSArray *OrbDropUnsupported(NSArray *specs) {
    SEL prop = NSSelectorFromString(@"propertyForKey:");
    NSMutableArray *out = [NSMutableArray array];
    BOOL dropped = NO;
    for (id sp in specs) {
        id flag = [sp respondsToSelector:prop] ? ((id (*)(id, SEL, id))objc_msgSend)(sp, prop, @"hideOniOS16") : nil;
        if ([flag respondsToSelector:@selector(boolValue)] && [flag boolValue]) { dropped = YES; continue; }
        [out addObject:sp];
    }
    if (!dropped) return specs;
    NSMutableArray *clean = [NSMutableArray array];
    for (NSUInteger i = 0; i < out.count; i++) {
        id sp = out[i];
        NSInteger type = 0;
        @try { type = [[sp valueForKey:@"cellType"] integerValue]; } @catch (NSException *e) { type = -1; }
        BOOL isGroup = type == 0;
        BOOL nextIsGroupOrEnd = i + 1 >= out.count;
        if (!nextIsGroupOrEnd) {
            NSInteger t2 = -1;
            @try { t2 = [[out[i + 1] valueForKey:@"cellType"] integerValue]; } @catch (NSException *e) {}
            nextIsGroupOrEnd = t2 == 0;
        }
        id footer = [sp respondsToSelector:prop] ? ((id (*)(id, SEL, id))objc_msgSend)(sp, prop, @"footerText") : nil;
        if (isGroup && nextIsGroupOrEnd && !footer) continue;
        [clean addObject:sp];
    }
    return clean;
}

// iPhones with a Home button (SE 2/3, 8, 8 Plus) unlock with Touch ID: no Lock Screen shortcut buttons,
// no padlock, no home bar and no widgets swipe we can control. Rows marked orbHideOnHomeButton in the
// plists are hidden there. Face ID iPhones are never affected.
static BOOL OrbHasHomeButton(void) {
    static int cached = -1;
    if (cached >= 0) return cached;
    // The screen size decides first: it is known before any window exists and never changes.
    CGFloat h = UIScreen.mainScreen.nativeBounds.size.height;
    if (h == 1136 || h == 1334 || h == 1920 || h == 2208) return (cached = 1);   // SE 1/2/3, 6-8, 6-8 Plus
    if (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone && h >= 1792) return (cached = 0); // Face ID iPhones
    // Anything else: a window with no bottom inset has a Home button. Without a window, don't decide yet.
    UIWindow *w = nil;
    for (UIScene *sc in UIApplication.sharedApplication.connectedScenes)
        if ([sc isKindOfClass:UIWindowScene.class]) for (UIWindow *x in ((UIWindowScene *)sc).windows) { if (x.isKeyWindow || !w) w = x; }
    if (!w) return NO;
    return (cached = w.safeAreaInsets.bottom == 0 ? 1 : 0);
}
static NSArray *OrbFilterForDevice(NSArray *specs) {
    BOOL home = OrbHasHomeButton();
    BOOL pad = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad;
    if (!home && !pad) return specs;
    SEL prop = NSSelectorFromString(@"propertyForKey:");
    NSMutableArray *out = [NSMutableArray array];
    BOOL removed = NO;
    for (id sp in specs) {
        id hb = (home && [sp respondsToSelector:prop]) ? ((id (*)(id, SEL, id))objc_msgSend)(sp, prop, @"orbHideOnHomeButton") : nil;
        id ip = (pad && [sp respondsToSelector:prop]) ? ((id (*)(id, SEL, id))objc_msgSend)(sp, prop, @"orbHideOnIPad") : nil;
        if (([hb respondsToSelector:@selector(boolValue)] && [hb boolValue]) || ([ip respondsToSelector:@selector(boolValue)] && [ip boolValue])) { removed = YES; continue; }
        [out addObject:sp];
    }
    if (removed) {
        id note = ((id (*)(id, SEL, id))objc_msgSend)(objc_getClass("PSSpecifier"), NSSelectorFromString(@"groupSpecifierWithName:"), nil);
        NSString *why = pad ? @"Some options are hidden because they don't apply to this iPad."
                            : @"Some options are hidden because this iPhone has a Home button.";
        ((void (*)(id, SEL, id, id))objc_msgSend)(note, NSSelectorFromString(@"setProperty:forKey:"), why, @"footerText");
        [out addObject:note];
    }
    return out;
}

static id Orb_specifiers(id self, SEL _cmd) {
    id specs = [self valueForKey:@"_specifiers"];
    if (!specs) {
        NSString *plist = OrbPlistName(self);
        if ([plist isEqualToString:@"AppPicker"]) {
            specs = OrbAppSpecifiers(self);
            [(UIViewController *)self setTitle:@"Other Apps"];
            [self setValue:specs forKey:@"_specifiers"];
            return specs;
        }
        SEL withBundle = NSSelectorFromString(@"loadSpecifiersFromPlistName:target:bundle:");
        if ([self respondsToSelector:withBundle])
            specs = ((id (*)(id, SEL, id, id, id))objc_msgSend)(self, withBundle, plist, self, OrbBundle());
        else
            specs = ((id (*)(id, SEL, id, id))objc_msgSend)(self, NSSelectorFromString(@"loadSpecifiersFromPlistName:target:"), plist, self);
        if (![NSProcessInfo.processInfo isOperatingSystemAtLeastVersion:(NSOperatingSystemVersion){17, 0, 0}]) specs = OrbDropUnsupported(specs);
        specs = OrbFilterForDevice(specs);
        [self setValue:specs forKey:@"_specifiers"];
    }
    return specs;
}

static void Orb_respring(UIViewController *self, SEL _cmd) {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Respring"
                                                               message:@"Restart SpringBoard now to apply your settings?"
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"Respring" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFSTR("com.stefanncm.orbit/respring"), NULL, NULL, true);
    }]];
    [self presentViewController:a animated:YES completion:nil];
}

// --- Backup & Restore ---
#define Orb_DOMAIN CFSTR("com.stefanncm.orbit")
#define Orb_MARKER @"_OrbitBackup"
// Marker keys of backups made by Orbit, Orbit17, Orbit16 and Jynx17: all of them can be restored.
static NSArray<NSString *> *OrbMarkerKeys(void) { return @[Orb_MARKER, @"_Orbit17Backup", @"_Orbit16Backup", @"_Jynx17Backup"]; }
static id OrbMarker(NSDictionary *d) { for (NSString *k in OrbMarkerKeys()) if (d[k]) return d[k]; return nil; }
static NSString *OrbBackupDir(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // first time: copy the backups made by Orbit17 / Orbit16 (and Jynx17) into Orbit's folder; the old folders stay as they are
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *dir = @"/var/mobile/Documents/Orbit";
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        for (NSString *old in @[@"/var/mobile/Documents/Orbit17", @"/var/mobile/Documents/Orbit16", @"/var/mobile/Documents/Jynx17"]) {
            for (NSString *f in [fm contentsOfDirectoryAtPath:old error:nil]) {
                if (![f.pathExtension.lowercaseString isEqualToString:@"plist"]) continue;
                NSString *to = [dir stringByAppendingPathComponent:f];
                if (![fm fileExistsAtPath:to]) [fm copyItemAtPath:[old stringByAppendingPathComponent:f] toPath:to error:nil];
            }
        }
    });
    return @"/var/mobile/Documents/Orbit";
}
static __weak UIViewController *gSettingsVC; // the main settings page, reloaded after a restore

// When a backup was taken: stored inside the file (new backups), else the file date.
static NSDate *OrbBackupDate(NSString *path, NSDictionary *d) {
    id m = OrbMarker(d);
    if ([m isKindOfClass:NSNumber.class] && [m doubleValue] > 1e9) return [NSDate dateWithTimeIntervalSince1970:[m doubleValue]];
    return [[[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil] fileModificationDate];
}
static NSString *OrbDateString(NSDate *date) {
    return date ? [NSDateFormatter localizedStringFromDate:date dateStyle:NSDateFormatterMediumStyle timeStyle:NSDateFormatterMediumStyle] : @"Unknown date";
}
// Saved backups, newest first: @[@{path, dict, date}]
static NSArray<NSDictionary *> *OrbSavedBackups(void) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *f in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:OrbBackupDir() error:nil]) {
        if (![f.pathExtension.lowercaseString isEqualToString:@"plist"]) continue;
        NSString *path = [OrbBackupDir() stringByAppendingPathComponent:f];
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:path];
        if (![d isKindOfClass:NSDictionary.class] || !d.count) continue;
        [out addObject:@{ @"path": path, @"dict": d, @"date": OrbBackupDate(path, d) ?: [NSDate distantPast] }];
    }
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [b[@"date"] compare:a[@"date"]]; }];
    return out;
}

static NSDictionary *OrbCurrentPrefs(void) {
    CFPreferencesAppSynchronize(Orb_DOMAIN);
    CFArrayRef keys = CFPreferencesCopyKeyList(Orb_DOMAIN, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    if (!keys) return @{};
    CFDictionaryRef d = CFPreferencesCopyMultiple(keys, Orb_DOMAIN, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    CFRelease(keys);
    return d ? (__bridge_transfer NSDictionary *)d : @{};
}

static void OrbAlert(UIViewController *vc, NSString *title, NSString *msg) {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
    [vc presentViewController:a animated:YES completion:nil];
}


// Userspace reboot through the setuid helper installed with the tweak.
static NSString *OrbHelperPath(void) {
    Dl_info info;
    if (dladdr((const void *)&OrbHelperPath, &info) && info.dli_fname) {
        NSString *me = @(info.dli_fname);
        NSRange r = [me rangeOfString:@"/Library/PreferenceBundles/"];
        if (r.location != NSNotFound) return [[me substringToIndex:r.location] stringByAppendingString:@"/usr/libexec/orbithelper"];
    }
    return @"/usr/libexec/orbithelper";
}
static void OrbUserspaceReboot(UIViewController *self) {
    NSString *path = OrbHelperPath();
    const char *p = path.fileSystemRepresentation;
    char *argv[] = { (char *)p, "userspace", NULL };
    pid_t pid;
    int err = posix_spawn(&pid, p, NULL, NULL, argv, NULL);
    if (err == 0) {
        // if we're still alive after a few seconds the reboot didn't happen
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            int st = 0;
            waitpid(pid, &st, 0);
            dispatch_async(dispatch_get_main_queue(), ^{
                OrbAlert(self, @"Userspace Reboot Failed",
                         [NSString stringWithFormat:@"The reboot helper couldn't do it (code %d). Open the Dopamine app and use Reboot Userspace instead.", WIFEXITED(st) ? WEXITSTATUS(st) : -1]);
            });
        });
    } else {
        OrbAlert(self, @"Userspace Reboot Failed", @"The reboot helper couldn't start. Open the Dopamine app and use Reboot Userspace instead.");
    }
}
static void OrbAskUserspaceReboot(UIViewController *self, NSString *title, NSString *msg) {
    UIAlertController *done = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
    [done addAction:[UIAlertAction actionWithTitle:@"Later" style:UIAlertActionStyleCancel handler:nil]];
    [done addAction:[UIAlertAction actionWithTitle:@"Userspace Reboot" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *y) { OrbUserspaceReboot(self); }]];
    [self presentViewController:done animated:YES completion:nil];
}

static void Orb_backupPrefs(UIViewController *self, SEL _cmd) {
    NSMutableDictionary *prefs = [OrbCurrentPrefs() mutableCopy];
    if (!prefs.count) { OrbAlert(self, @"Backup", @"There are no Orbit settings to back up yet."); return; }
    NSUInteger count = prefs.count;
    NSDate *now = [NSDate date];
    prefs[Orb_MARKER] = @((long long)now.timeIntervalSince1970);
    NSDateFormatter *f = [NSDateFormatter new];
    f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    f.dateFormat = @"yyyy-MM-dd_HH-mm-ss";
    NSString *path = [OrbBackupDir() stringByAppendingPathComponent:[NSString stringWithFormat:@"Orbit-Backup_%@.plist", [f stringFromDate:now]]];
    [[NSFileManager defaultManager] createDirectoryAtPath:OrbBackupDir() withIntermediateDirectories:YES attributes:nil error:nil];
    NSError *err;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:prefs format:NSPropertyListXMLFormat_v1_0 options:0 error:&err];
    if (!data || ![data writeToFile:path options:NSDataWritingAtomic error:&err]) {
        OrbAlert(self, @"Backup Failed", err.localizedDescription ?: @"Could not write the backup file.");
        return;
    }
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Backup Saved"
        message:[NSString stringWithFormat:@"%@\n%lu settings saved to\n%@", OrbDateString(now), (unsigned long)count, path]
        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"Share…" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
        UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[[NSURL fileURLWithPath:path]] applicationActivities:nil];
        share.popoverPresentationController.sourceView = self.view;
        [self presentViewController:share animated:YES completion:nil];
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

// Copies a backup picked from another location into the backup folder.
// Returns the new path, @"" if an identical copy is already there, nil on failure.
static NSString *OrbImportBackup(NSData *data, NSString *name) {
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:OrbBackupDir() withIntermediateDirectories:YES attributes:nil error:nil];
    for (NSString *f in [fm contentsOfDirectoryAtPath:OrbBackupDir() error:nil]) {
        NSData *existing = [NSData dataWithContentsOfFile:[OrbBackupDir() stringByAppendingPathComponent:f]];
        if ([existing isEqualToData:data]) return @""; // already in the folder
    }
    NSString *base = name.stringByDeletingPathExtension.length ? name.stringByDeletingPathExtension : @"Orbit-Backup";
    NSString *path = [OrbBackupDir() stringByAppendingPathComponent:[base stringByAppendingPathExtension:@"plist"]];
    for (int i = 2; [fm fileExistsAtPath:path] && i < 1000; i++)
        path = [OrbBackupDir() stringByAppendingPathComponent:[NSString stringWithFormat:@"%@-%d.plist", base, i]];
    return [data writeToFile:path atomically:YES] ? path : nil;
}

static void OrbApplyBackup(UIViewController *self, NSDictionary *backup, NSString *source, NSData *importData, BOOL askFirst) {
    BOOL looksRight = OrbMarker(backup) != nil;
    NSMutableDictionary *values = [backup mutableCopy];
    [values removeObjectsForKeys:OrbMarkerKeys()];
    if (!values.count) { OrbAlert(self, @"Restore", @"That file has no settings in it."); return; }
    NSString *msg = looksRight
        ? [NSString stringWithFormat:@"Replace your current settings with the backup from %@?", source]
        : [NSString stringWithFormat:@"%@ doesn't look like an Orbit backup. Restore its %lu values anyway?", source, (unsigned long)values.count];
    void (^restore)(void) = ^{
        for (NSString *k in OrbCurrentPrefs())
            CFPreferencesSetValue((__bridge CFStringRef)k, NULL, Orb_DOMAIN, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
        for (NSString *k in values)
            CFPreferencesSetValue((__bridge CFStringRef)k, (__bridge CFPropertyListRef)values[k], Orb_DOMAIN, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
        CFPreferencesSynchronize(Orb_DOMAIN, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.stefanncm.orbit/prefs.changed"), NULL, NULL, true);
        if (importData) {
            OrbImportBackup(importData, source);
            if ([self respondsToSelector:NSSelectorFromString(@"reload")]) ((void (*)(id, SEL))objc_msgSend)(self, NSSelectorFromString(@"reload"));
        }
        for (id vc in @[self, gSettingsVC ?: self])
            if ([vc respondsToSelector:NSSelectorFromString(@"reloadSpecifiers")])
                ((void (*)(id, SEL))objc_msgSend)(vc, NSSelectorFromString(@"reloadSpecifiers"));
        OrbAskUserspaceReboot(self, @"Settings Restored", @"Some settings (like the camera shutter) only take effect after a userspace reboot. Do it now?");
    };
    if (!askFirst && looksRight) { restore(); return; }
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Restore" message:msg preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"Restore" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) { restore(); }]];
    [self presentViewController:a animated:YES completion:nil];
}

// Document picker delegate: reads the chosen file and hands it to OrbApplyBackup.
@interface OrbPickerDelegate : NSObject <UIDocumentPickerDelegate>
@property (nonatomic, weak) UIViewController *owner;
@end
@implementation OrbPickerDelegate
- (void)documentPicker:(UIDocumentPickerViewController *)picker didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    UIViewController *owner = self.owner;
    if (!url || !owner) return;
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSData *data = [NSData dataWithContentsOfURL:url];
    if (scoped) [url stopAccessingSecurityScopedResource];
    id plist = data ? [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:nil] : nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (![plist isKindOfClass:NSDictionary.class]) {
            OrbAlert(owner, @"Restore", [NSString stringWithFormat:@"%@ is not a settings file.", url.lastPathComponent]);
            return;
        }
        NSString *name = url.lastPathComponent;
        UIAlertController *sheet = [UIAlertController alertControllerWithTitle:name
            message:@"Import this backup into your saved backups, or restore it now and import it too?"
            preferredStyle:UIAlertControllerStyleActionSheet];
        [sheet addAction:[UIAlertAction actionWithTitle:@"Import Only" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
            NSString *path = OrbImportBackup(data, name);
            if ([owner respondsToSelector:NSSelectorFromString(@"reload")]) ((void (*)(id, SEL))objc_msgSend)(owner, NSSelectorFromString(@"reload"));
            if (!path) OrbAlert(owner, @"Import Failed", @"Could not copy the backup into the backup folder.");
            else if (!path.length) OrbAlert(owner, @"Already Imported", @"This backup is already in your saved backups.");
            else OrbAlert(owner, @"Backup Imported", [NSString stringWithFormat:@"Saved as %@. Your current settings were not changed.", path.lastPathComponent]);
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"Restore & Import" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) {
            OrbApplyBackup(owner, plist, name, data, NO);
        }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
        sheet.popoverPresentationController.sourceView = owner.view;
        [owner presentViewController:sheet animated:YES completion:nil];
    });
}
@end

static void OrbPickFile(UIViewController *self) {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:@[[UTType typeWithIdentifier:@"com.apple.property-list"], UTTypeData] asCopy:YES];
    OrbPickerDelegate *d = [OrbPickerDelegate new];
    d.owner = self;
    picker.delegate = d;
    objc_setAssociatedObject(picker, @selector(delegate), d, OBJC_ASSOCIATION_RETAIN_NONATOMIC); // keep the delegate alive
    [self presentViewController:picker animated:YES completion:nil];
}

// Restore page: saved backups (tap to restore, swipe left to delete when there is more than one) + Choose File.
@interface OrbBackupsViewController : UITableViewController
@property (nonatomic, strong) NSArray<NSDictionary *> *backups;
@end
@implementation OrbBackupsViewController
- (instancetype)init { return [super initWithStyle:UITableViewStyleInsetGrouped]; }
- (void)viewDidLoad { [super viewDidLoad]; self.title = @"Restore Settings"; }
- (void)viewWillAppear:(BOOL)animated { [super viewWillAppear:animated]; [self reload]; }
- (void)reload { self.backups = OrbSavedBackups(); [self.tableView reloadData]; }
- (NSInteger)numberOfSectionsInTableView:(UITableView *)t { return 2; }
- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s { return s == 0 ? (NSInteger)MAX(self.backups.count, 1) : 1; }
- (NSString *)tableView:(UITableView *)t titleForHeaderInSection:(NSInteger)s { return s == 0 ? @"Saved Backups" : @"Other Location"; }
- (NSString *)tableView:(UITableView *)t titleForFooterInSection:(NSInteger)s {
    if (s == 1) return @"Pick a backup file from Files, iCloud Drive, On My iPhone or anywhere else. You can import it into your saved backups only, or restore it and import it.";
    if (!self.backups.count) return nil;
    return self.backups.count > 1 ? @"Tap a backup to restore it. Swipe left to delete one." : @"Tap the backup to restore it. Swipe left to delete it.";
}
- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    if (ip.section == 1) { c.textLabel.text = @"Choose File…"; c.textLabel.textColor = c.tintColor; return c; }
    if (!self.backups.count) { c.textLabel.text = @"No saved backups"; c.textLabel.textColor = UIColor.secondaryLabelColor; c.selectionStyle = UITableViewCellSelectionStyleNone; return c; }
    NSDictionary *b = self.backups[ip.row];
    NSDictionary *d = b[@"dict"];
    NSUInteger n = d.count - (OrbMarker(d) ? 1 : 0);
    c.textLabel.text = OrbDateString([b[@"date"] isEqual:[NSDate distantPast]] ? nil : b[@"date"]);
    c.detailTextLabel.text = [NSString stringWithFormat:@"%lu settings · %@", (unsigned long)n, [b[@"path"] lastPathComponent]];
    c.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    return c;
}
- (void)tableView:(UITableView *)t didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [t deselectRowAtIndexPath:ip animated:YES];
    if (ip.section == 1) { OrbPickFile(self); return; }
    if (!self.backups.count) return;
    NSDictionary *b = self.backups[ip.row];
    NSMutableDictionary *d = [b[@"dict"] mutableCopy];
    if (!OrbMarker(d)) d[Orb_MARKER] = @1; // saved in our own backup folder
    OrbApplyBackup(self, d, [t cellForRowAtIndexPath:ip].textLabel.text, nil, YES);
}
- (BOOL)tableView:(UITableView *)t canEditRowAtIndexPath:(NSIndexPath *)ip { return ip.section == 0 && self.backups.count > 0; }
- (void)tableView:(UITableView *)t commitEditingStyle:(UITableViewCellEditingStyle)style forRowAtIndexPath:(NSIndexPath *)ip {
    if (style != UITableViewCellEditingStyleDelete || ip.row >= (NSInteger)self.backups.count) return;
    NSString *path = self.backups[ip.row][@"path"];
    NSString *when = [t cellForRowAtIndexPath:ip].textLabel.text ?: path.lastPathComponent;
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Delete Backup"
        message:[NSString stringWithFormat:@"Delete the backup from %@? This can't be undone.", when]
        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:^(UIAlertAction *x) {
        [t setEditing:NO animated:YES];
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"Delete" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) {
        NSError *err;
        if (![[NSFileManager defaultManager] removeItemAtPath:path error:&err]) {
            [t setEditing:NO animated:YES];
            OrbAlert(self, @"Delete Failed", err.localizedDescription ?: @"Could not delete the backup.");
            return;
        }
        NSMutableArray *m = [self.backups mutableCopy];
        NSUInteger i = [m indexOfObjectPassingTest:^BOOL(NSDictionary *o, NSUInteger idx, BOOL *stop) { return [o[@"path"] isEqualToString:path]; }];
        if (i != NSNotFound) [m removeObjectAtIndex:i];
        self.backups = m;
        if (m.count && i != NSNotFound)
            [t deleteRowsAtIndexPaths:@[[NSIndexPath indexPathForRow:(NSInteger)i inSection:0]] withRowAnimation:UITableViewRowAnimationAutomatic];
        [t reloadSections:[NSIndexSet indexSetWithIndex:0] withRowAnimation:m.count ? UITableViewRowAnimationNone : UITableViewRowAnimationFade];
    }]];
    [self presentViewController:a animated:YES completion:nil];
}
@end

static void Orb_restorePrefs(UIViewController *self, SEL _cmd) {
    gSettingsVC = self;
    [self.navigationController pushViewController:[OrbBackupsViewController new] animated:YES];
}

static void OrbDoReset(UIViewController *self) {
    for (NSString *k in OrbCurrentPrefs())
        CFPreferencesSetValue((__bridge CFStringRef)k, NULL, Orb_DOMAIN, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    CFPreferencesSynchronize(Orb_DOMAIN, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.stefanncm.orbit/prefs.changed"), NULL, NULL, true);
    if ([self respondsToSelector:NSSelectorFromString(@"reloadSpecifiers")])
        ((void (*)(id, SEL))objc_msgSend)(self, NSSelectorFromString(@"reloadSpecifiers"));
    OrbAskUserspaceReboot(self, @"Settings Reset", @"All switches are off and every option is back to its default. Do a userspace reboot now so everything takes effect?");
}

static void Orb_resetPrefs(UIViewController *self, SEL _cmd) {
    if (!OrbCurrentPrefs().count) { OrbAlert(self, @"Reset", @"Everything is already at the default settings."); return; }
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Reset All Settings"
        message:@"Turn every switch off and set every option back to its default? This can't be undone unless you have a backup."
        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"Reset" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) { OrbDoReset(self); }]];
    [self presentViewController:a animated:YES completion:nil];
}

static void Orb_userspaceReboot(UIViewController *self, SEL _cmd) {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Userspace Reboot"
        message:@"Do a userspace reboot now? All apps will close and the jailbreak stays active." preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"Reboot" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) { OrbUserspaceReboot(self); }]];
    [self presentViewController:a animated:YES completion:nil];
}

static void Orb_viewDidLoad(UIViewController *self, SEL _cmd) {
    if (sSuperViewDidLoad) ((void (*)(id, SEL))sSuperViewDidLoad)(self, _cmd);
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Respring"
                                                                              style:UIBarButtonItemStylePlain
                                                                             target:self
                                                                             action:NSSelectorFromString(@"respring")];
}

static IMP sSuperCellForRow;
static UITableViewCell *Orb_cellForRow(id self, SEL _cmd, UITableView *tv, NSIndexPath *ip) {
    UITableViewCell *c = ((UITableViewCell *(*)(id, SEL, id, id))sSuperCellForRow)(self, _cmd, tv, ip);
    if ([c.textLabel.text isEqualToString:@"Reset All Settings"]) c.textLabel.textColor = UIColor.systemRedColor;
    return c;
}

// --- Tab order (WhatsApp and Phone) ---
// Drag-to-reorder list; saved as an array of tab keys under prefKey, picked up by the app on its next launch.
@interface OrbTabOrderController : UITableViewController
@property (nonatomic, copy) NSString *prefKey, *appName;
@property (nonatomic, copy) NSArray<NSString *> *keys;
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *names;
@property (nonatomic, strong) NSMutableArray<NSString *> *order;
@end
@implementation OrbTabOrderController
- (instancetype)init { return [super initWithStyle:UITableViewStyleInsetGrouped]; }
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Tab Order";
    CFPreferencesAppSynchronize(Orb_DOMAIN);
    NSArray *saved = (__bridge_transfer NSArray *)CFPreferencesCopyAppValue((__bridge CFStringRef)self.prefKey, Orb_DOMAIN);
    NSMutableArray *o = [NSMutableArray array];
    if ([saved isKindOfClass:NSArray.class]) for (id k in saved) if ([self.keys containsObject:k] && ![o containsObject:k]) [o addObject:k];
    for (NSString *k in self.keys) if (![o containsObject:k]) [o addObject:k];
    self.order = o;
    self.tableView.editing = YES;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Reset" style:UIBarButtonItemStylePlain target:self action:@selector(resetOrder)];
}
- (void)notify {
    CFPreferencesAppSynchronize(Orb_DOMAIN);
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.stefanncm.orbit/prefs.changed"), NULL, NULL, true);
}
- (void)save { CFPreferencesSetAppValue((__bridge CFStringRef)self.prefKey, (__bridge CFArrayRef)self.order, Orb_DOMAIN); [self notify]; }
- (void)resetOrder {
    self.order = [self.keys mutableCopy];
    CFPreferencesSetAppValue((__bridge CFStringRef)self.prefKey, NULL, Orb_DOMAIN);
    [self notify];
    [self.tableView reloadData];
}
- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s { return (NSInteger)self.order.count; }
- (NSString *)tableView:(UITableView *)t titleForFooterInSection:(NSInteger)s {
    return [NSString stringWithFormat:@"Drag the tabs into the order you want, left to right. Hidden tabs keep their place for when you show them again. Close %@ from the App Switcher and reopen it to apply.", self.appName];
}
- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    c.textLabel.text = self.names[self.order[ip.row]] ?: self.order[ip.row];
    c.showsReorderControl = YES;
    return c;
}
- (UITableViewCellEditingStyle)tableView:(UITableView *)t editingStyleForRowAtIndexPath:(NSIndexPath *)ip { return UITableViewCellEditingStyleNone; }
- (BOOL)tableView:(UITableView *)t shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)ip { return NO; }
- (BOOL)tableView:(UITableView *)t canMoveRowAtIndexPath:(NSIndexPath *)ip { return YES; }
- (void)tableView:(UITableView *)t moveRowAtIndexPath:(NSIndexPath *)from toIndexPath:(NSIndexPath *)to {
    NSString *k = self.order[from.row];
    [self.order removeObjectAtIndex:from.row];
    [self.order insertObject:k atIndex:to.row];
    [self save];
}
@end
static void Orb_showWATabOrder(UIViewController *self, SEL _cmd) {
    OrbTabOrderController *c = [OrbTabOrderController new];
    c.prefKey = @"waTabOrder"; c.appName = @"WhatsApp";
    c.keys = @[@"chats", @"updates", @"communities", @"calls", @"you"];
    c.names = @{@"chats": @"Chats", @"updates": @"Updates", @"communities": @"Communities", @"calls": @"Calls", @"you": @"You"};
    [self.navigationController pushViewController:c animated:YES];
}
static void Orb_showPhoneTabOrder(UIViewController *self, SEL _cmd) {
    OrbTabOrderController *c = [OrbTabOrderController new];
    c.prefKey = @"phoneTabOrder"; c.appName = @"the Phone app";
    c.keys = @[@"favorites", @"recents", @"contacts", @"keypad", @"voicemail"];
    c.names = @{@"favorites": @"Favorites", @"recents": @"Recents", @"contacts": @"Contacts", @"keypad": @"Keypad", @"voicemail": @"Voicemail"};
    [self.navigationController pushViewController:c animated:YES];
}


// --- Audio: apps that may still pause the music ---
// Same default list as the tweak (Tweak.m OrbDefaultAudioPlayers)
static NSArray<NSString *> *OrbDefaultAudioPlayers(void) {
    return @[@"com.apple.Music", @"com.apple.podcasts", @"com.apple.mobilephone", @"com.apple.facetime", @"com.apple.MobileSMS", @"com.apple.VoiceMemos",
             @"com.apple.tv", @"com.apple.mobilesafari", @"com.apple.iBooks",
             @"com.google.ios.youtube", @"com.google.ios.youtubemusic", @"com.google.ios.youtubekids",
             @"com.spotify.client", @"com.soundcloud.TouchApp", @"com.aspiro.TIDAL", @"com.deezer.Deezer",
             @"com.amazon.mp3.AppStore", @"com.audible.iphone", @"com.shazam.Shazam",
             @"com.netflix.Netflix", @"com.amazon.aiv.AIVApp", @"com.disney.disneyplus", @"com.wbd.stream", @"com.hbo.hbonow",
             @"tv.twitch", @"org.videolan.vlc-ios", @"com.firecore.infuse", @"com.plexapp.plex", @"com.google.chrome.ios",
             @"com.zhiliaoapp.musically", @"com.burbn.instagram", @"com.facebook.Facebook", @"com.atebits.Tweetie2",
             @"net.whatsapp.WhatsApp", @"ph.telegra.Telegraph", @"com.facebook.Messenger", @"com.hammerandchisel.discord",
             @"com.skype.skype", @"us.zoom.videomeetings", @"com.microsoft.skype.teams"];
}
@interface OrbAudioPlayersController : UITableViewController <UISearchResultsUpdating>
@property (nonatomic, strong) NSArray<NSDictionary *> *apps, *shown;   // {id, name}
@property (nonatomic, strong) NSMutableSet<NSString *> *players;
@property (nonatomic, strong) UISearchController *search;
@end
@implementation OrbAudioPlayersController
- (instancetype)init { return [super initWithStyle:UITableViewStyleInsetGrouped]; }
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Players";
    CFPreferencesAppSynchronize(Orb_DOMAIN);
    NSArray *saved = (__bridge_transfer NSArray *)CFPreferencesCopyAppValue(CFSTR("audioPlayers"), Orb_DOMAIN);
    self.players = [NSMutableSet setWithArray:[saved isKindOfClass:NSArray.class] ? saved : OrbDefaultAudioPlayers()];
    NSMutableArray *apps = [NSMutableArray array];
    Class ws = objc_getClass("LSApplicationWorkspace");
    id w = ws ? ((id (*)(id, SEL))objc_msgSend)(ws, NSSelectorFromString(@"defaultWorkspace")) : nil;
    NSArray *all = [w respondsToSelector:NSSelectorFromString(@"allInstalledApplications")] ? ((id (*)(id, SEL))objc_msgSend)(w, NSSelectorFromString(@"allInstalledApplications")) : @[];
    for (id a in all) {
        NSString *bid = [a respondsToSelector:NSSelectorFromString(@"applicationIdentifier")] ? [a valueForKey:@"applicationIdentifier"] : nil;
        NSString *type = [a respondsToSelector:NSSelectorFromString(@"applicationType")] ? [a valueForKey:@"applicationType"] : nil;
        if (!bid.length) continue;
        NSArray *tags = [a respondsToSelector:NSSelectorFromString(@"appTags")] ? [a valueForKey:@"appTags"] : nil;
        if ([tags containsObject:@"hidden"]) continue;
        if (![type isEqualToString:@"User"] && ![type isEqualToString:@"System"]) continue;
        NSString *name = [a respondsToSelector:NSSelectorFromString(@"localizedName")] ? [a valueForKey:@"localizedName"] : nil;
        [apps addObject:@{@"id": bid, @"name": name.length ? name : bid}];
    }
    [apps sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]]; }];
    self.apps = self.shown = apps;
    self.search = [[UISearchController alloc] initWithSearchResultsController:nil];
    self.search.searchResultsUpdater = self;
    self.search.obscuresBackgroundDuringPresentation = NO;
    self.navigationItem.searchController = self.search;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Reset" style:UIBarButtonItemStylePlain target:self action:@selector(resetList)];
}
- (void)updateSearchResultsForSearchController:(UISearchController *)sc {
    NSString *q = sc.searchBar.text;
    self.shown = q.length ? [self.apps filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"name CONTAINS[cd] %@ OR id CONTAINS[cd] %@", q, q]] : self.apps;
    [self.tableView reloadData];
}
- (void)save {
    CFPreferencesSetAppValue(CFSTR("audioPlayers"), (__bridge CFArrayRef)self.players.allObjects, Orb_DOMAIN);
    CFPreferencesAppSynchronize(Orb_DOMAIN);
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.stefanncm.orbit/prefs.changed"), NULL, NULL, true);
}
- (void)resetList {
    self.players = [NSMutableSet setWithArray:OrbDefaultAudioPlayers()];
    CFPreferencesSetAppValue(CFSTR("audioPlayers"), NULL, Orb_DOMAIN);
    CFPreferencesAppSynchronize(Orb_DOMAIN);
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFSTR("com.stefanncm.orbit/prefs.changed"), NULL, NULL, true);
    [self.tableView reloadData];
}
- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s { return (NSInteger)self.shown.count; }
- (NSString *)tableView:(UITableView *)t titleForFooterInSection:(NSInteger)s {
    return @"Checked apps can pause your music as usual: music and video players, and apps with voice messages or calls. Every other app (games, ads) keeps your music playing. Close an app from the App Switcher and reopen it after changing it here.";
}
- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *c = [t dequeueReusableCellWithIdentifier:@"app"] ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"app"];
    NSDictionary *a = self.shown[ip.row];
    c.textLabel.text = a[@"name"];
    c.detailTextLabel.text = a[@"id"];
    c.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    UIImage *icon = nil;
    SEL iconSel = NSSelectorFromString(@"_applicationIconImageForBundleIdentifier:format:scale:");
    if ([UIImage respondsToSelector:iconSel])
        icon = ((UIImage *(*)(id, SEL, NSString *, int, CGFloat))objc_msgSend)(UIImage.class, iconSel, a[@"id"], 0, UIScreen.mainScreen.scale);
    c.imageView.image = icon;
    c.accessoryType = [self.players containsObject:a[@"id"]] ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return c;
}
- (void)tableView:(UITableView *)t didSelectRowAtIndexPath:(NSIndexPath *)ip {
    NSString *bid = self.shown[ip.row][@"id"];
    if ([self.players containsObject:bid]) [self.players removeObject:bid]; else [self.players addObject:bid];
    [self save];
    [t reloadRowsAtIndexPaths:@[ip] withRowAnimation:UITableViewRowAnimationNone];
    [t deselectRowAtIndexPath:ip animated:YES];
}
@end
static void Orb_showAudioPlayers(UIViewController *self, SEL _cmd) {
    [self.navigationController pushViewController:[OrbAudioPlayersController new] animated:YES];
}

static void OrbMakeClass(const char *name, Class base) {
    if (objc_getClass(name)) return;
    Class c = objc_allocateClassPair(base, name, 0);
    class_addMethod(c, NSSelectorFromString(@"specifiers"), (IMP)Orb_specifiers, "@@:");
    class_addMethod(c, NSSelectorFromString(@"bundle"), (IMP)Orb_bundle, "@@:");
    class_addMethod(c, @selector(viewDidLoad), (IMP)Orb_viewDidLoad, "v@:");
    class_addMethod(c, NSSelectorFromString(@"respring"), (IMP)Orb_respring, "v@:");
    class_addMethod(c, NSSelectorFromString(@"backupPrefs"), (IMP)Orb_backupPrefs, "v@:");
    class_addMethod(c, NSSelectorFromString(@"restorePrefs"), (IMP)Orb_restorePrefs, "v@:");
    class_addMethod(c, NSSelectorFromString(@"resetPrefs"), (IMP)Orb_resetPrefs, "v@:");
    class_addMethod(c, NSSelectorFromString(@"userspaceReboot"), (IMP)Orb_userspaceReboot, "v@:");
    class_addMethod(c, NSSelectorFromString(@"showWATabOrder"), (IMP)Orb_showWATabOrder, "v@:");
    class_addMethod(c, NSSelectorFromString(@"showPhoneTabOrder"), (IMP)Orb_showPhoneTabOrder, "v@:");
    class_addMethod(c, NSSelectorFromString(@"showAudioPlayers"), (IMP)Orb_showAudioPlayers, "v@:");
    if (sSuperCellForRow) class_addMethod(c, @selector(tableView:cellForRowAtIndexPath:), (IMP)Orb_cellForRow, "@@:@@");
    objc_registerClassPair(c);
}

__attribute__((constructor)) static void OrbRegisterController(void) {
    Class base = objc_getClass("PSListController");
    if (!base) return;
    sSuperViewDidLoad = class_getMethodImplementation(base, @selector(viewDidLoad));
    if (class_getInstanceMethod(base, @selector(tableView:cellForRowAtIndexPath:)))
        sSuperCellForRow = class_getMethodImplementation(base, @selector(tableView:cellForRowAtIndexPath:));
    OrbMakeClass("OrbRootListController", base);
    OrbMakeClass("OrbSubListController", base);
}
