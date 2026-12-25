#import "FMSharedAnimations.h"
#import "Log/FMLog.h"
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>

// Twitch 32.5 uses FLAnimatedImage in native chat. Keep its lazy frame cache and
// let Twitch manage the display links (including pausing and removing them).
@interface FLAnimatedImage : NSObject
- (instancetype)initWithAnimatedGIFData:(NSData *)data;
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
@property (nonatomic) CAFrameRateRange previousRate;
@end
@implementation FMChatBinding
@end

static NSCache<NSData *, FMPlayback *> *playbacks;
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
        FMLogFirst(12, "Shared chat GIF: reused %lu frames (%s decoder)", (unsigned long)image.frameCount,
                   playback.decoder == image ? "same" : "separate");
        return playback;
    }
    playback = [[FMPlayback alloc] initWithDecoder:image];
    if(playback) {
        NSUInteger cost = image.data.length + ceil(image.size.width) * ceil(image.size.height) * 4 * image.frameCount;
        [playbacks setObject:playback forKey:[image.data copy] cost:cost];
        FMLogFirst(8, "Shared chat GIF: %lu frames", (unsigned long)image.frameCount);
    }
    return playback;
}

// The static attachment is immediately usable. Fetch once per URL, never
// capture a row in the completion, and leave the PNG alone on failure.
UIImage *FMVODFrame(NSURL *url, CFTimeInterval time) {
    static NSCache<NSURL *, FMPlayback *> *cache;
    static NSMutableSet<NSURL *> *pending;
    if(!cache) {
        cache = [NSCache new];
        cache.countLimit = 24;
        cache.totalCostLimit = 24 * 1024 * 1024;
        pending = [NSMutableSet set];
    }
    FMPlayback *playback = [cache objectForKey:url];
    if(playback)
        return [playback frameAtTime:time];
    if([pending containsObject:url] || pending.count >= 32)
        return nil;
    [pending addObject:url];
    FMLogFirst(5, "VOD renderer requesting GIF");
    NSURLRequest *request = [NSURLRequest requestWithURL:url cachePolicy:NSURLRequestReturnCacheDataElseLoad timeoutInterval:10];
    [[NSURLSession.sharedSession dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        FLAnimatedImage *decoder = nil;
        if(!error && [(NSHTTPURLResponse *)response statusCode] == 200 && data.length >= 10 && data.length <= 1024 * 1024) {
            const uint8_t *bytes = data.bytes;
            unsigned width = bytes[6] | bytes[7] << 8, height = bytes[8] | bytes[9] << 8;
            if(!memcmp(bytes, "GIF8", 4) && width && height && width <= 512 && height <= 112)
                decoder = [[gifClass alloc] initWithAnimatedGIFData:data];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            FMPlayback *loaded = playbackForImage(decoder);
            if(loaded) {
                NSUInteger cost = data.length + ceil(decoder.size.width) * ceil(decoder.size.height) * 4 * decoder.frameCount;
                [cache setObject:loaded forKey:url cost:cost];
                [pending removeObject:url];
                FMLogFirst(8, "VOD renderer loaded %lu frames", (unsigned long)decoder.frameCount);
            } else {
                FMLogFirst(5, "VOD renderer keeping PNG (HTTP %ld, error %ld, %lu bytes, %lu frames, %lu loops)",
                           (long)[(NSHTTPURLResponse *)response statusCode], (long)error.code,
                           (unsigned long)data.length, (unsigned long)decoder.frameCount, (unsigned long)decoder.loopCount);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                    [pending removeObject:url];
                });
            }
        });
    }] resume];
    return nil;
}

static BOOL drawFrame(CALayer *layer, FMPlayback *playback, CFTimeInterval time) {
    CGImageRef frame = [playback frameAtTime:time].CGImage;
    if(!frame)
        return NO;
    if(layer.contents != (__bridge id)frame) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        layer.contents = (__bridge id)frame;
        [CATransaction commit];
    }
    return YES;
}

static BOOL isAnimating(CALayer *layer) {
    return *((const uint8_t *)(__bridge void *)layer + ivar_getOffset(animatingIvar)) == 1;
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
        if(binding.playback)
            link.preferredFrameRateRange = binding.previousRate;
        binding = [FMChatBinding new];
        binding.layer = layer;
        binding.image = image;
        binding.playback = playbackForImage(image);
        if(binding.playback) {
            binding.previousRate = link.preferredFrameRateRange;
            link.preferredFrameRateRange = CAFrameRateRangeMake(15, 15, 15);
        }
        objc_setAssociatedObject(link, &bindingKey, binding, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    // Twitch's own currentFrame stops advancing when we take over refreshes.
    // Don't put that stale frame back on screen when a chat row redraws.
    if(!binding.playback || !isAnimating(layer) || !drawFrame(layer, binding.playback, CACurrentMediaTime()))
        originalDisplay(layer, selector, displayed);
}

static void refreshChatLayer(id proxy, SEL selector, CADisplayLink *link) {
    FMChatBinding *binding = NSThread.isMainThread ? objc_getAssociatedObject(link, &bindingKey) : nil;
    CALayer *layer = binding.layer;
    if(layer && binding.playback && object_getIvar(layer, linkIvar) == link
       && object_getIvar(layer, imageIvar) == binding.image && binding.image
       && isAnimating(layer) && drawFrame(layer, binding.playback, link.timestamp)) {
        FMLogFirst(2, "Shared chat GIF: refresh active at %.1f Hz", 1.0 / (link.targetTimestamp - link.timestamp));
        return;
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
       || ![gifClass instancesRespondToSelector:@selector(initWithAnimatedGIFData:)]
       || ![gifClass instancesRespondToSelector:@selector(data)] || ![gifClass instancesRespondToSelector:@selector(size)]
       || ![gifClass instancesRespondToSelector:@selector(loopCount)] || ![gifClass instancesRespondToSelector:@selector(frameCount)]
       || ![gifClass instancesRespondToSelector:@selector(imageLazilyCachedAtIndex:)]
       || ![gifClass instancesRespondToSelector:@selector(delayTimesForIndexes)]) {
        FMLog("Shared chat GIF hooks unavailable, using VOD stills");
        return NO;
    }
    playbacks = [NSCache new];
    playbacks.countLimit = 16;
    playbacks.totalCostLimit = 16 * 1024 * 1024;
    originalDisplay = (void *)method_setImplementation(display, (IMP)displayChatLayer);
    originalRefresh = (void *)method_setImplementation(refresh, (IMP)refreshChatLayer);
    FMLog("Installed shared chat GIF hooks");
    return YES;
}
