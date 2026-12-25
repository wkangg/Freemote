#import "FMChatRow.h"
#import "Log/FMLog.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

static Ivar messageField, textField, reasonsField;
static Class attachmentClass;
static char observerKey;

// Twitch 32.5's native Set<ContentHiddenReason>. The layout task inserts
// tag 0, while explicit hides insert tag 1. Accept only a singleton small
// native table, with its element bytes immediately after the occupancy word.
static BOOL layoutOnly(CALayer *row) {
    const uint8_t *base = (__bridge const void *)row;
    const uint8_t *set = *(const uint8_t *const *)(base + ivar_getOffset(reasonsField));
    if(!set || ((uintptr_t)set & 7) || set[32] > 6 || *(const uint64_t *)(set + 16) != 1)
        return NO;
    unsigned buckets = 1u << set[32];
    const uint8_t *elements = *(const uint8_t *const *)(set + 48);
    if(elements != set + 64)
        return NO;
    uint64_t occupied = *(const uint64_t *)(set + 56) & (UINT64_MAX >> (64 - buckets));
    return occupied && !(occupied & (occupied - 1)) && elements[__builtin_ctzll(occupied)] == 0;
}

// Reuse the backing images. Never copy Twitch's delegates, display links or loaders.
static CALayer *stillLayer(CALayer *source, BOOL includeChildren) {
    CALayer *copy = [CALayer layer];
    copy.bounds = source.bounds;
    copy.anchorPoint = source.anchorPoint;
    copy.position = source.position;
    copy.transform = source.transform;
    copy.contentsScale = source.contentsScale;
    copy.contentsGravity = source.contentsGravity;
    copy.contentsRect = source.contentsRect;
    copy.contents = source.contents;
    copy.opacity = source.opacity;
    copy.masksToBounds = source.masksToBounds;
    if(includeChildren)
        for(CALayer *child in source.sublayers)
            if(!child.hidden && child.contents)
                [copy addSublayer:stillLayer(child, NO)];
    return copy;
}

@interface FMChatRow : NSObject
@property (nonatomic, weak) CALayer *row, *text;
@property (nonatomic, weak) id message;
@property (nonatomic, strong) CALayer *preview;
@property (nonatomic) CFTimeInterval started;
@end

@implementation FMChatRow
static NSHashTable<FMChatRow *> *active;
static CADisplayLink *clockLink;

- (void)clear {
    if(!_preview)
        return;
    [_preview removeFromSuperlayer];
    _preview = nil;
    [active removeObject:self];
    FMLogFirst(10, "Chat row preview removed after %.0f ms", (CACurrentMediaTime() - _started) * 1000);
}

- (void)check {
    CALayer *row = _row;
    if(_preview && (!row || !_text.hidden || !_message || object_getIvar(row, messageField) != _message
                    || !CGRectEqualToRect(row.bounds, _preview.bounds) || !layoutOnly(row)
                    || CACurrentMediaTime() - _started >= 0.5))
        [self clear];
}

+ (void)tick:(CADisplayLink *)link {
    for(FMChatRow *state in active.allObjects)
        [state check];
    if(!active.count) {
        [link invalidate];
        clockLink = nil;
    }
}

- (void)observeValueForKeyPath:(NSString *)path ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    if(context != &observerKey || !NSThread.isMainThread)
        return;
    CALayer *row = _row, *text = _text;
    if(!row || !text || text.superlayer != row)
        return;
    id message = object_getIvar(row, messageField);
    if(!text.hidden) {
        [self clear];
        _message = message;
        return;
    }
    if(_preview)
        return;
    if(!message || message != _message || !text.contents || CGRectIsEmpty(row.bounds) || !layoutOnly(row)) {
        FMLogFirst(10, "Chat row hidden: same message %d, bitmap %d, layout only %d",
                   message && message == _message, text.contents != nil, layoutOnly(row));
        return;
    }
    // Twitch detaches the image layers immediately after setting text.hidden.
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _preview = [CALayer layer];
    _preview.anchorPoint = CGPointZero;
    _preview.position = row.bounds.origin;
    _preview.bounds = row.bounds;
    for(CALayer *layer in row.sublayers) {
        if(layer == text)
            [_preview addSublayer:stillLayer(text, NO)];
        else if(!layer.hidden && [layer isKindOfClass:attachmentClass])
            [_preview addSublayer:stillLayer(layer, YES)];
    }
    [row addSublayer:_preview];
    [CATransaction commit];
    _started = CACurrentMediaTime();
    if(!active)
        active = [NSHashTable weakObjectsHashTable];
    [active addObject:self];
    if(!clockLink) {
        clockLink = [CADisplayLink displayLinkWithTarget:FMChatRow.class selector:@selector(tick:)];
        [clockLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    }
    FMLogFirst(10, "Chat row preview with %lu layers", (unsigned long)_preview.sublayers.count);
}
@end

void FMObserveChatRow(CALayer *row) {
    if(!NSThread.isMainThread)
        return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if(![NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] isEqual:@"32.5"])
            return;
        Class cls = objc_getClass("_TtC6Twitch18MessageStringLayer");
        attachmentClass = objc_getClass("_TtC6Twitch20ImageAttachmentLayer");
        messageField = class_getInstanceVariable(cls, "messageString");
        textField = class_getInstanceVariable(cls, "textLayer");
        reasonsField = class_getInstanceVariable(cls, "contentHiddenReasons");
    });
    if(!messageField || !textField || !reasonsField || !attachmentClass)
        return;
    CALayer *text = object_getIvar(row, textField);
    if(![text isKindOfClass:CALayer.class] || text.superlayer != row)
        return;
    FMChatRow *state = objc_getAssociatedObject(text, &observerKey);
    if(!state) {
        state = [FMChatRow new];
        state.row = row;
        state.text = text;
        if(!text.hidden)
            state.message = object_getIvar(row, messageField);
        objc_setAssociatedObject(text, &observerKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [text addObserver:state forKeyPath:@"hidden" options:0 context:&observerKey];
        FMLogFirst(4, "Watching chat row (initially hidden %d)", text.hidden);
    }
    [state check];
}
