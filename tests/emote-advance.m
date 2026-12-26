// Run with sh tests/emote-advance.sh. Use Foundation's attributed string for attachment lookups.
#import "FMEmote.h"
#include <assert.h>
#include <math.h>

#ifdef GNUSTEP
typedef NSSize CGSize;
#endif
#define NSTextStorage NSMutableAttributedString
#define NSTextAttachment TestAttachment
#define NSAttachmentAttributeName @"attachment"
#define FMLogFirst(...)

@interface NSTextAttachment : NSObject
@property NSRect bounds;
@end
@implementation NSTextAttachment @end

@interface TWMessageEmoteToken : NSObject
@property (copy) NSString *emoteId;
@end
@implementation TWMessageEmoteToken @end

@interface TestManager : NSObject
@property (copy) NSDictionary *emoteRegistry;
@end
@implementation TestManager @end
static TestManager *emoteManager;

#include "layout.h"

static TWMessageEmoteToken *token(NSString *name) {
    TWMessageEmoteToken *token = [TWMessageEmoteToken new];
    token.emoteId = name;
    return token;
}

static void attach(NSTextStorage *text, NSUInteger index, CGFloat width) {
    NSTextAttachment *attachment = [NSTextAttachment new];
    attachment.bounds = NSMakeRect(0, 0, width, 20);
    [text addAttribute:NSAttachmentAttributeName value:attachment range:NSMakeRange(index, 1)];
}

static void checkStack(void) {
    FMEmote *overlay = [FMEmote new];
    overlay.isZeroWidth = YES;
    emoteManager.emoteRegistry = @{@"7tvzw": overlay};
    TWMessageEmoteToken *top = token(@"freemote_7tvzw");
    NSMutableDictionary *tokens = [@{@0: token(@"twitch"), @1: top, @2: top, @3: top, @4: top,
                                     @5: token(@"freemote_unknown")} mutableCopy];
    NSTextStorage *text = [[NSTextStorage alloc] initWithString:@"abcdef"];
    CGFloat widths[] = {6.25, 18.5, 40.5, 10.25, 34.5, 100};
    // Starts within the stack are 0, 11, 11, 15.125 and 15.125. An aligned glyph still needs 0.01pt.
    CGFloat advances[] = {11, 0.01, 4.125, 0.01, 25.375, 100};
    for(NSUInteger i = 0; i < text.length; i++)
        attach(text, i, widths[i]);
    for(NSUInteger i = 0; i < text.length; i++)
        assert(emoteAdvance(tokens, text, i, NSMakeSize(widths[i], 20)) == advances[i]);

    // Missing attachment data counts as zero for a neighbor. The current glyph uses its proposed size.
    [text removeAttribute:NSAttachmentAttributeName range:NSMakeRange(1, 1)];
    assert(emoteAdvance(tokens, text, 0, NSMakeSize(6.25, 20)) == 20.25);
    assert(emoteAdvance(tokens, text, 1, NSMakeSize(18.5, 20)) == 0.01);
    attach(text, 1, 18.5);
    [tokens removeObjectForKey:@2];
    assert(emoteAdvance(tokens, text, 1, NSMakeSize(18.5, 20)) == 18.5);
    assert(emoteAdvance(tokens, text, 4, NSMakeSize(34.5, 20)) == 34.5);
    [tokens removeObjectForKey:@0];
    assert(emoteAdvance(tokens, text, 1, NSMakeSize(12.75, 20)) == 12.75);
}

@interface TestFFZEmote : FMEmote
@property NSUInteger reads;
@end
@implementation TestFFZEmote
- (double)aspectRatio {
    _reads++;
    return [super aspectRatio];
}
@end

static void checkLateSizes(void) {
    TestFFZEmote *base = [TestFFZEmote new];
    FMEmote *overlay = [FMEmote new];
    overlay.isZeroWidth = YES;
    overlay.aspectRatio = 1;
    // The token past the end of the text must never cause an out-of-bounds attribute lookup.
    TWMessageEmoteToken *top = token(@"freemote_7tvzw");
    NSDictionary *tokens = @{@0: token(@"freemote_1ffz_100"), @1: top, @2: top};
    NSTextStorage *text = [[NSTextStorage alloc] initWithString:@"ab"];
    attach(text, 0, 65.625);
    attach(text, 1, 100);
    emoteManager.emoteRegistry = @{};
    assert(emoteAdvance(tokens, text, 0, NSMakeSize(22.25, 30)) == 22.25);
    emoteManager.emoteRegistry = @{@"1ffz": base, @"7tvzw": overlay};
    assert(emoteAdvance(tokens, text, 0, NSMakeSize(22.25, 30)) == 1.125);
    assert(emoteAdvance(tokens, text, 1, NSMakeSize(12, 10)) == 37.8125);

    // Each callback reads the updated ratio once, using the proposed height here and the stored height next.
    base.aspectRatio = 2.03125;
    base.reads = 0;
    assert(emoteAdvance(tokens, text, 0, NSMakeSize(22.25, 30)) == 20);
    assert(base.reads == 1);
    assert(emoteAdvance(tokens, text, 1, NSMakeSize(12, 10)) == 25);
    assert(base.reads == 2);
}

int main(void) {
    @autoreleasepool {
        emoteManager = [TestManager new];
        checkStack();
        checkLateSizes();
    }
}
