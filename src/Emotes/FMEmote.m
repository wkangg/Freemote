#import "FMEmote.h"
#import <os/lock.h>
#import <stdatomic.h>

@implementation FMEmote {
    // Keep the original provider ID (without our registry suffix) and format, even if the public properties change.
    NSString *_urlID;
    NSString *_sevenTVExtension;
    os_unfair_lock _urlLock;
    atomic_bool _needsImage1x, _needsImage2x, _needsPageURL;
}

@synthesize image1x = _image1x, image2x = _image2x, pageURL = _pageURL;

- (instancetype)initWithDictData:(NSDictionary *)data emoteType:(EmoteType)type {
    self = [super init];

    if(self) {
        _urlLock = (os_unfair_lock)OS_UNFAIR_LOCK_INIT;
        _emoteType = type;

        if(type == SevenTV || type == SevenTVGlobal)
            return [self loadSevenTVData:data] ? self : nil;
        
        NSString *code = data[@"code"];
        id emoteID = data[@"id"]; // a number for FFZ, a string for BTTV
        if([emoteID isKindOfClass:[NSNumber class]])
            emoteID = [emoteID stringValue];
        if(![code isKindOfClass:[NSString class]] || ![emoteID isKindOfClass:[NSString class]])
            return nil;
        _emoteText = code;
        _emoteID = emoteID;
        
        if(data[@"imageType"] && [data[@"imageType"] isKindOfClass:[NSString class]])
            _isAnimated = [data[@"imageType"] isEqualToString:@"gif"];

        // Shared BTTV emotes and FFZ emotes say who uploaded them; a channel's own BTTV emotes don't
        NSDictionary *user = data[@"user"];
        if([user isKindOfClass:[NSDictionary class]] && [user[@"displayName"] isKindOfClass:[NSString class]])
            _ownerName = user[@"displayName"];

        if([data[@"images"] isKindOfClass:[NSDictionary class]]) {
            _pageURL = [NSURL URLWithString:[@"https://www.frankerfacez.com/emoticon/" stringByAppendingString:_emoteID]];
            //Emotes like this are ffz emotes, which have IDs that conflict with the default twitch emotes
            //To make them unique I add "ffz" to the end of the ID
            _emoteID = [_emoteID stringByAppendingString:@"ffz"];
            if(data[@"images"][@"1x"] && [data[@"images"][@"1x"] isKindOfClass:[NSString class]])
                _image1x = [NSURL URLWithString:data[@"images"][@"1x"]];
            if(data[@"images"][@"2x"] && [data[@"images"][@"2x"] isKindOfClass:[NSString class]])
                _image2x = [NSURL URLWithString:data[@"images"][@"2x"]];
        } else {
            [self prepareURLsForID:_emoteID];
            // BTTV only gives a size for emotes that aren't square, like AngelThump's 84x28
            if([data[@"width"] isKindOfClass:[NSNumber class]] && [data[@"height"] isKindOfClass:[NSNumber class]]
               && [data[@"height"] doubleValue] > 0)
                _aspectRatio = [data[@"width"] doubleValue] / [data[@"height"] doubleValue];
        }
    }

    return self;
}

// 7TV emote set entry: {id, name (the alias used in this set), flags, data: {animated, owner: {display_name},
// host: {files: [{width, height}, ...]}, ...}}
- (BOOL)loadSevenTVData:(NSDictionary *)data {
    NSString *emoteID = data[@"id"];
    NSString *name = data[@"name"];
    NSDictionary *emoteData = data[@"data"];
    if(![emoteID isKindOfClass:[NSString class]] || ![name isKindOfClass:[NSString class]])
        return NO;

    _emoteText = name;
    // The set's own flag, so a channel can turn it off for an emote that's zero-width by default
    _isZeroWidth = [data[@"flags"] isKindOfClass:[NSNumber class]] && ([data[@"flags"] integerValue] & 1);
    // Suffixed like FFZ IDs so they can't collide with other providers, or with the same emote in a channel that has the
    // flag set differently
    _emoteID = [emoteID stringByAppendingString:_isZeroWidth ? @"7tvzw" : @"7tv"];
    if([emoteData isKindOfClass:[NSDictionary class]]) {
        _isAnimated = [emoteData[@"animated"] isKindOfClass:[NSNumber class]] && [emoteData[@"animated"] boolValue];
        NSDictionary *owner = emoteData[@"owner"];
        if([owner isKindOfClass:[NSDictionary class]] && [owner[@"display_name"] isKindOfClass:[NSString class]])
            _ownerName = owner[@"display_name"];
        // Every file is the same image at a different scale
        NSDictionary *host = emoteData[@"host"];
        NSArray *files = [host isKindOfClass:[NSDictionary class]] ? host[@"files"] : nil;
        NSDictionary *file = [files isKindOfClass:[NSArray class]] ? files.firstObject : nil;
        if([file isKindOfClass:[NSDictionary class]] && [file[@"width"] isKindOfClass:[NSNumber class]]
           && [file[@"height"] isKindOfClass:[NSNumber class]] && [file[@"height"] doubleValue] > 0)
            _aspectRatio = [file[@"width"] doubleValue] / [file[@"height"] doubleValue];
    }
    [self prepareURLsForID:emoteID];
    // 7TV serves webp/avif plus gif (animated) or png (static); the app can only decode the latter
    _sevenTVExtension = _isAnimated ? @"gif" : @"png";
    return YES;
}

- (void)prepareURLsForID:(NSString *)emoteID {
    _urlID = [emoteID copy];
    atomic_init(&_needsImage1x, true);
    atomic_init(&_needsImage2x, true);
    atomic_init(&_needsPageURL, true);
}

// Chat and the picker can request the same URL concurrently. Publish each result (including nil) once,
// so subsequent reads don't need the lock. FFZ provides explicit URLs, so its flags stay clear.
- (void)loadURL:(NSURL *__strong *)url pending:(atomic_bool *)pending scale:(NSString *)scale {
    os_unfair_lock_lock(&_urlLock);
    if(atomic_load(pending)) {
        NSString *string;
        if(!scale) {
            NSString *prefix = _sevenTVExtension ? @"https://7tv.app/emotes/" : @"https://betterttv.com/emotes/";
            string = [prefix stringByAppendingString:_urlID];
        } else if(_sevenTVExtension) {
            string = [NSString stringWithFormat:@"https://cdn.7tv.app/emote/%@/%@.%@", _urlID, scale, _sevenTVExtension];
        } else {
            string = [NSString stringWithFormat:@"https://cdn.betterttv.net/emote/%@/%@", _urlID, scale];
        }
        *url = [NSURL URLWithString:string];
        atomic_store(pending, false);
    }
    os_unfair_lock_unlock(&_urlLock);
}

- (NSURL *)image1x {
    if(atomic_load(&_needsImage1x))
        [self loadURL:&_image1x pending:&_needsImage1x scale:@"1x"];
    return _image1x;
}

- (void)setImage1x:(NSURL *)url {
    _image1x = url;
    atomic_store(&_needsImage1x, false);
}

- (NSURL *)image2x {
    if(atomic_load(&_needsImage2x))
        [self loadURL:&_image2x pending:&_needsImage2x scale:@"2x"];
    return _image2x;
}

- (void)setImage2x:(NSURL *)url {
    _image2x = url;
    atomic_store(&_needsImage2x, false);
}

- (NSURL *)pageURL {
    if(atomic_load(&_needsPageURL))
        [self loadURL:&_pageURL pending:&_needsPageURL scale:nil];
    return _pageURL;
}

- (void)setPageURL:(NSURL *)url {
    _pageURL = url;
    atomic_store(&_needsPageURL, false);
}

- (BOOL)isGlobal {
    return _emoteType == BTTVGlobal || _emoteType == FFZGlobal || _emoteType == SevenTVGlobal;
}

- (NSString *)providerName {
    return _emoteType == BTTV || _emoteType == BTTVGlobal ? @"BetterTTV"
        : _emoteType == FFZ || _emoteType == FFZGlobal ? @"FrankerFaceZ" : @"7TV";
}

- (NSString *)emoteDescription {
    NSString *description = [NSString stringWithFormat:@"%@ %@ Emote", self.providerName, self.isGlobal ? @"Global" : @"Channel"];
    return _ownerName.length ? [description stringByAppendingFormat:@" by %@", _ownerName] : description;
}

@end