// OrbitWeb - part of Orbit's "Keep Music Playing" (Settings > Orbit > Audio).
// Web ads play their video in WebKit's own processes (com.apple.WebKit.GPU / WebContent), not in the
// game. Those processes don't load UIKit, so Orbit.dylib never reaches them; this small dylib does.
// SpringBoard publishes, through the notify state of "com.stefanncm.orbit.webmix", whether the app on
// screen wants its audio mixed (2 = a game or other App Store app). Only then does WebKit's audio here
// stop interrupting other audio. Each step is reported back to SpringBoard (Orbit-SpringBoard.txt).
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <mach-o/dyld.h>
#import <dlfcn.h>
#import <substrate.h>
#include <notify.h>

static NSString *gKind;          // GPU or WebContent
static int gToken = -1;

static BOOL MixWanted(void) {
    if (gToken < 0 && notify_register_check("com.stefanncm.orbit.webmix", &gToken) != NOTIFY_STATUS_OK) { gToken = -1; return NO; }
    uint64_t v = 0; notify_get_state(gToken, &v);
    return v == 2;
}
// 0 loaded, 1 sets its audio, 2 Orbit made it mix, 3 starts audio
static void Event(int e) { notify_post([NSString stringWithFormat:@"com.stefanncm.orbit.ext.%@.%d", gKind, e].UTF8String); }

static void Adjust(NSString * __strong *cat, NSString *mode, NSUInteger *opts) {
    if (!MixWanted() || !*cat) return;
    if ([*cat isEqualToString:@"AVAudioSessionCategoryRecord"]) return;
    if ([mode isEqualToString:@"AVAudioSessionModeVoiceChat"] || [mode isEqualToString:@"AVAudioSessionModeVideoChat"]) return;
    if ([*cat isEqualToString:@"AVAudioSessionCategorySoloAmbient"]) *cat = @"AVAudioSessionCategoryAmbient";
    else if (opts && ![*cat isEqualToString:@"AVAudioSessionCategoryAmbient"]) *opts |= 1; // MixWithOthers
}
static BOOL (*orig_setCatModeOpts)(id, SEL, NSString *, NSString *, NSUInteger, NSError **);
static void FixSession(id s) {
    if (!s || !orig_setCatModeOpts || !MixWanted()) return;
    NSString *cat = [s valueForKey:@"category"], *mode = [s valueForKey:@"mode"];
    NSUInteger o = [[s valueForKey:@"categoryOptions"] unsignedIntegerValue], o2 = o;
    NSString *cat2 = cat;
    Adjust(&cat2, mode, &o2);
    if ([cat2 isEqualToString:cat] && o2 == o) return;
    orig_setCatModeOpts(s, @selector(setCategory:mode:options:error:), cat2, mode ?: @"AVAudioSessionModeDefault", o2, NULL);
    Event(2);
}
static id Shared(void) { Class c = objc_getClass("AVAudioSession"); return c ? ((id (*)(id, SEL))objc_msgSend)(c, @selector(sharedInstance)) : nil; }

static BOOL (*orig_setCat)(id, SEL, NSString *, NSError **);
static BOOL (*orig_setCatOpts)(id, SEL, NSString *, NSUInteger, NSError **);
static BOOL (*orig_setCatPolicy)(id, SEL, NSString *, NSString *, NSUInteger, NSUInteger, NSError **);
static BOOL new_setCat(id self, SEL _cmd, NSString *cat, NSError **err) {
    Event(1);
    if (MixWanted() && orig_setCatOpts && cat && ![cat isEqualToString:@"AVAudioSessionCategoryAmbient"] && ![cat isEqualToString:@"AVAudioSessionCategorySoloAmbient"] && ![cat isEqualToString:@"AVAudioSessionCategoryRecord"]) {
        NSUInteger o = 0; Adjust(&cat, nil, &o); Event(2);
        return orig_setCatOpts(self, @selector(setCategory:withOptions:error:), cat, o, err);
    }
    Adjust(&cat, nil, NULL);
    return orig_setCat(self, _cmd, cat, err);
}
static BOOL new_setCatOpts(id self, SEL _cmd, NSString *cat, NSUInteger o, NSError **err) {
    Event(1); NSUInteger before = o; Adjust(&cat, nil, &o); if (o != before) Event(2);
    return orig_setCatOpts(self, _cmd, cat, o, err);
}
static BOOL new_setCatModeOpts(id self, SEL _cmd, NSString *cat, NSString *mode, NSUInteger o, NSError **err) {
    Event(1); NSUInteger before = o; Adjust(&cat, mode, &o); if (o != before) Event(2);
    return orig_setCatModeOpts(self, _cmd, cat, mode, o, err);
}
static BOOL new_setCatPolicy(id self, SEL _cmd, NSString *cat, NSString *mode, NSUInteger policy, NSUInteger o, NSError **err) {
    Event(1); NSUInteger before = o; Adjust(&cat, mode, &o); if (o != before) Event(2);
    return orig_setCatPolicy(self, _cmd, cat, mode, policy, o, err);
}
static BOOL (*orig_setActive)(id, SEL, BOOL, NSError **);
static BOOL new_setActive(id self, SEL _cmd, BOOL a, NSError **err) { if (a) { Event(3); FixSession(self); } return orig_setActive(self, _cmd, a, err); }
static BOOL (*orig_setActiveOpts)(id, SEL, BOOL, NSUInteger, NSError **);
static BOOL new_setActiveOpts(id self, SEL _cmd, BOOL a, NSUInteger o, NSError **err) { if (a) { Event(3); FixSession(self); } return orig_setActiveOpts(self, _cmd, a, o, err); }
// A player starts the session by itself, without setActive: check first
static void (*orig_play)(id, SEL);
static void new_play(id self, SEL _cmd) { FixSession(Shared()); orig_play(self, _cmd); }
static void (*orig_setRate)(id, SEL, float);
static void new_setRate(id self, SEL _cmd, float r) { if (r != 0) FixSession(Shared()); orig_setRate(self, _cmd, r); }

static void H(const char *cls, SEL sel, IMP imp, IMP *orig) {
    Class c = objc_getClass(cls);
    if (c && class_getInstanceMethod(c, sel)) MSHookMessageEx(c, sel, imp, orig);
}
static void TryHook(void) {
    static BOOL session, player;
    if (!session && objc_getClass("AVAudioSession")) {
        session = YES;
        H("AVAudioSession", @selector(setCategory:mode:options:error:), (IMP)new_setCatModeOpts, (IMP *)&orig_setCatModeOpts);
        H("AVAudioSession", @selector(setCategory:error:), (IMP)new_setCat, (IMP *)&orig_setCat);
        H("AVAudioSession", @selector(setCategory:withOptions:error:), (IMP)new_setCatOpts, (IMP *)&orig_setCatOpts);
        H("AVAudioSession", @selector(setCategory:mode:routeSharingPolicy:options:error:), (IMP)new_setCatPolicy, (IMP *)&orig_setCatPolicy);
        H("AVAudioSession", @selector(setActive:error:), (IMP)new_setActive, (IMP *)&orig_setActive);
        H("AVAudioSession", @selector(setActive:withOptions:error:), (IMP)new_setActiveOpts, (IMP *)&orig_setActiveOpts);
    }
    if (!player && objc_getClass("AVPlayer")) {
        player = YES;
        H("AVPlayer", @selector(play), (IMP)new_play, (IMP *)&orig_play);
        H("AVPlayer", @selector(setRate:), (IMP)new_setRate, (IMP *)&orig_setRate);
    }
}
// WebKit loads AVFoundation only when it first needs it
static void ImageAdded(const struct mach_header *mh, intptr_t slide) {
    Dl_info info;
    if (!dladdr(mh, &info) || !info.dli_fname) return;
    if (!strstr(info.dli_fname, "AVFAudio") && !strstr(info.dli_fname, "AVFoundation")) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ TryHook(); });
}

__attribute__((constructor)) static void OrbitWebInit(void) {
    @autoreleasepool {
        if (@available(iOS 15.0, *)) {} else return;
        // only loaded into WebKit's processes (OrbitWeb.plist); the name only decides how it is reported
        NSString *exe = NSProcessInfo.processInfo.processName;
        gKind = [exe containsString:@"GPU"] ? @"GPU" : [exe containsString:@"WebContent"] ? @"WebContent" : @"Other";
        Event(0);
        TryHook();
        _dyld_register_func_for_add_image(ImageAdded);
    }
}
