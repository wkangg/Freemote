#import "FMEmoteManager.h"
#import "Log/FMLog.h"
#import "Settings/FMSettings.h"

@interface FMEmoteManager ()
// Channels whose requests have all finished. Their emotes are published as each request finishes, before this.
@property (atomic, copy) NSSet<NSString *> *loadedChannelIDs;
// Replaced wholesale on update, like the public registries
@property (atomic, copy) NSDictionary<NSString *, FMEmote *> *globalNameRegistry;
@end

@implementation FMEmoteManager {
    // Both shared by every load, since a late response can arrive during another one. Only under @synchronized(self).
    NSMutableArray<NSArray<FMEmote *> *> *_globalLists; // BTTV, FFZ, 7TV
    NSMutableDictionary<NSString *, NSNumber *> *_ffzAspectRatios; // by emote ID
}

- (id)init {
    self = [super init];

    if(self) {
        _httpClient = [[FMHTTPClient alloc] init];
        _emoteRegistry = @{};
        _channelNameRegistries = @{};
        _globalNameRegistry = @{};
        _loadedChannelIDs = [NSSet set];
        _globalLists = [@[@[], @[], @[]] mutableCopy];
        _ffzAspectRatios = [NSMutableDictionary dictionary];
    }

    return self;
}

- (void)loadEmotesForChannel:(NSString *)channelID {
    // Fetch everything in parallel and publish each provider's emotes as soon as its request finishes, so a slow
    // provider doesn't hold up the others. Returns once they're all in, which native chat history and VOD chat wait on.
    FMHTTPClient *httpClient = _httpClient;
    BOOL needsGlobals = self.globalNameRegistry.count == 0;
    // Each provider's emotes once its request is done, in name precedence order: later lists win a name, so channel
    // emotes win over globals with the same name
    NSMutableArray<NSArray<FMEmote *> *> *globalLists = _globalLists;
    NSMutableArray<NSArray<FMEmote *> *> *channelLists = [@[@[], @[], @[]] mutableCopy];

    dispatch_group_t group = dispatch_group_create();
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    // A provider turned off in settings is never fetched, so its lists stay empty
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    BOOL bttv = [defaults boolForKey:FMBTTVEnabledKey], ffz = [defaults boolForKey:FMFFZEnabledKey], sevenTV = [defaults boolForKey:FMSevenTVEnabledKey];
    // A provider that answered with its saved emotes is published again when its new ones arrive, even after this returns
    void (^fetch)(NSMutableArray *, NSUInteger, void (^)(FMJSONHandler), NSArray *(^)(id)) = ^(NSMutableArray *lists, NSUInteger index, void (^request)(FMJSONHandler), NSArray *(^parse)(id)) {
        FMJSONHandler publish = ^(id info) {
            NSArray<FMEmote *> *emotes = parse(info);
            @synchronized(self) {
                // An answer without emotes doesn't take away the globals there already are
                if(emotes.count || lists != globalLists)
                    lists[index] = emotes;
                [self publishEmotes:emotes channelID:channelID globals:lists == globalLists ? nil : self.globalNameRegistry channelLists:channelLists];
            }
            // Even with none of its own: the first publish is what gives a channel its table (globals included)
            [self emotesChangedForChannel:channelID globals:lists == globalLists];
        };
        dispatch_group_async(group, queue, ^{ request(publish); });
    };
    if(needsGlobals && bttv)
        fetch(globalLists, 0, ^(FMJSONHandler handler) { [httpClient bttvGlobalEmotesWithHandler:handler]; }, ^NSArray *(id info) { return [self emotesFromInfo:info type:BTTVGlobal]; });
    if(needsGlobals && ffz)
        fetch(globalLists, 1, ^(FMJSONHandler handler) { [httpClient ffzGlobalEmotesWithHandler:handler]; }, ^NSArray *(id info) { return [self emotesFromInfo:info type:FFZGlobal]; });
    if(needsGlobals && sevenTV)
        fetch(globalLists, 2, ^(FMJSONHandler handler) { [httpClient sevenTVGlobalEmotesWithHandler:handler]; }, ^NSArray *(id info) {
            return [self emotesFromInfo:[info isKindOfClass:[NSDictionary class]] ? info[@"emotes"] : nil type:SevenTVGlobal];
        });
    if(bttv)
        fetch(channelLists, 0, ^(FMJSONHandler handler) { [httpClient bttvEmoteInformationForChannelID:channelID handler:handler]; }, ^NSArray *(id info) {
            if(![info isKindOfClass:[NSDictionary class]])
                return @[];
            return [[self emotesFromInfo:info[@"channelEmotes"] type:BTTV] arrayByAddingObjectsFromArray:[self emotesFromInfo:info[@"sharedEmotes"] type:BTTV]];
        });
    if(ffz)
        fetch(channelLists, 1, ^(FMJSONHandler handler) { [httpClient ffzEmoteInformationForChannelID:channelID handler:handler]; }, ^NSArray *(id info) { return [self emotesFromInfo:info type:FFZ]; });
    if(sevenTV)
        fetch(channelLists, 2, ^(FMJSONHandler handler) { [httpClient sevenTVEmoteInformationForChannelID:channelID handler:handler]; }, ^NSArray *(id info) {
            id emoteSet = [info isKindOfClass:[NSDictionary class]] ? info[@"emote_set"] : nil;
            return [self emotesFromInfo:[emoteSet isKindOfClass:[NSDictionary class]] ? emoteSet[@"emotes"] : nil type:SevenTV];
        });
    // FFZ's own API is often several seconds slower and only adds sizes, so it isn't allowed to hold up the emotes
    __block id ffzGlobalSets, ffzRoom;
    dispatch_group_t sizeGroup = dispatch_group_create();
    if(needsGlobals && ffz)
        dispatch_group_async(sizeGroup, queue, ^{ ffzGlobalSets = [httpClient ffzGlobalSets]; });
    if(ffz)
        dispatch_group_async(sizeGroup, queue, ^{ ffzRoom = [httpClient ffzRoomForChannelID:channelID]; });
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);

    @synchronized(self) { // a late response can still replace a list
        if(needsGlobals)
            FMLog("Global emotes: BTTV %lu, FFZ %lu, 7TV %lu", (unsigned long)globalLists[0].count, (unsigned long)globalLists[1].count, (unsigned long)globalLists[2].count);
        // 0 for a provider usually means the channel has no account there (or the request failed, logged above)
        FMLog("Channel %@ emotes: BTTV %lu, FFZ %lu, 7TV %lu", channelID, (unsigned long)channelLists[0].count, (unsigned long)channelLists[1].count, (unsigned long)channelLists[2].count);
    }
    self.loadedChannelIDs = [self.loadedChannelIDs setByAddingObject:channelID];

    // Sizes land on the same emote objects, so messages after this show FFZ emotes at their own size
    dispatch_group_notify(sizeGroup, queue, ^{
        @synchronized(self) {
            if(needsGlobals)
                [self addFFZSizes:ffzGlobalSets];
            [self addFFZSizes:ffzRoom];
        }
        // Our emote IDs carry the width, so the names are sent again with the new ones
        [self emotesChangedForChannel:channelID globals:needsGlobals];
    });
}

// Globals are in every channel's table
- (void)emotesChangedForChannel:(NSString *)channelID globals:(BOOL)globals {
    void (^channelEmotesChanged)(NSString *) = self.channelEmotesChanged;
    if(!channelEmotesChanged)
        return;
    for(NSString *changedID in globals ? self.channelNameRegistries.allKeys : @[channelID])
        channelEmotesChanged(changedID);
}

// Adds the emotes from a request that just finished, and rebuilds the channel's name registry from every list so
// far (and the global one too, if `globals` is nil). Only under @synchronized(self).
- (void)publishEmotes:(NSArray<FMEmote *> *)emotes channelID:(NSString *)channelID globals:(NSDictionary *)globals
         channelLists:(NSArray<NSArray<FMEmote *> *> *)channelLists {
    NSMutableDictionary *nameRegistry = [NSMutableDictionary dictionary];
    BOOL globalsChanged = !globals;
    if(globalsChanged) {
        for(NSArray<FMEmote *> *list in _globalLists)
            for(FMEmote *emote in list)
                nameRegistry[emote.emoteText] = emote;
        globals = [nameRegistry copy];
    } else {
        [nameRegistry addEntriesFromDictionary:globals];
    }
    for(NSArray<FMEmote *> *list in channelLists)
        for(FMEmote *emote in list)
            nameRegistry[emote.emoteText] = emote;

    // Emote IDs are unique across channels and providers, so one ID registry holds everything
    NSMutableDictionary<NSString *, FMEmote *> *registry = [self.emoteRegistry mutableCopy];
    for(FMEmote *emote in emotes) {
        // FFZ's sizes come separately, and can be in before a late response
        NSNumber *ratio = _ffzAspectRatios[emote.emoteID];
        if(ratio)
            emote.aspectRatio = ratio.doubleValue;
        registry[emote.emoteID] = emote;
    }
    NSMutableDictionary<NSString *, NSDictionary<NSString *, FMEmote *> *> *channelNameRegistries = [self.channelNameRegistries mutableCopy];
    // Channels that loaded before these globals arrived get them too, under their own emotes
    if(globalsChanged) {
        for(NSString *otherID in self.channelNameRegistries) {
            NSMutableDictionary<NSString *, FMEmote *> *names = [globals mutableCopy];
            [self.channelNameRegistries[otherID] enumerateKeysAndObjectsUsingBlock:^(NSString *name, FMEmote *emote, BOOL *stop) {
                if(!emote.isGlobal)
                    names[name] = emote;
            }];
            channelNameRegistries[otherID] = names;
        }
    }
    channelNameRegistries[channelID] = nameRegistry;

    // ID registry first: a message can only use a name once its image URL resolves
    self.emoteRegistry = registry;
    self.globalNameRegistry = globals;
    self.channelNameRegistries = channelNameRegistries;
}

- (BOOL)hasEmotesForChannel:(NSString *)channelID {
    return [self.loadedChannelIDs containsObject:channelID];
}

- (NSDictionary<NSString *, FMEmote *> *)emoteNameRegistryForChannel:(NSString *)channelID {
    return (channelID ? self.channelNameRegistries[channelID] : nil) ?: self.globalNameRegistry;
}

- (NSArray<FMEmote *> *)emotesFromInfo:(id)emoteInfo type:(EmoteType)type {
    // Error responses (e.g. unknown channel) are dictionaries rather than arrays
    if(![emoteInfo isKindOfClass:[NSArray class]])
        return @[];

    NSMutableArray<FMEmote *> *emotes = [NSMutableArray array];
    for(NSDictionary *emoteDict in emoteInfo) {
        if(![emoteDict isKindOfClass:[NSDictionary class]])
            continue;
        FMEmote *emote = [[FMEmote alloc] initWithDictData:emoteDict emoteType:type];
        if(emote.emoteID && emote.emoteText)
            [emotes addObject:emote];
    }
    return emotes;
}

// FFZ API response: {sets: {<set ID>: {emoticons: [{id, width, height, ...}]}}}. Keeps the FFZ emotes' aspect
// ratios, and sets them on the ones already in the registry. Only under @synchronized(self).
- (void)addFFZSizes:(id)ffzInfo {
    NSDictionary *sets = [ffzInfo isKindOfClass:[NSDictionary class]] ? ffzInfo[@"sets"] : nil;
    if(![sets isKindOfClass:[NSDictionary class]])
        return;

    NSUInteger count = 0;
    for(NSDictionary *set in sets.allValues) {
        NSArray *emoticons = [set isKindOfClass:[NSDictionary class]] ? set[@"emoticons"] : nil;
        if(![emoticons isKindOfClass:[NSArray class]])
            continue;
        for(NSDictionary *emoticon in emoticons) {
            if(![emoticon isKindOfClass:[NSDictionary class]] || ![emoticon[@"id"] isKindOfClass:[NSNumber class]]
               || ![emoticon[@"width"] isKindOfClass:[NSNumber class]] || ![emoticon[@"height"] isKindOfClass:[NSNumber class]]
               || [emoticon[@"height"] doubleValue] <= 0)
                continue;
            // Same ID suffix as FMEmote gives FFZ emotes
            NSString *emoteID = [[emoticon[@"id"] stringValue] stringByAppendingString:@"ffz"];
            double ratio = [emoticon[@"width"] doubleValue] / [emoticon[@"height"] doubleValue];
            _ffzAspectRatios[emoteID] = @(ratio);
            self.emoteRegistry[emoteID].aspectRatio = ratio;
            count++;
        }
    }
    FMLog("FFZ sizes for %lu emotes", (unsigned long)count);
}

- (NSURL *)imageURLForEmoteID:(NSString *)emoteID {
    FMEmote *emote = self.emoteRegistry[emoteID];
    // Reduce the pixels decoded per frame when chat repeats the same 7TV GIF.
    if(emote.isAnimated && (emote.emoteType == SevenTV || emote.emoteType == SevenTVGlobal))
        return emote.image1x ?: emote.image2x;
    return emote.image2x ?: emote.image1x;
}

@end
