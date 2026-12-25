#import "FMChatRow.h"
#import "FMSharedAnimations.h"
#import "Log/FMLog.h"
#import <objc/runtime.h>

static Class attachmentClass;
static Ivar messageField, contentField, staticField;
static char rowKey;
static FMVODImages resolveImages;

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
@property (nonatomic, strong) NSMapTable *images;
@property (nonatomic, strong) NSMutableArray<FMVODTarget *> *targets;
@property (nonatomic) NSUInteger retries;
@end

@implementation FMChatRow
static NSHashTable<FMChatRow *> *active;
static CADisplayLink *clockLink;

- (void)reset {
    for(FMVODTarget *target in _targets)
        [target restore];
    [_targets removeAllObjects];
    _images = nil;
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
    if(!_images.count && _retries) {
        _images = resolveImages(message);
        if(!--_retries && !_images.count) {
            FMLogFirst(5, "VOD renderer missing message attachments");
            [self reset];
            return;
        }
    }
    NSUInteger used = 0;
    if(!row.hidden && !view.hidden && view.alpha > 0 && CGRectIntersectsRect(view.window.bounds, [view convertRect:view.bounds toView:view.window])) {
        for(CALayer *attachment in row.sublayers) {
            if(attachment.hidden || ![attachment isKindOfClass:attachmentClass])
                continue;
            // Twitch 32.5 ImageAttachmentLayer.Content is { CGRect, MessageStringImageData }.
            const uint8_t *content = (const uint8_t *)(__bridge void *)attachment + ivar_getOffset(contentField);
            id data = (__bridge id)*(void *const *)(content + sizeof(CGRect));
            NSURL *url = data ? [_images objectForKey:data] : nil;
            if(!url)
                continue;
            CALayer *layer = object_getIvar(attachment, staticField);
            if(!layer || layer.superlayer != attachment || layer.hidden || !layer.contents) {
                FMLogFirst(5, "VOD renderer waiting for PNG layer (static %d, children %lu)",
                           layer != nil, (unsigned long)attachment.sublayers.count);
                continue;
            }
            id frame = (__bridge id)FMVODFrame(url, time).CGImage;
            if(!frame)
                continue;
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
                FMLogFirst(8, "VOD renderer animating static attachment");
            }
            used++;
            if(layer.contents != target.frame)
                target.poster = layer.contents;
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
        resolveImages = images;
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
    NSMapTable *map = message ? images(message) : nil;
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
    state.retries = 15;
    [active addObject:state];
    FMLogFirst(8, "VOD renderer tracking %lu image identities", (unsigned long)map.count);
    if(!clockLink) {
        clockLink = [CADisplayLink displayLinkWithTarget:FMChatRow.class selector:@selector(tick:)];
        clockLink.preferredFrameRateRange = CAFrameRateRangeMake(15, 15, 15);
        [clockLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    }
}
