#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import "fishhook.h"
#include <time.h>
#include <atomic>
#include <stdint.h>
#include <string.h>
typedef OSStatus (*AMAudioOutputUnitStartFn)(AudioUnit);
typedef OSStatus (*AMAudioUnitSetPropertyFn)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, const void *, UInt32);
#import <dlfcn.h>
#import <stdarg.h>
#import <objc/runtime.h>
#import <objc/message.h>

static NSMutableString *gLog;
static NSMutableArray *gObservers;
static NSMutableSet *gHookedMethods;

static void AMLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    @synchronized (gLog) {
        [gLog appendFormat:@"%@\n", line];
    }
    NSLog(@"[AutoMixDiagnostics] %@", line);
}

static NSString *AMPointer(const char *name) {
    void *p = dlsym(RTLD_DEFAULT, name);
    return p ? [NSString stringWithFormat:@"FOUND %p", p] : @"NOT FOUND";
}

static UIWindow *AMKeyWindow(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (scene.activationState != UISceneActivationStateForegroundActive ||
            ![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.isKeyWindow) return window;
        }
    }
    return UIApplication.sharedApplication.windows.firstObject;
}


static std::atomic<uint64_t> gAURenderCalls{0};
static std::atomic<uint64_t> gAURenderNormal{0};
static std::atomic<uint64_t> gAURenderSkip{0};
static std::atomic<uint64_t> gAUStartCalls{0};
static std::atomic<uint64_t> gAUStartNormal{0};
static std::atomic<uint64_t> gAUStartSkip{0};
static std::atomic<uint64_t> gAUSetPropertyCalls{0};
static std::atomic<uint64_t> gAUSetRenderCallbackCalls{0};
static std::atomic<uintptr_t> gNormalUnits[64]{};
static std::atomic<uintptr_t> gSkipUnits[64]{};
static std::atomic<uint64_t> gSkipUntilEpoch{0};
static std::atomic<unsigned> gTapLifecycleEvents{0};
static std::atomic<unsigned> gTapOutputEvents{0};
static std::atomic<unsigned> gAVPlayerEvents{0};
static std::atomic<uint64_t> gUniqueRenderSignatures[256]{};
static AMAudioOutputUnitStartFn gOrigAudioOutputUnitStart = NULL;
static AMAudioUnitSetPropertyFn gOrigAudioUnitSetProperty = NULL;

static BOOL AMInSkipWindow(void) {
    return (uint64_t)time(NULL) <= gSkipUntilEpoch.load(std::memory_order_relaxed);
}
static void AMMarkTrackSkip(void) {
    gSkipUntilEpoch.store((uint64_t)time(NULL) + 15, std::memory_order_relaxed);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        AMLog(@"AUDIO PHASE: track-skip window started (15 seconds)");
    });
}
static void AMRememberUnit(std::atomic<uintptr_t> *slots, AudioUnit unit) {
    uintptr_t value=(uintptr_t)unit;
    if (!value) return;
    for (unsigned i=0;i<64;i++) {
        uintptr_t seen=slots[i].load(std::memory_order_relaxed);
        if (seen==value) return;
        if (seen==0 && slots[i].compare_exchange_strong(seen, value, std::memory_order_relaxed, std::memory_order_relaxed)) return;
    }
}
static NSString *AMUnitList(std::atomic<uintptr_t> *slots) {
    NSMutableArray *items=[NSMutableArray array];
    for(unsigned i=0;i<64;i++){ uintptr_t p=slots[i].load(std::memory_order_relaxed); if(p)[items addObject:[NSString stringWithFormat:@"%p",(void *)p]]; }
    return items.count ? [items componentsJoinedByString:@", "] : @"<none>";
}

static void AMLogAudioUnitFormats(AudioUnit unit, UInt32 bus, BOOL skip) {
    const AudioUnitScope scopes[2] = { kAudioUnitScope_Input, kAudioUnitScope_Output };
    const char *names[2] = { "INPUT", "OUTPUT" };
    for (unsigned i=0; i<2; i++) {
        AudioStreamBasicDescription asbd = {};
        UInt32 size = sizeof(asbd);
        OSStatus status = AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, scopes[i], bus, &asbd, &size);
        if (status == noErr) AMLog(@"AudioUnit format unit=%p scope=%s bus=%u phase=%@ sampleRate=%.1f formatID=0x%08x flags=0x%08x bytesPerFrame=%u channelsPerFrame=%u bitsPerChannel=%u", unit, names[i], bus, skip?@"TRACK_SKIP":@"NORMAL", asbd.mSampleRate, (unsigned)asbd.mFormatID, (unsigned)asbd.mFormatFlags, (unsigned)asbd.mBytesPerFrame, (unsigned)asbd.mChannelsPerFrame, (unsigned)asbd.mBitsPerChannel);
        else AMLog(@"AudioUnit format unavailable unit=%p scope=%s bus=%u status=%d phase=%@", unit, names[i], bus, (int)status, skip?@"TRACK_SKIP":@"NORMAL");
    }
}

// Called by the existing AudioUnitRender interpose after the host render returns.
// Only aggregate counters and first-seen signatures are recorded on the audio thread.
extern "C" void AMRecordAudioUnitRender(AudioUnit unit, UInt32 bus, UInt32 frames, AudioBufferList *buffers) {
    BOOL skip=AMInSkipWindow();
    gAURenderCalls.fetch_add(1,std::memory_order_relaxed);
    (skip?gAURenderSkip:gAURenderNormal).fetch_add(1,std::memory_order_relaxed);
    AMRememberUnit(skip?gSkipUnits:gNormalUnits,unit);
    UInt32 count=buffers?buffers->mNumberBuffers:0, channels=0, bytes=0;
    if(buffers) for(UInt32 i=0;i<count && i<8;i++){ channels += buffers->mBuffers[i].mNumberChannels; bytes += buffers->mBuffers[i].mDataByteSize; }
    uint64_t h=((uint64_t)(uintptr_t)unit>>4) ^ ((uint64_t)bus<<48) ^ ((uint64_t)frames<<16) ^ ((uint64_t)count<<8) ^ channels ^ ((uint64_t)bytes<<1);
    if(!h) h=1;
    for(unsigned i=0;i<256;i++){
        uint64_t seen=gUniqueRenderSignatures[i].load(std::memory_order_relaxed);
        if(seen==h) return;
        if(seen==0 && gUniqueRenderSignatures[i].compare_exchange_strong(seen,h,std::memory_order_relaxed,std::memory_order_relaxed)){
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0), ^{
                AMLog(@"AudioUnitRender unique signature unit=%p bus=%u frames=%u buffers=%u channelsTotal=%u bytesTotal=%u phase=%@",
                      unit,bus,frames,count,channels,bytes,skip?@"TRACK_SKIP":@"NORMAL");
                AMLogAudioUnitFormats(unit,bus,skip);
            });
            return;
        }
    }
}
static OSStatus AMHookAudioOutputUnitStart(AudioUnit unit) {
    BOOL skip=AMInSkipWindow();
    gAUStartCalls.fetch_add(1,std::memory_order_relaxed);
    (skip?gAUStartSkip:gAUStartNormal).fetch_add(1,std::memory_order_relaxed);
    AMRememberUnit(skip?gSkipUnits:gNormalUnits,unit);
    return gOrigAudioOutputUnitStart ? gOrigAudioOutputUnitStart(unit) : noErr;
}
static OSStatus AMHookAudioUnitSetProperty(AudioUnit unit, AudioUnitPropertyID property,
    AudioUnitScope scope, AudioUnitElement element, const void *data, UInt32 size) {
    gAUSetPropertyCalls.fetch_add(1,std::memory_order_relaxed);
    if(property==23) {
        gAUSetRenderCallbackCalls.fetch_add(1,std::memory_order_relaxed);
        AURenderCallbackStruct cb={0};
        if(data && size>=sizeof(cb)) memcpy(&cb,data,sizeof(cb));
        BOOL skip=AMInSkipWindow();
        AMRememberUnit(skip?gSkipUnits:gNormalUnits,unit);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0), ^{
            AMLog(@"AudioUnitSetProperty unit=%p property=%u (kAudioUnitProperty_SetRenderCallback) scope=%u element=%u size=%u callback=%p refCon=%p phase=%@",
                unit,(unsigned)property,(unsigned)scope,(unsigned)element,(unsigned)size,
                cb.inputProc,cb.inputProcRefCon,skip?@"TRACK_SKIP":@"NORMAL");
        });
    }
    return gOrigAudioUnitSetProperty ? gOrigAudioUnitSetProperty(unit,property,scope,element,data,size) : kAudio_ParamError;
}
static void AMInstallCoreAudioHooks(void) {
    struct rebinding r[2] = {
        {"AudioOutputUnitStart",(void *)AMHookAudioOutputUnitStart,(void **)&gOrigAudioOutputUnitStart},
        {"AudioUnitSetProperty",(void *)AMHookAudioUnitSetProperty,(void **)&gOrigAudioUnitSetProperty}
    };
    rebind_symbols(r,2);
}
static void AMAppendAudioSummary(void) {
    AMLog(@"========== CORE AUDIO SUMMARY ==========");
    AMLog(@"AudioUnitRender calls total=%llu normal=%llu trackSkip=%llu",
        gAURenderCalls.load(),gAURenderNormal.load(),gAURenderSkip.load());
    AMLog(@"AudioOutputUnitStart calls total=%llu normal=%llu trackSkip=%llu",
        gAUStartCalls.load(),gAUStartNormal.load(),gAUStartSkip.load());
    AMLog(@"AudioUnitSetProperty calls total=%llu; property-23 SetRenderCallback calls=%llu",
        gAUSetPropertyCalls.load(),gAUSetRenderCallbackCalls.load());
    AMLog(@"Unique AudioUnits NORMAL: %@",AMUnitList(gNormalUnits));
    AMLog(@"Unique AudioUnits TRACK_SKIP: %@",AMUnitList(gSkipUnits));
    AMLog(@"AVPlayer events=%u",gAVPlayerEvents.load());
    AMLog(@"BMAudioTap lifecycle events=%u output callback events=%u",gTapLifecycleEvents.load(),gTapOutputEvents.load());
    AMLog(@"========== END CORE AUDIO SUMMARY ==========");
}

static void AMShowLog(void) {
    AMAppendAudioSummary();
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *window = AMKeyWindow();
        UIViewController *root = window.rootViewController;
        while (root.presentedViewController) root = root.presentedViewController;
        if (!root) return;

        NSString *snapshot;
        @synchronized (gLog) { snapshot = [gLog copy]; }
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"AutoMix diagnostics"
            message:@"Copy this report and paste it into the chat. No playback controls are changed."
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"Copy report" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
            UIPasteboard.generalPasteboard.string = snapshot ?: @"No diagnostics collected.";
        }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"Close" style:UIAlertActionStyleCancel handler:nil]];
        [root presentViewController:alert animated:YES completion:nil];
    });
}

static void AMInstallButton(void) {
    UIWindow *window = AMKeyWindow();
    if (!window || [window viewWithTag:0xA170]) return;
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.tag = 0xA170;
    button.frame = CGRectMake(MAX(12, window.bounds.size.width - 72), 190, 58, 42);
    button.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.94];
    button.layer.cornerRadius = 12;
    button.layer.borderWidth = 1;
    button.layer.borderColor = UIColor.systemTealColor.CGColor;
    [button setTitle:@"LOG" forState:UIControlStateNormal];
    [button setTitleColor:UIColor.systemTealColor forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont boldSystemFontOfSize:13];
    [button addTarget:window.rootViewController action:@selector(am_showAutoMixDiagnosticLog)
       forControlEvents:UIControlEventTouchUpInside];
    [window addSubview:button];
}

// A small controller category gives the LOG button a stable action target.
@interface UIViewController (AMDiagnostics)
- (void)am_showAutoMixDiagnosticLog;
@end
@implementation UIViewController (AMDiagnostics)
- (void)am_showAutoMixDiagnosticLog { AMShowLog(); }
@end

static void AMCollectSnapshot(NSString *reason) {
    AMLog(@"--- snapshot: %@ ---", reason);
    NSBundle *bundle = NSBundle.mainBundle;
    AMLog(@"bundle=%@ version=%@ build=%@", bundle.bundleIdentifier,
          bundle.infoDictionary[@"CFBundleShortVersionString"],
          bundle.infoDictionary[@"CFBundleVersion"]);

    NSArray *symbols = @[
        @"SGAutoMixSupportedVersion", @"SGAutoMixEnabled",
        @"SGAutoMixUsesBeatMatching", @"SGAutoMixBlendSeconds",
        @"SGAutoMixPlayerAvailable", @"SGAutoMixApplyCurrentPlayback",
        @"SGAutoMixPlayerStateChanged", @"SGAutoMixSettingsChanged",
        @"SGAutoMixStatus", @"SGAutoMixLastTransition",
        @"SGAutoMixHasTransition", @"SGAutoMixConfiguration"
    ];
    for (NSString *symbol in symbols)
        AMLog(@"symbol %@: %@", symbol, AMPointer(symbol.UTF8String));

    NSArray *keys = @[
        @"spotifyglass.automix", @"spotifyglass.automix.savedPreferences",
        @"spotifyglass.automix.style", @"spotifyglass.automix.length",
        @"audioAutomix", @"audioCrossfade", @"audioCrossfadeTime"
    ];
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    for (NSString *key in keys) {
        id value = [defaults objectForKey:key];
        AMLog(@"defaults[%@]=%@", key, value ? [value description] : @"<unset>");
    }

    AVAudioSession *session = AVAudioSession.sharedInstance;
    AMLog(@"audioSession category=%@ mode=%@ sampleRate=%.1f outputLatency=%.4f",
          session.category, session.mode, session.sampleRate, session.outputLatency);
    for (AVAudioSessionPortDescription *port in session.currentRoute.outputs)
        AMLog(@"audioOutput=%@ type=%@", port.portName, port.portType);
}

static void AMObserveNotification(NSString *name) {
    id token = [NSNotificationCenter.defaultCenter
        addObserverForName:name object:nil queue:NSOperationQueue.mainQueue
        usingBlock:^(NSNotification *note) {
            AMLog(@"notification=%@ object=%@ userInfo=%@", name,
                  note.object ?: @"<nil>", note.userInfo ?: @{});
        }];
    if (token) [gObservers addObject:token];
}


// Passive probes for Taurus' BMAudioTap route. We only observe lifecycle and
// buffer descriptors; we never retain, modify, or replace the host audio data.

typedef struct {
    float *unusedBuffer;
    float *bufferA;
    uint64_t framesA;
    float *bufferB;
    uint64_t framesB;
    float *bufferC;
    uint64_t framesC;
    uint64_t trailingValue;
} AMBMAudioTapOutput;

static IMP gOrigTapFactoryCreate;
static IMP gOrigTapFactoryInit;
static IMP gOrigTapAudioTapGetter;
static IMP gOrigBetamaxEnableAudioTap;
static IMP gOrigPlayerSourceEnableAudioTap;
static IMP gOrigPlayerSourceSetShouldEnableAudioTap;
static IMP gOrigPlayerSourceShouldEnableAudioTap;
static IMP gOrigPlayerSourceUpdateAudioTapForPlayerItem;
static IMP gOrigPlayerSourceSetItemWaitingForAudioTap;
static IMP gOrigPlayerSourcePlayerItem;
static IMP gOrigPlayerSourceLoadPlayerItem;
static IMP gOrigPlayerSourceCurrentItemChanged;
static IMP gOrigPlayerSourceDidChangeItemStatus;
static IMP gOrigPlayerSourceItemContainer;
static IMP gOrigPlayerSourcePlayer;
static IMP gOrigBetamaxPlayerSource;
static IMP gOrigPlayerSourceInit;
static IMP gOrigBetamaxSetPlayerSource;

static IMP gOrigAVPlayerInitWithItem;
static IMP gOrigAVPlayerReplaceItem;
static IMP gOrigAVPlayerPlay;
static IMP gOrigAVPlayerPlayImmediately;
static IMP gOrigAVPlayerSetRate;
static NSString *AMItemDescription(id item) {
    if (!item) return @"<nil>";
    NSString *cls = NSStringFromClass([item class]);
    if ([item isKindOfClass:AVPlayerItem.class]) {
        AVPlayerItem *avItem = (AVPlayerItem *)item;
        return [NSString stringWithFormat:@"%@ status=%ld duration=%.3f",
            cls, (long)avItem.status, CMTimeGetSeconds(avItem.duration)];
    }
    return cls;
}

static void AMCountAVPlayerEvent(const char *kind, id player, id item) {
    unsigned n=gAVPlayerEvents.fetch_add(1,std::memory_order_relaxed)+1;
    if(n<=24) AMLog(@"AVPlayer event=%s count=%u player=%p item=%@",kind,n,player,AMItemDescription(item));
}

static id AMHookAVPlayerInitWithItem(id self, SEL cmd, id item) {
    AMCountAVPlayerEvent("initWithPlayerItem",self,item);
    id result = ((id (*)(id, SEL, id))gOrigAVPlayerInitWithItem)(self, cmd, item);
    
    return result;
}

static void AMHookAVPlayerReplaceItem(id self, SEL cmd, id item) {
    AMCountAVPlayerEvent("replaceCurrentItem",self,item);
    AMMarkTrackSkip();
    ((void (*)(id, SEL, id))gOrigAVPlayerReplaceItem)(self, cmd, item);
}

static void AMHookAVPlayerPlay(id self, SEL cmd) {
    id item = ((id (*)(id, SEL))objc_msgSend)(self, @selector(currentItem));
    AMCountAVPlayerEvent("play",self,item);
    ((void (*)(id, SEL))gOrigAVPlayerPlay)(self, cmd);
}

static void AMHookAVPlayerPlayImmediately(id self, SEL cmd, float rate) {
    id item = ((id (*)(id, SEL))objc_msgSend)(self, @selector(currentItem));
    AMCountAVPlayerEvent("playImmediatelyAtRate",self,item);
    ((void (*)(id, SEL, float))gOrigAVPlayerPlayImmediately)(self, cmd, rate);
}

static void AMHookAVPlayerSetRate(id self, SEL cmd, float rate) {
    id item = ((id (*)(id, SEL))objc_msgSend)(self, @selector(currentItem));
    AMCountAVPlayerEvent("setRate",self,item);
    ((void (*)(id, SEL, float))gOrigAVPlayerSetRate)(self, cmd, rate);
}

static void AMLogPlaybackClassInventory(void) {
    int count = objc_getClassList(NULL, 0);
    if (count <= 0) return;
    Class *classes = (Class *)calloc((size_t)count, sizeof(Class));
    int actual = objc_getClassList(classes, count);
    unsigned logged = 0;
    for (int i = 0; i < actual && logged < 100; i++) {
        NSString *name = NSStringFromClass(classes[i]);
        NSString *lower = name.lowercaseString;
        if ([lower containsString:@"multiplayer"] || [lower containsString:@"playerimpl"] ||
            [lower containsString:@"playback"] || [lower containsString:@"playersource"]) {
            AMLog(@"playback class inventory %@", name);
            logged++;
        }
    }
    AMLog(@"playback class inventory totalMatchesLogged=%u runtimeClassCount=%d", logged, actual);
    free(classes);
}

static IMP gOrigTapInit;
static IMP gOrigTapIsEnabled;
static IMP gOrigTapStop;
static IMP gOrigMultiTapOutput;


static void AMHookTapFactoryCreate(id self, SEL cmd, id playerItem, id completion) {
    gTapLifecycleEvents.fetch_add(1,std::memory_order_relaxed);
    AMLog(@"BMAudioTapFactory createAudioTapWithPlayerItem called factory=%p item=%p itemClass=%@ completion=%p",
          self, playerItem, playerItem ? NSStringFromClass([playerItem class]) : @"<nil>", completion);
    ((void (*)(id, SEL, id, id))gOrigTapFactoryCreate)(self, cmd, playerItem, completion);
}

static id AMHookTapInit(id self, SEL cmd, id playerItem, id appState, id delegate) {
    gTapLifecycleEvents.fetch_add(1,std::memory_order_relaxed);
    AMLog(@"BMAudioTap init entered self=%p item=%p itemClass=%@ appState=%p delegate=%p",
          self, playerItem, playerItem ? NSStringFromClass([playerItem class]) : @"<nil>", appState, delegate);
    id result = ((id (*)(id, SEL, id, id, id))gOrigTapInit)(self, cmd, playerItem, appState, delegate);
    AMLog(@"BMAudioTap init returned self=%p result=%p", self, result);
    return result;
}

static BOOL AMHookTapIsEnabled(id self, SEL cmd) {
    gTapLifecycleEvents.fetch_add(1,std::memory_order_relaxed);
    BOOL enabled = ((BOOL (*)(id, SEL))gOrigTapIsEnabled)(self, cmd);
    /* counted in summary; avoid per-query log spam */
    return enabled;
}

static void AMHookTapStop(id self, SEL cmd) {
    gTapLifecycleEvents.fetch_add(1,std::memory_order_relaxed);
    AMLog(@"BMAudioTap stopProcessing self=%p", self);
    ((void (*)(id, SEL))gOrigTapStop)(self, cmd);
}

static void AMHookMultiTapOutput(id self, SEL cmd, const AMBMAudioTapOutput *output) {
    unsigned event = gTapOutputEvents.fetch_add(1, std::memory_order_relaxed) + 1;
    if (event <= 12) {
        // The three counted Float32 arrays are described by pointer/count pairs.
        // Do not read sample memory here: callback timing and ownership are private.
        uintptr_t a = output ? (uintptr_t)output->bufferA : 0;
        uintptr_t b = output ? (uintptr_t)output->bufferB : 0;
        uintptr_t c = output ? (uintptr_t)output->bufferC : 0;
        uint64_t na = output ? output->framesA : 0;
        uint64_t nb = output ? output->framesB : 0;
        uint64_t nc = output ? output->framesC : 0;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            AMLog(@"MultiPlayerAudioTap output #%u self=%p descriptor=%p A=%p/%llu B=%p/%llu C=%p/%llu",
                  event, self, output, (void *)a, na, (void *)b, nb, (void *)c, nc);
        });
    }
    ((void (*)(id, SEL, const AMBMAudioTapOutput *))gOrigMultiTapOutput)(self, cmd, output);
}

// Trace the upstream opt-in gate. These selectors and scalar BOOL ABIs were
// confirmed from Taurus' Objective-C method encodings in the matching IPA.
static id AMHookTapFactoryInit(id self, SEL cmd, id delegate, id appState) {
    AMLog(@"BMAudioTapFactory init called factory=%p delegate=%p appState=%p", self, delegate, appState);
    id result = ((id (*)(id, SEL, id, id))gOrigTapFactoryInit)(self, cmd, delegate, appState);
    AMLog(@"BMAudioTapFactory init returned self=%p result=%p", self, result);
    return result;
}

static void *AMHookTapAudioTapGetter(id self, SEL cmd) {
    // This getter returns an opaque MTAudioProcessingTap pointer, not an Obj-C object.
    void *result = ((void *(*)(id, SEL))gOrigTapAudioTapGetter)(self, cmd);
    AMLog(@"BMAudioTap audioTap getter self=%p opaqueTap=%p", self, result);
    return result;
}

static void AMHookBetamaxEnableAudioTap(id self, SEL cmd, BOOL enabled) {
    AMLog(@"BMBetamaxPlayerImpl enableAudioTap self=%p enabled=%d", self, (int)enabled);
    ((void (*)(id, SEL, BOOL))gOrigBetamaxEnableAudioTap)(self, cmd, enabled);
}

static void AMHookPlayerSourceEnableAudioTap(id self, SEL cmd, BOOL enabled) {
    AMLog(@"BMPlayerSource enableAudioTap self=%p enabled=%d", self, (int)enabled);
    ((void (*)(id, SEL, BOOL))gOrigPlayerSourceEnableAudioTap)(self, cmd, enabled);
}

static void AMHookPlayerSourceSetShouldEnableAudioTap(id self, SEL cmd, BOOL enabled) {
    AMLog(@"BMPlayerSource setShouldEnableAudioTap self=%p enabled=%d", self, (int)enabled);
    ((void (*)(id, SEL, BOOL))gOrigPlayerSourceSetShouldEnableAudioTap)(self, cmd, enabled);
}

static BOOL AMHookPlayerSourceShouldEnableAudioTap(id self, SEL cmd) {
    BOOL enabled = ((BOOL (*)(id, SEL))gOrigPlayerSourceShouldEnableAudioTap)(self, cmd);
    AMLog(@"BMPlayerSource shouldEnableAudioTap self=%p result=%d", self, (int)enabled);
    return enabled;
}

static void AMHookPlayerSourceUpdateAudioTapForPlayerItem(id self, SEL cmd, id item) {
    NSString *itemClass = item ? NSStringFromClass([item class]) : @"<nil>";
    NSString *statusText = @"<not AVPlayerItem>";
    if ([item isKindOfClass:AVPlayerItem.class]) {
        AVPlayerItemStatus status = ((AVPlayerItem *)item).status;
        statusText = [NSString stringWithFormat:@"%ld (%@)", (long)status,
            status == AVPlayerItemStatusUnknown ? @"unknown" :
            status == AVPlayerItemStatusReadyToPlay ? @"readyToPlay" :
            status == AVPlayerItemStatusFailed ? @"failed" : @"other"];
    }
    AMLog(@"BMPlayerSource updateAudioTapForPlayerItem self=%p item=%p class=%@ status=%@",
          self, item, itemClass, statusText);
    ((void (*)(id, SEL, id))gOrigPlayerSourceUpdateAudioTapForPlayerItem)(self, cmd, item);
}

static void AMHookPlayerSourceSetItemWaitingForAudioTap(id self, SEL cmd, id item) {
    AMLog(@"BMPlayerSource setItemWaitingForAudioTap self=%p item=%p class=%@",
          self, item, item ? NSStringFromClass([item class]) : @"<nil>");
    ((void (*)(id, SEL, id))gOrigPlayerSourceSetItemWaitingForAudioTap)(self, cmd, item);
}

static id AMHookPlayerSourcePlayerItem(id self, SEL cmd) {
    id item = ((id (*)(id, SEL))gOrigPlayerSourcePlayerItem)(self, cmd);
    NSString *status = @"<not AVPlayerItem>";
    if ([item isKindOfClass:AVPlayerItem.class])
        status = [NSString stringWithFormat:@"%ld", (long)((AVPlayerItem *)item).status];
    AMLog(@"BMPlayerSource playerItem getter self=%p item=%p class=%@ status=%@",
          self, item, item ? NSStringFromClass([item class]) : @"<nil>", status);
    return item;
}

static void AMHookPlayerSourceLoadPlayerItem(id self, SEL cmd) {
    AMLog(@"BMPlayerSource loadPlayerItem entered self=%p", self);
    ((void (*)(id, SEL))gOrigPlayerSourceLoadPlayerItem)(self, cmd);
    AMLog(@"BMPlayerSource loadPlayerItem returned self=%p", self);
}

static void AMHookPlayerSourceCurrentItemChanged(id self, SEL cmd, id first, id second) {
    AMLog(@"BMPlayerSource currentPlayerItemChanged self=%p first=%p firstClass=%@ second=%p secondClass=%@",
          self, first, first ? NSStringFromClass([first class]) : @"<nil>",
          second, second ? NSStringFromClass([second class]) : @"<nil>");
    ((void (*)(id, SEL, id, id))gOrigPlayerSourceCurrentItemChanged)(self, cmd, first, second);
}

static void AMHookPlayerSourceDidChangeItemStatus(id self, SEL cmd, id first, id second) {
    AMLog(@"BMPlayerSource didChangePlayerItemStatus self=%p first=%p firstClass=%@ second=%p secondClass=%@",
          self, first, first ? NSStringFromClass([first class]) : @"<nil>",
          second, second ? NSStringFromClass([second class]) : @"<nil>");
    ((void (*)(id, SEL, id, id))gOrigPlayerSourceDidChangeItemStatus)(self, cmd, first, second);
}

static id AMHookPlayerSourceItemContainer(id self, SEL cmd) {
    id value = ((id (*)(id, SEL))gOrigPlayerSourceItemContainer)(self, cmd);
    AMLog(@"BMPlayerSource itemContainer getter self=%p value=%p class=%@",
          self, value, value ? NSStringFromClass([value class]) : @"<nil>");
    return value;
}

static id AMHookPlayerSourcePlayer(id self, SEL cmd) {
    id value = ((id (*)(id, SEL))gOrigPlayerSourcePlayer)(self, cmd);
    AMLog(@"BMPlayerSource player getter self=%p value=%p class=%@",
          self, value, value ? NSStringFromClass([value class]) : @"<nil>");
    return value;
}

static id AMHookBetamaxPlayerSource(id self, SEL cmd) {
    id value = ((id (*)(id, SEL))gOrigBetamaxPlayerSource)(self, cmd);
    AMLog(@"BMBetamaxPlayerImpl playerSource getter self=%p value=%p class=%@",
          self, value, value ? NSStringFromClass([value class]) : @"<nil>");
    return value;
}

// Construction/attachment probes establish whether this class is the live
// playback source. Runtime encoding confirms nine object arguments.
static id AMHookPlayerSourceInit(id self, SEL cmd, id configuration,
    id itemContainerFactory, id avFactory, id kvoControllerFactory,
    id playerItemObservableFactory, id playerTrackSelectorFactory,
    id metadataTypesProvider, id audioTapFactory, id notificationCenter) {
    AMLog(@"BMPlayerSource init entered self=%p config=%p containerFactory=%p avFactory=%p kvoFactory=%p itemObservableFactory=%p trackSelectorFactory=%p metadataProvider=%p audioTapFactory=%p notificationCenter=%p",
          self, configuration, itemContainerFactory, avFactory, kvoControllerFactory,
          playerItemObservableFactory, playerTrackSelectorFactory, metadataTypesProvider,
          audioTapFactory, notificationCenter);
    id result = ((id (*)(id, SEL, id, id, id, id, id, id, id, id, id))gOrigPlayerSourceInit)(
        self, cmd, configuration, itemContainerFactory, avFactory, kvoControllerFactory,
        playerItemObservableFactory, playerTrackSelectorFactory, metadataTypesProvider,
        audioTapFactory, notificationCenter);
    AMLog(@"BMPlayerSource init returned self=%p result=%p class=%@", self, result,
          result ? NSStringFromClass([result class]) : @"<nil>");
    return result;
}

static void AMHookBetamaxSetPlayerSource(id self, SEL cmd, id source) {
    AMLog(@"BMBetamaxPlayerImpl setPlayerSource entered player=%p source=%p class=%@",
          self, source, source ? NSStringFromClass([source class]) : @"<nil>");
    ((void (*)(id, SEL, id))gOrigBetamaxSetPlayerSource)(self, cmd, source);
    AMLog(@"BMBetamaxPlayerImpl setPlayerSource returned player=%p", self);
}

static BOOL AMHookInstanceMethod(Class cls, SEL selector, IMP replacement, IMP *original) {
    if (!cls) return NO;
    NSString *hookKey = [NSString stringWithFormat:@"%p:%@", cls, NSStringFromSelector(selector)];
    @synchronized (gHookedMethods) {
        if ([gHookedMethods containsObject:hookKey]) return YES;
    }
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) {
        AMLog(@"audio-tap hook unavailable class=%@ selector=%@", NSStringFromClass(cls), NSStringFromSelector(selector));
        return NO;
    }
    *original = method_setImplementation(method, replacement);
    AMLog(@"audio-tap hook installed class=%@ selector=%@ original=%p replacement=%p",
          NSStringFromClass(cls), NSStringFromSelector(selector), *original, replacement);
    if (*original) {
        @synchronized (gHookedMethods) { [gHookedMethods addObject:hookKey]; }
    }
    return *original != NULL;
}

// Dump the concrete player-source object surface before selecting further hooks.
// This is metadata-only: it does not invoke any private method or mutate playback.
static void AMDumpClassSurface(Class cls) {
    for (Class current = cls; current && current != NSObject.class; current = class_getSuperclass(current)) {
        AMLog(@"runtime surface class=%@ superclass=%@", NSStringFromClass(current),
              class_getSuperclass(current) ? NSStringFromClass(class_getSuperclass(current)) : @"<nil>");
        unsigned methodCount = 0;
        Method *methods = class_copyMethodList(current, &methodCount);
        for (unsigned i = 0; i < methodCount; i++) {
            SEL selector = method_getName(methods[i]);
            NSString *name = NSStringFromSelector(selector);
            NSString *lower = name.lowercaseString;
            if ([lower containsString:@"item"] || [lower containsString:@"player"] ||
                [lower containsString:@"source"] || [lower containsString:@"tap"] ||
                [lower containsString:@"audio"]) {
                char *types = method_copyReturnType(methods[i]);
                AMLog(@"runtime method %@ %@ return=%s types=%s imp=%p", NSStringFromClass(current),
                      name, types ?: "?", method_getTypeEncoding(methods[i]) ?: "?", method_getImplementation(methods[i]));
                free(types);
            }
        }
        free(methods);

        unsigned propertyCount = 0;
        objc_property_t *properties = class_copyPropertyList(current, &propertyCount);
        for (unsigned i = 0; i < propertyCount; i++) {
            const char *name = property_getName(properties[i]);
            const char *attrs = property_getAttributes(properties[i]);
            NSString *lower = name ? [@(name) lowercaseString] : @"";
            if ([lower containsString:@"item"] || [lower containsString:@"player"] ||
                [lower containsString:@"source"] || [lower containsString:@"tap"] ||
                [lower containsString:@"audio"])
                AMLog(@"runtime property %@ %s attrs=%s", NSStringFromClass(current),
                      name ?: "?", attrs ?: "?");
        }
        free(properties);

        unsigned ivarCount = 0;
        Ivar *ivars = class_copyIvarList(current, &ivarCount);
        for (unsigned i = 0; i < ivarCount; i++) {
            const char *name = ivar_getName(ivars[i]);
            const char *type = ivar_getTypeEncoding(ivars[i]);
            NSString *lower = name ? [@(name) lowercaseString] : @"";
            if ([lower containsString:@"item"] || [lower containsString:@"player"] ||
                [lower containsString:@"source"] || [lower containsString:@"tap"] ||
                [lower containsString:@"audio"])
                AMLog(@"runtime ivar %@ %s type=%s offset=%td", NSStringFromClass(current),
                      name ?: "?", type ?: "?", ivar_getOffset(ivars[i]));
        }
        free(ivars);
    }
}

static void AMInstallAVPlayerHooks(void) {
    Class cls = AVPlayer.class;
    AMHookInstanceMethod(cls, @selector(initWithPlayerItem:),
        (IMP)AMHookAVPlayerInitWithItem, &gOrigAVPlayerInitWithItem);
    AMHookInstanceMethod(cls, @selector(replaceCurrentItemWithPlayerItem:),
        (IMP)AMHookAVPlayerReplaceItem, &gOrigAVPlayerReplaceItem);
    AMHookInstanceMethod(cls, @selector(play),
        (IMP)AMHookAVPlayerPlay, &gOrigAVPlayerPlay);
    AMHookInstanceMethod(cls, @selector(playImmediatelyAtRate:),
        (IMP)AMHookAVPlayerPlayImmediately, &gOrigAVPlayerPlayImmediately);
    AMHookInstanceMethod(cls, @selector(setRate:),
        (IMP)AMHookAVPlayerSetRate, &gOrigAVPlayerSetRate);
}

static void AMInstallAudioTapHooks(void) {
    Class factory = objc_getClass("BMAudioTapFactory");
    Class tap = objc_getClass("BMAudioTap");
    Class multiTap = objc_getClass("_TtC22MultiPlayer_PlayerImpl19MultiPlayerAudioTap");
    AMLog(@"audio-tap classes factory=%p tap=%p multiTap=%p", factory, tap, multiTap);
    AMLogPlaybackClassInventory();
    AMInstallAVPlayerHooks();

    AMHookInstanceMethod(factory, @selector(createAudioTapWithPlayerItem:completion:),
                         (IMP)AMHookTapFactoryCreate, &gOrigTapFactoryCreate);
    AMHookInstanceMethod(factory, @selector(initWithAudioTapDelegate:appStateObservable:),
                         (IMP)AMHookTapFactoryInit, &gOrigTapFactoryInit);
    AMHookInstanceMethod(tap, @selector(audioTap),
                         (IMP)AMHookTapAudioTapGetter, &gOrigTapAudioTapGetter);

    Class betamax = objc_getClass("BMBetamaxPlayerImpl");
    Class playerSource = objc_getClass("BMPlayerSource");
    AMLog(@"audio-tap upstream classes betamax=%p playerSource=%p", betamax, playerSource);
    AMDumpClassSurface(playerSource);
    AMDumpClassSurface(betamax);
    AMHookInstanceMethod(betamax, @selector(enableAudioTap:),
                         (IMP)AMHookBetamaxEnableAudioTap, &gOrigBetamaxEnableAudioTap);
    AMHookInstanceMethod(playerSource, @selector(enableAudioTap:),
                         (IMP)AMHookPlayerSourceEnableAudioTap, &gOrigPlayerSourceEnableAudioTap);
    AMHookInstanceMethod(playerSource, @selector(setShouldEnableAudioTap:),
                         (IMP)AMHookPlayerSourceSetShouldEnableAudioTap, &gOrigPlayerSourceSetShouldEnableAudioTap);
    AMHookInstanceMethod(playerSource, @selector(shouldEnableAudioTap),
                         (IMP)AMHookPlayerSourceShouldEnableAudioTap, &gOrigPlayerSourceShouldEnableAudioTap);
    AMHookInstanceMethod(playerSource, @selector(updateAudioTapForPlayerItem:),
                         (IMP)AMHookPlayerSourceUpdateAudioTapForPlayerItem, &gOrigPlayerSourceUpdateAudioTapForPlayerItem);
    AMHookInstanceMethod(playerSource, @selector(setItemWaitingForAudioTap:),
                         (IMP)AMHookPlayerSourceSetItemWaitingForAudioTap, &gOrigPlayerSourceSetItemWaitingForAudioTap);
    AMHookInstanceMethod(playerSource, @selector(playerItem),
                         (IMP)AMHookPlayerSourcePlayerItem, &gOrigPlayerSourcePlayerItem);
    AMHookInstanceMethod(playerSource, @selector(loadPlayerItem),
                         (IMP)AMHookPlayerSourceLoadPlayerItem, &gOrigPlayerSourceLoadPlayerItem);
    AMHookInstanceMethod(playerSource, @selector(currentPlayerItemChanged:object:),
                         (IMP)AMHookPlayerSourceCurrentItemChanged, &gOrigPlayerSourceCurrentItemChanged);
    AMHookInstanceMethod(playerSource, @selector(didChangePlayerItemStatus:playerItem:),
                         (IMP)AMHookPlayerSourceDidChangeItemStatus, &gOrigPlayerSourceDidChangeItemStatus);
    AMHookInstanceMethod(playerSource, @selector(itemContainer),
                         (IMP)AMHookPlayerSourceItemContainer, &gOrigPlayerSourceItemContainer);
    AMHookInstanceMethod(playerSource, @selector(player),
                         (IMP)AMHookPlayerSourcePlayer, &gOrigPlayerSourcePlayer);
    AMHookInstanceMethod(betamax, @selector(playerSource),
                         (IMP)AMHookBetamaxPlayerSource, &gOrigBetamaxPlayerSource);
    AMHookInstanceMethod(playerSource,
        @selector(initWithPlayerConfiguration:itemContainerFactory:avFactory:kvoControllerFactory:playerItemObservableFactory:playerTrackSelectorFactory:metadataTypesProvider:audioTapFactory:notificationCenter:),
        (IMP)AMHookPlayerSourceInit, &gOrigPlayerSourceInit);
    AMHookInstanceMethod(betamax, @selector(setPlayerSource:),
        (IMP)AMHookBetamaxSetPlayerSource, &gOrigBetamaxSetPlayerSource);
    AMHookInstanceMethod(tap, @selector(initWithPlayerItem:appStateObservable:delegate:),
                         (IMP)AMHookTapInit, &gOrigTapInit);
    AMHookInstanceMethod(tap, @selector(isEnabled), (IMP)AMHookTapIsEnabled, &gOrigTapIsEnabled);
    AMHookInstanceMethod(tap, @selector(stopProcessing), (IMP)AMHookTapStop, &gOrigTapStop);
    AMHookInstanceMethod(multiTap, @selector(audioTapDidEmitOutput:),
                         (IMP)AMHookMultiTapOutput, &gOrigMultiTapOutput);
}

__attribute__((constructor))
static void AMDiagnosticsInit(void) {
    @autoreleasepool {
        gLog = [NSMutableString new];
        gObservers = [NSMutableArray new];
        gHookedMethods = [NSMutableSet new];
        AMLog(@"AutoMix consolidated audio diagnostics loaded; passive probes only.");
        AMInstallCoreAudioHooks();
        AMObserveNotification(@"SGAutoMixStatusDidChangeNotification");
        AMObserveNotification(@"SGPlayerTransitionNotification");
        AMObserveNotification(@"SGPlayerTransitionEndedNotification");
        AMObserveNotification(@"UIApplicationDidBecomeActiveNotification");
        AMCollectSnapshot(@"dylib load");
        // Install at dylib load to catch player-source construction; the
        // delayed pass retries any classes not registered yet.
        AMInstallAudioTapHooks();

        dispatch_async(dispatch_get_main_queue(), ^{
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                AMInstallButton();
                AMInstallAudioTapHooks();
                AMCollectSnapshot(@"3 seconds after launch");
            });
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                AMCollectSnapshot(@"30 seconds after launch");
            });
        });
    }
}
