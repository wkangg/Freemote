#import "FMSharedAnimations.h"
#import "Log/FMLog.h"
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>

// Twitch 32.5 uses FLAnimatedImage in native chat. Keep its lazy frame cache and
// let Twitch manage the display links (including pausing and removing them).
@interface FLAnimatedImage : NSObject
@property (readonly) NSData *data;
@property (readonly) NSUInteger frameCount, loopCount;
@property (readonly) CGSize size;
@property (readonly) NSDictionary<NSNumber *, NSNumber *> *delayTimesForIndexes;
- (UIImage *)imageLazilyCachedAtIndex:(NSUInteger)index;
@end

// Main thread only. The last layer releasing its playback also releases the decoder.
@interface FMPlayback : NSObject
@property (nonatomic, strong) FLAnimatedImage *decoder;
@property (nonatomic, copy) NSData *key;
@property (nonatomic, strong) UIImage *frame;
- (UIImage *)frameAtTime:(CFTimeInterval)time;
@end

@implementation FMPlayback {
    uint32_t _ends[256], _duration;
    double _start;
    NSInteger _tick;
    NSUInteger _index, _count;
}

- (instancetype)initWithDecoder:(FLAnimatedImage *)decoder {
    if(!(self = [super init]))
        return nil;
    _decoder = decoder;
    _key = decoder.data;
    _tick = -1;
    _count = decoder.frameCount;
    if(_count < 2 || _count > sizeof(_ends) / sizeof(_ends[0]))
        return nil;
    NSDictionary *delays = decoder.delayTimesForIndexes;
    for(NSUInteger i = 0; i < _count; i++) {
        double delay = [delays[@(i)] doubleValue];
        if(!isfinite(delay) || delay <= 0 || delay > 60)
            return nil;
        // GIF delays are in hundredths of a second. Keep exact boundaries across loops.
        _ends[i] = (_duration += MAX(1L, lround(delay * 100)));
    }
    return self;
}

- (UIImage *)frameAtTime:(CFTimeInterval)time {
    if(_tick < 0)
        _start = time;
    // Sample the original timeline at 20 Hz. Missed ticks don't slow playback.
    NSInteger tick = floor(MAX(0, time - _start) * 20 + 1e-6);
    if(tick == _tick)
        return _frame;
    _tick = tick;
    NSUInteger phase = (tick * 5) % _duration;
    NSUInteger index = 0;
    while(index + 1 < _count && phase >= _ends[index])
        index++;
    if(!_frame || index != _index) {
        UIImage *next = [_decoder imageLazilyCachedAtIndex:index];
        if(next) {
            _frame = next;
            _index = index;
        }
    }
    return _frame;
}
@end

// A link can outlive its layer. Never retain the layer or touch the Swift proxy's weak target.
@interface FMChatBinding : NSObject
@property (nonatomic, weak) CALayer *layer;
@property (nonatomic, weak) FLAnimatedImage *image;
@property (nonatomic, strong) FMPlayback *playback;
@end
@implementation FMChatBinding
@end

static NSMapTable<NSData *, FMPlayback *> *playbacks;
static Class gifClass;
static Ivar imageIvar, linkIvar, animatingIvar;
static char bindingKey;
static void (*originalDisplay)(CALayer *, SEL, CALayer *);
static void (*originalRefresh)(id, SEL, CADisplayLink *);

static FMPlayback *playbackForImage(FLAnimatedImage *image) {
    if(![image isKindOfClass:gifClass] || image.loopCount || image.frameCount < 2 || image.frameCount > 256
       || image.size.height > 112 || image.size.width > 512 || !image.data.length || image.data.length > 1024 * 1024)
        return nil;
    FMPlayback *playback = [playbacks objectForKey:image.data];
    if(playback) {
        FMLogFirst(12, "Shared chat GIF: reusing frames (%s decoder)", playback.decoder == image ? "same" : "separate");
        return playback;
    }
    playback = [[FMPlayback alloc] initWithDecoder:image];
    if(playback) {
        [playbacks setObject:playback forKey:playback.key];
        FMLogFirst(8, "Shared chat GIF: %lu frames", (unsigned long)image.frameCount);
    }
    return playback;
}

static void displayChatLayer(CALayer *layer, SEL selector, CALayer *displayed) {
    originalDisplay(layer, selector, displayed);
    if(layer != displayed || !NSThread.isMainThread)
        return;
    CADisplayLink *link = object_getIvar(layer, linkIvar);
    if(![link isKindOfClass:CADisplayLink.class])
        return;
    FLAnimatedImage *image = object_getIvar(layer, imageIvar);
    FMChatBinding *binding = objc_getAssociatedObject(link, &bindingKey);
    if(!binding || binding.image != image || binding.layer != layer) {
        binding = [FMChatBinding new];
        binding.layer = layer;
        binding.image = image;
        binding.playback = playbackForImage(image);
        objc_setAssociatedObject(link, &bindingKey, binding, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static void refreshChatLayer(id proxy, SEL selector, CADisplayLink *link) {
    FMChatBinding *binding = NSThread.isMainThread ? objc_getAssociatedObject(link, &bindingKey) : nil;
    CALayer *layer = binding.layer;
    if(layer && binding.playback && object_getIvar(layer, linkIvar) == link
       && object_getIvar(layer, imageIvar) == binding.image && binding.image
       && *((const uint8_t *)(__bridge void *)layer + ivar_getOffset(animatingIvar)) == 1) {
        CGImageRef frame = [binding.playback frameAtTime:link.timestamp].CGImage;
        if(frame) {
            if(layer.contents != (__bridge id)frame) {
                [CATransaction begin];
                [CATransaction setDisableActions:YES];
                layer.contents = (__bridge id)frame;
                [CATransaction commit];
            }
            return;
        }
    }
    originalRefresh(proxy, selector, link);
}

BOOL FMInstallSharedAnimations(void) {
    Class layer = objc_getClass("_TtC6Twitch28AnimatedImageAttachmentLayer");
    Class proxy = objc_getClass("_TtC6TwitchP33_C726B627434B8E7F95DF96D5670C42A916DisplayLinkProxy");
    gifClass = objc_getClass("FLAnimatedImage");
    imageIvar = class_getInstanceVariable(layer, "animatedImage");
    linkIvar = class_getInstanceVariable(layer, "displayLink");
    animatingIvar = class_getInstanceVariable(layer, "shouldAnimate");
    Method display = class_getInstanceMethod(layer, @selector(displayLayer:));
    Method refresh = class_getInstanceMethod(proxy, NSSelectorFromString(@"displayDidRefresh:"));
    if(!display || !refresh || !imageIvar || !linkIvar || !animatingIvar
       || method_getNumberOfArguments(display) != 3 || method_getNumberOfArguments(refresh) != 3
       || ![gifClass instancesRespondToSelector:@selector(data)] || ![gifClass instancesRespondToSelector:@selector(size)]
       || ![gifClass instancesRespondToSelector:@selector(loopCount)] || ![gifClass instancesRespondToSelector:@selector(frameCount)]
       || ![gifClass instancesRespondToSelector:@selector(imageLazilyCachedAtIndex:)]
       || ![gifClass instancesRespondToSelector:@selector(delayTimesForIndexes)]) {
        FMLog("Shared chat GIF hooks unavailable, using VOD stills");
        return NO;
    }
    playbacks = [NSMapTable weakToWeakObjectsMapTable];
    originalDisplay = (void *)method_setImplementation(display, (IMP)displayChatLayer);
    originalRefresh = (void *)method_setImplementation(refresh, (IMP)refreshChatLayer);
    FMLog("Installed shared chat GIF hooks");
    return YES;
}
