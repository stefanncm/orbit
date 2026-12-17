// Orbit - Copyright (C) 2026 stefanncm
// Licensed under the GNU General Public License v3.0 or later. See LICENSE.

// OrbitCamera: blocks the camera shutter sound inside the background camera services
// (cameracaptured, mediaserverd). Foundation + AudioToolbox only, no UIKit.
#import <Foundation/Foundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <dlfcn.h>
#import <substrate.h>

static BOOL gBlock;

// Jailbreak root from where this dylib was loaded from:
// RootHide .../.jbroot-XXXX/..., rootless /var/jb/... (or its real /private/preboot/... path).
static NSString *MirrorPath(void) {
    static NSString *path;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Dl_info info;
        if (!dladdr((const void *)&MirrorPath, &info) || !info.dli_fname) return;
        NSString *dylib = @(info.dli_fname), *root = nil;
        NSRange r = [dylib rangeOfString:@"/.jbroot-"];
        if (r.location != NSNotFound) {
            NSRange end = [dylib rangeOfString:@"/" options:0 range:NSMakeRange(r.location + 1, dylib.length - r.location - 1)];
            root = end.location != NSNotFound ? [dylib substringToIndex:end.location] : dylib;
        } else {
            for (NSString *marker in @[@"/usr/lib/TweakInject/", @"/Library/MobileSubstrate/", @"/usr/lib/"]) {
                NSRange m = [dylib rangeOfString:marker];
                if (m.location != NSNotFound) { root = [dylib substringToIndex:m.location]; break; }
            }
            if (!root.length) root = @"/var/jb";
        }
        path = [root stringByAppendingPathComponent:@"var/mobile/Library/Preferences/com.stefanncm.orbit.plist"];
    });
    return path;
}

static void LoadPref(void) {
    NSDictionary *d = MirrorPath() ? [NSDictionary dictionaryWithContentsOfFile:MirrorPath()] : nil;
    id v = d[@"disableCameraShutter"];
    if (!v) {
        CFPreferencesAppSynchronize(CFSTR("com.stefanncm.orbit"));
        v = (__bridge_transfer id)CFPreferencesCopyAppValue(CFSTR("disableCameraShutter"), CFSTR("com.stefanncm.orbit"));
    }
    gBlock = [v respondsToSelector:@selector(boolValue)] && [v boolValue];
    // master switch (Orbit -> Enabled)
    id master = d[@"tweakEnabled"];
    if (!d) {
        CFPreferencesAppSynchronize(CFSTR("com.stefanncm.orbit"));
        master = (__bridge_transfer id)CFPreferencesCopyAppValue(CFSTR("tweakEnabled"), CFSTR("com.stefanncm.orbit"));
    }
    if ([master respondsToSelector:@selector(boolValue)] && ![master boolValue]) gBlock = NO;
}

// photo 1108, video start/stop 1117 / 1118 / 1119
static BOOL IsShutter(SystemSoundID sid) { return gBlock && (sid == 1108 || sid == 1117 || sid == 1118 || sid == 1119); }

static void (*orig_Play)(SystemSoundID);
static void new_Play(SystemSoundID sid) { if (IsShutter(sid)) return; orig_Play(sid); }
static void (*orig_PlayCompletion)(SystemSoundID, void (^)(void));
static void new_PlayCompletion(SystemSoundID sid, void (^done)(void)) { if (IsShutter(sid)) { if (done) done(); return; } orig_PlayCompletion(sid, done); }
static void (*orig_PlayOptions)(SystemSoundID, CFDictionaryRef, void (^)(void));
static void new_PlayOptions(SystemSoundID sid, CFDictionaryRef o, void (^done)(void)) { if (IsShutter(sid)) { if (done) done(); return; } orig_PlayOptions(sid, o, done); }
static void (*orig_AlertOptions)(SystemSoundID, CFDictionaryRef, void (^)(void));
static void new_AlertOptions(SystemSoundID sid, CFDictionaryRef o, void (^done)(void)) { if (IsShutter(sid)) { if (done) done(); return; } orig_AlertOptions(sid, o, done); }

static void PrefsChanged(CFNotificationCenterRef c, void *o, CFStringRef n, const void *obj, CFDictionaryRef u) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{ LoadPref(); });
}

__attribute__((constructor)) static void OrbitCameraInit(void) {
    @autoreleasepool {
        if (@available(iOS 15.0, *)) {} else return;   // iOS 15, 16 and 17
        LoadPref();
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, PrefsChanged,
                                        CFSTR("com.stefanncm.orbit/prefs.changed"), NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
        MSHookFunction((void *)AudioServicesPlaySystemSound, (void *)new_Play, (void **)&orig_Play);
        MSHookFunction((void *)AudioServicesPlaySystemSoundWithCompletion, (void *)new_PlayCompletion, (void **)&orig_PlayCompletion);
        void *opts = dlsym(RTLD_DEFAULT, "AudioServicesPlaySystemSoundWithOptions");
        if (opts) MSHookFunction(opts, (void *)new_PlayOptions, (void **)&orig_PlayOptions);
        void *alert = dlsym(RTLD_DEFAULT, "AudioServicesPlayAlertSoundWithOptions");
        if (alert) MSHookFunction(alert, (void *)new_AlertOptions, (void **)&orig_AlertOptions);
    }
}
