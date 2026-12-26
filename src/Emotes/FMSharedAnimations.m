#import "FMSharedAnimations.h"
#import "Log/FMLog.h"
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>

// Twitch owns the attachment lifecycle. Eligible attachments share one refresh
// callback while continuing to use Twitch's native GIF layers and decoder.
@interface FLAnimatedImage : NSObject
@property (readonly) NSData *data;
@property (readonly) NSUInteger frameCount, loopCount;
@property (readonly) CGSize size;
@property (readonly) NSDictionary<NSNumber *, NSNumber *> *delayTimesForIndexes;
- (UIImage *)imageLazilyCachedAtIndex:(NSUInteger)index;
@end

// Main thread only. Keep the timeline alive across chat row replacements.
@interface FMPlayback : NSObject
@property (nonatomic, strong) FLAnimatedImage *decoder;
@property (nonatomic, strong) UIImage *frame;
- (UIImage *)frameAtTime:(CFTimeInterval)time;
@end

enum { FMMaxSharedFrames = 512 };

@implementation FMPlayback {
    uint32_t _ends[FMMaxSharedFrames], _duration;
    double _start;
    NSInteger _tick;
    NSUInteger _index, _count;
}

- (instancetype)initWithDecoder:(FLAnimatedImage *)decoder {
    if(!(self = [super init]))
        return nil;
    _decoder = decoder;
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
    // A redraw can precede a callback whose display timestamp is slightly older.
    NSInteger tick = lround(MAX(0, time - _start) * 15);
    if(tick <= _tick)
        return _frame;
    _tick = tick;
    NSUInteger phase = (tick * 100 / 15) % _duration;
    // Find the first frame ending strictly after this phase, even on a loop boundary.
    NSUInteger index = 0, high = _count - 1;
    while(index < high) {
        NSUInteger mid = index + (high - index) / 2;
        if(phase >= _ends[mid])
            index = mid + 1;
        else
            high = mid;
    }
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
@property (nonatomic, weak) CADisplayLink *link;
@property (nonatomic) BOOL scheduled;
@property (nonatomic) NSUInteger refreshPhase;
@end
@implementation FMChatBinding
@end

static NSCache<NSData *, FMPlayback *> *playbacks;
// Every playback still in use, so one the cache dropped is found again rather than started twice
static NSMapTable<NSData *, FMPlayback *> *livePlaybacks;
static Class gifClass;
static Ivar imageIvar, linkIvar, animatingIvar;
static char bindingKey;
static void (*originalDisplay)(CALayer *, SEL, CALayer *);
static void (*originalRefresh)(id, SEL, CADisplayLink *);

static NSHashTable<FMChatBinding *> *scheduledBindings[2];
static CADisplayLink *sharedLink;
static NSUInteger nextBindingPhase;
static NSUInteger refreshPhase;

static FMPlayback *playbackForImage(FLAnimatedImage *image) {
    if(![image isKindOfClass:gifClass] || image.loopCount || image.frameCount < 2 || image.frameCount > FMMaxSharedFrames
       || image.size.height > 112 || image.size.width > 512 || !image.data.length || image.data.length > 1024 * 1024)
        return nil;
    FMPlayback *playback = [playbacks objectForKey:image.data] ?: [livePlaybacks objectForKey:image.data];
    if(playback) {
        FMLogFirst(12, "Shared chat GIF: reused %lu frames (%s decoder)", (unsigned long)image.frameCount,
                   playback.decoder == image ? "same" : "separate");
        return playback;
    }
    playback = [[FMPlayback alloc] initWithDecoder:image];
    if(playback) {
        NSUInteger cost = image.data.length + ceil(image.size.width) * ceil(image.size.height) * 4 * image.frameCount;
        [playbacks setObject:playback forKey:[image.data copy] cost:cost];
        [livePlaybacks setObject:playback forKey:image.data]; // the key lives as long as the playback's decoder
        FMLogFirst(8, "Shared chat GIF: %lu frames", (unsigned long)image.frameCount);
    }
    return playback;
}

static BOOL drawFrame(CALayer *layer, FMPlayback *playback, CFTimeInterval time, BOOL batched) {
    CGImageRef frame = [playback frameAtTime:time].CGImage;
    if(!frame)
        return NO;
    if(layer.contents != (__bridge id)frame) {
        if(!batched) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
        }
        layer.contents = (__bridge id)frame;
        if(!batched)
            [CATransaction commit];
    }
    return YES;
}

static BOOL isAnimating(CALayer *layer) {
    return *((const uint8_t *)(__bridge void *)layer + ivar_getOffset(animatingIvar)) == 1;
}

// While chat is hidden, siblings can stop at a shared ancestor on the first
// hidden path. Always check the attachment and its own branch first.
enum { FMAncestorLimit = 8 };
typedef struct {
    CALayer *ancestors[FMAncestorLimit];
} FMHiddenPath;

static BOOL isOnScreen(CALayer *layer, FMHiddenPath *path) {
    BOOL record = path && !path->ancestors[0];
    for(NSUInteger depth = 0; layer; depth++, layer = layer.superlayer) {
        if(path && depth && depth <= FMAncestorLimit) {
            if(layer == path->ancestors[depth - 1])
                return NO;
            if(record)
                path->ancestors[depth - 1] = layer;
        }
        if(layer.hidden || layer.opacity <= 0)
            return NO;
        if([layer.delegate isKindOfClass:UIWindow.class])
            return YES;
    }
    return NO;
}

static void refreshBindings(NSHashTable<FMChatBinding *> *bindings, CADisplayLink *link) {
    NSArray<FMChatBinding *> *snapshot = bindings.allObjects;
    FMHiddenPath path = {};
    FMHiddenPath *cache = snapshot.count > 1 ? &path : NULL;
    for(FMChatBinding *binding in snapshot) {
        if(!binding.scheduled)
            continue;
        CALayer *layer = binding.layer;
        CADisplayLink *nativeLink = binding.link;
        FLAnimatedImage *image = binding.image;
        BOOL valid = layer && nativeLink && object_getIvar(layer, linkIvar) == nativeLink
                     && image && object_getIvar(layer, imageIvar) == image;
        if(valid && (!isAnimating(layer) || !isOnScreen(layer, cache)))
            continue;

        // Drawing or resuming a link can synchronously change the hierarchy.
        // Release the ancestors and stop reusing the path before either call.
        if(cache) {
            path = (FMHiddenPath){};
            cache = NULL;
        }
        if(!valid) {
            [bindings removeObject:binding];
            binding.scheduled = NO;
            if(layer && nativeLink && object_getIvar(layer, linkIvar) == nativeLink && isAnimating(layer))
                nativeLink.paused = NO;
            continue;
        }
        drawFrame(layer, binding.playback, link.timestamp, YES);
    }
}

@interface FMChatRefreshTarget : NSObject
- (void)refresh:(CADisplayLink *)link;
@end

@implementation FMChatRefreshTarget
- (void)refresh:(CADisplayLink *)link {
    const NSUInteger phase = refreshPhase;
    refreshPhase ^= 1;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    refreshBindings(scheduledBindings[phase], link);
    [CATransaction commit];
    if(!scheduledBindings[0].anyObject && !scheduledBindings[1].anyObject) {
        [link invalidate];
        sharedLink = nil;
    }
}
@end

static void scheduleBinding(FMChatBinding *binding, CADisplayLink *link) {
    link.paused = YES;
    if(binding.scheduled)
        return;
    binding.scheduled = YES;
    binding.refreshPhase = nextBindingPhase;
    nextBindingPhase ^= 1;
    [scheduledBindings[binding.refreshPhase] addObject:binding];
    if(!sharedLink) {
        sharedLink = [CADisplayLink displayLinkWithTarget:[FMChatRefreshTarget new] selector:@selector(refresh:)];
        // Spread the layer uploads over two ticks while each layer stays at 15 FPS.
        sharedLink.preferredFrameRateRange = CAFrameRateRangeMake(30, 30, 30);
        [sharedLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    }
}

static void displayChatLayer(CALayer *layer, SEL selector, CALayer *displayed) {
    CADisplayLink *link = layer == displayed && NSThread.isMainThread ? object_getIvar(layer, linkIvar) : nil;
    if(![link isKindOfClass:CADisplayLink.class]) {
        originalDisplay(layer, selector, displayed);
        return;
    }
    FLAnimatedImage *image = object_getIvar(layer, imageIvar);
    FMChatBinding *binding = objc_getAssociatedObject(link, &bindingKey);
    if(!binding || !image || binding.image != image || binding.layer != layer) {
        if(binding.scheduled) {
            [scheduledBindings[binding.refreshPhase] removeObject:binding];
            binding.scheduled = NO;
            if(isAnimating(layer))
                link.paused = NO;
        }
        binding = [FMChatBinding new];
        binding.layer = layer;
        binding.link = link;
        binding.image = image;
        binding.playback = playbackForImage(image);
        objc_setAssociatedObject(link, &bindingKey, binding, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    // Twitch's own currentFrame stops advancing when we take over refreshes.
    // Don't put that stale frame back on screen when a chat row redraws.
    if(binding.playback && isAnimating(layer) && drawFrame(layer, binding.playback, CACurrentMediaTime(), NO)) {
        scheduleBinding(binding, link);
        return;
    }
    originalDisplay(layer, selector, displayed);
}

static void refreshChatLayer(id proxy, SEL selector, CADisplayLink *link) {
    FMChatBinding *binding = NSThread.isMainThread ? objc_getAssociatedObject(link, &bindingKey) : nil;
    CALayer *layer = binding.layer;
    // Twitch can resume an existing native link as it reattaches a row.
    if(binding.scheduled && layer && object_getIvar(layer, linkIvar) == link
       && binding.image && object_getIvar(layer, imageIvar) == binding.image && isAnimating(layer)) {
        link.paused = YES;
        return;
    }
    originalRefresh(proxy, selector, link);
}

void FMInstallSharedAnimations(void) {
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
        FMLog("Shared chat GIF hooks unavailable, using Twitch's own GIF playback");
        return;
    }
    playbacks = [NSCache new];
    livePlaybacks = [NSMapTable weakToWeakObjectsMapTable];
    playbacks.countLimit = 16;
    playbacks.totalCostLimit = 16 * 1024 * 1024;
    scheduledBindings[0] = [NSHashTable weakObjectsHashTable];
    scheduledBindings[1] = [NSHashTable weakObjectsHashTable];
    originalDisplay = (void *)method_setImplementation(display, (IMP)displayChatLayer);
    originalRefresh = (void *)method_setImplementation(refresh, (IMP)refreshChatLayer);
    FMLog("Installed shared chat GIF hooks");
}
