#import "FMChatRow.h"
#import "FMSharedAnimations.h"
#import "Log/FMLog.h"
#import <objc/runtime.h>
#import <dlfcn.h>
#include <stdbool.h>

static Class attachmentClass, imageClass;
static Ivar staticURLField, animatedURLField;
static const void *optionalURLType, *nsURLType;
static bool (*castValue)(void *, const void *, const void *, const void *, uintptr_t);

// Ask Swift to conditionally bridge URL? to NSURL. Flags zero leave the source
// intact on both success and failure. Never assume a particular URL layout.
static BOOL prepareURLBridge(void) {
    const void *(*lookup)(const char *, size_t, const void *, const void *) =
        dlsym(RTLD_DEFAULT, "swift_getTypeByMangledNameInContext");
    const void *(*classMetadata)(Class) = dlsym(RTLD_DEFAULT, "swift_getObjCClassMetadata");
    castValue = dlsym(RTLD_DEFAULT, "swift_dynamicCast");
    if(!lookup || !classMetadata || !castValue)
        return NO;
    const char name[] = "10Foundation3URLVSg";
    optionalURLType = lookup(name, sizeof(name) - 1, NULL, NULL);
    nsURLType = classMetadata(NSURL.class);
    return optionalURLType && nsURLType;
}

static NSURL *attachmentURL(id data, Ivar field) {
    const uint8_t *source = (const uint8_t *)(__bridge void *)data + ivar_getOffset(field);
    void *result = NULL;
    if(!castValue(&result, source, optionalURLType, nsURLType, 0))
        return nil;
    return (__bridge_transfer NSURL *)result;
}

static NSURL *resolveGIF(id data, NSDictionary *images) {
    if(![data isKindOfClass:imageClass])
        return nil;
    BOOL hasURL = NO;
    for(unsigned i = 0; i < 2; i++) {
        NSURL *url = attachmentURL(data, i ? animatedURLField : staticURLField);
        if(!url)
            continue;
        hasURL = YES;
        NSURL *gif = images[url.absoluteString];
        if(gif)
            return gif;
        for(NSString *component in url.pathComponents) {
            gif = images[component];
            if(gif)
                return gif;
        }
        FMLogFirst(4, "VOD renderer unmatched URL host %@", url.host);
    }
    if(!hasURL)
        FMLogFirst(4, "VOD renderer no readable layer URLs");
    return nil;
}

static Ivar messageField, contentField, staticField;
static char rowKey;

// Twitch can put a PNG in the animated attachment path. Follow only an
// unambiguous chain within the URL-matched attachment, never the text layer.
static CALayer *imageLayer(CALayer *attachment) {
    CALayer *layer = object_getIvar(attachment, staticField);
    if(!layer || layer.superlayer != attachment || layer.hidden) {
        if(attachment.sublayers.count != 1)
            return nil;
        layer = attachment.sublayers.firstObject;
    }
    while(!layer.hidden && layer.sublayers.count == 1 && !layer.contents)
        layer = layer.sublayers.firstObject;
    if(layer.hidden || layer.sublayers.count || CGRectIsEmpty(layer.bounds))
        return nil;
    return layer;
}

// Never leave our last frame on a recycled layer or overwrite a newer Twitch image.
@interface FMVODTarget : NSObject
@property (nonatomic, weak) CALayer *layer;
@property (nonatomic, strong) id poster, frame;
@end

@implementation FMVODTarget
- (void)restore {
    CALayer *layer = _layer;
    if(_frame && layer.contents == _frame)
        layer.contents = _poster;
}
@end

@interface FMChatRow : NSObject
@property (nonatomic, weak) CALayer *row;
@property (nonatomic, weak) UIView *view;
@property (nonatomic, weak) id message;
@property (nonatomic, strong) NSDictionary *images;
@property (nonatomic, strong) NSMutableArray<FMVODTarget *> *targets;
@property (nonatomic, strong) NSMapTable *matches;
@property (nonatomic) CFTimeInterval blankSince;
@end

@implementation FMChatRow
static NSHashTable<FMChatRow *> *active;
static CADisplayLink *clockLink;

- (void)reset {
    for(FMVODTarget *target in _targets)
        [target restore];
    [_targets removeAllObjects];
    _images = nil;
    _matches = nil;
    _blankSince = 0;
    _message = nil;
    [active removeObject:self];
}

- (void)update:(CFTimeInterval)time {
    CALayer *row = _row;
    UIView *view = _view;
    id message = row ? object_getIvar(row, messageField) : nil;
    if(!view.window || row.superlayer != view.layer || !message || message != _message) {
        [self reset];
        return;
    }
    if(row.hidden) {
        if(!_blankSince) {
            FMLogFirst(8, "VOD renderer row hidden");
            _blankSince = time;
        }
    } else if(_blankSince) {
        FMLogFirst(12, "VOD renderer row visible after %.0f ms hidden", (time - _blankSince) * 1000);
        _blankSince = 0;
    }
    NSUInteger used = 0;
    if(!row.hidden && !view.hidden && view.alpha > 0 && CGRectIntersectsRect(view.window.bounds, [view convertRect:view.bounds toView:view.window])) {
        for(CALayer *attachment in row.sublayers) {
            if(attachment.hidden || ![attachment isKindOfClass:attachmentClass])
                continue;
            // Twitch 32.5 ImageAttachmentLayer.Content is { CGRect, MessageStringImageData }.
            const uint8_t *content = (const uint8_t *)(__bridge void *)attachment + ivar_getOffset(contentField);
            id data = (__bridge id)*(void *const *)(content + sizeof(CGRect));
            if(!data)
                continue;
            id match = [_matches objectForKey:data];
            if(!match) {
                match = resolveGIF(data, _images) ?: NSNull.null;
                [_matches setObject:match forKey:data];
                if(match != NSNull.null)
                    FMLogFirst(8, "VOD renderer matched layer URL");
            }
            if(match == NSNull.null)
                continue;
            NSURL *url = match;
            id frame = (__bridge id)FMVODFrame(url, time).CGImage;
            if(!frame)
                continue;
            CALayer *layer = imageLayer(attachment);
            if(!layer) {
                FMLogFirst(5, "VOD renderer no drawable layer (%lu children, first %@)",
                           (unsigned long)attachment.sublayers.count, attachment.sublayers.firstObject);
                continue;
            }
            FMVODTarget *target = nil;
            for(NSUInteger i = used; i < _targets.count; i++) {
                if(_targets[i].layer == layer) {
                    target = _targets[i];
                    [_targets exchangeObjectAtIndex:i withObjectAtIndex:used];
                    break;
                }
            }
            if(!target) {
                target = [FMVODTarget new];
                target.layer = layer;
                [_targets insertObject:target atIndex:used];
                FMLogFirst(8, "VOD renderer drawing on %@", NSStringFromClass(layer.class));
            }
            used++;
            if(layer.contents != target.frame)
                target.poster = layer.contents;
            if(target.frame && target.frame != frame && layer.contents == target.frame)
                FMLogFirst(4, "VOD renderer advancing retained frame");
            target.frame = frame;
            if(layer.contents != frame)
                layer.contents = frame;
        }
    }
    while(_targets.count > used) {
        [_targets.lastObject restore];
        [_targets removeLastObject];
    }
}

+ (void)tick:(CADisplayLink *)link {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for(FMChatRow *state in active.allObjects)
        [state update:link.timestamp];
    [CATransaction commit];
    if(!active.count) {
        [link invalidate];
        clockLink = nil;
    }
}
@end

void FMObserveChatRow(CALayer *row, UIView *view, FMVODImages images) {
    if(!NSThread.isMainThread)
        return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if(![NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] isEqual:@"32.5"])
            return;
        attachmentClass = objc_getClass("_TtC6Twitch20ImageAttachmentLayer");
        contentField = class_getInstanceVariable(attachmentClass, "content");
        staticField = class_getInstanceVariable(attachmentClass, "staticImageLayer");
        messageField = class_getInstanceVariable(objc_getClass("_TtC6Twitch18MessageStringLayer"), "messageString");
        imageClass = objc_getClass("_TtC6Twitch22MessageStringImageData");
        staticURLField = class_getInstanceVariable(imageClass, "staticURL");
        animatedURLField = class_getInstanceVariable(imageClass, "animatedURL");
        if(!staticURLField || !animatedURLField || !prepareURLBridge()) {
            FMLog("VOD renderer URL bridge unavailable");
            contentField = NULL;
            return;
        }
        active = [NSHashTable weakObjectsHashTable];
    });
    if(!contentField || !staticField || !messageField ||
       ivar_getOffset(contentField) + sizeof(CGRect) + sizeof(void *) > class_getInstanceSize(attachmentClass))
        return;
    FMChatRow *state = objc_getAssociatedObject(row, &rowKey);
    id message = object_getIvar(row, messageField);
    if(state && message && state.message == message)
        return;
    if(state) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        [state reset];
        [CATransaction commit];
    }
    NSDictionary *map = message ? images(message) : nil;
    if(!map)
        return;
    if(!state) {
        state = [FMChatRow new];
        state.row = row;
        state.targets = [NSMutableArray array];
        objc_setAssociatedObject(row, &rowKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    state.view = view;
    state.message = message;
    state.images = map;
    state.matches = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality
                                         valueOptions:NSPointerFunctionsStrongMemory];
    [active addObject:state];
    FMLogFirst(8, "VOD renderer tracking %lu emotes", (unsigned long)(map.count / 2));
    if(!clockLink) {
        clockLink = [CADisplayLink displayLinkWithTarget:FMChatRow.class selector:@selector(tick:)];
        clockLink.preferredFrameRateRange = CAFrameRateRangeMake(15, 15, 15);
        [clockLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    }
}
