#import "FMEmote.h"

// Splits text at emote names, but only if it contains one: returns NO without calling either block otherwise.
// location is where the piece or name starts in the text, in UTF-16 units. A lone space between an emote and the
// zero-width emote drawn over it is left out.
// afterEmote: the text comes right after an emote, which a zero-width emote at its start goes over.
BOOL FMSplitTextAtEmotes(NSString *text, NSDictionary<NSString *, FMEmote *> *nameRegistry, BOOL afterEmote,
    void (^onText)(NSString *piece, NSUInteger location), void (^onEmote)(NSString *name, NSUInteger location, FMEmote *emote));

// Twitch gives emote positions in code points
NSUInteger FMCodePointCount(NSString *text);
