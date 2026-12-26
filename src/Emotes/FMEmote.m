#import "FMEmote.h"

@implementation FMEmote

- (instancetype)initWithDictData:(NSDictionary *)data emoteType:(EmoteType)type {
    self = [super init];

    if(self) {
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
            _pageURL = [NSURL URLWithString:[@"https://betterttv.com/emotes/" stringByAppendingString:_emoteID]];
            _image1x = [NSURL URLWithString:[NSString stringWithFormat:@"https://cdn.betterttv.net/emote/%@/1x", _emoteID]];
            _image2x = [NSURL URLWithString:[NSString stringWithFormat:@"https://cdn.betterttv.net/emote/%@/2x", _emoteID]];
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
    _pageURL = [NSURL URLWithString:[@"https://7tv.app/emotes/" stringByAppendingString:emoteID]];

    // 7TV serves webp/avif plus gif (animated) or png (static); the app can only decode the latter
    NSString *extension = _isAnimated ? @"gif" : @"png";
    _image1x = [NSURL URLWithString:[NSString stringWithFormat:@"https://cdn.7tv.app/emote/%@/1x.%@", emoteID, extension]];
    _image2x = [NSURL URLWithString:[NSString stringWithFormat:@"https://cdn.7tv.app/emote/%@/2x.%@", emoteID, extension]];
    return YES;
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