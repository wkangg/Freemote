#import "FMEmoteManager.h"
#import "FMUtilities.h"
#import "Log/FMLog.h"
#import "Settings/FMSettings.h"

// How long until a failed request is tried again. Doubles with each failure in a row, up to the maximum.
#define FMRetryDelay 10
#define FMMaxRetryDelay 600

@interface FMEmoteManager ()
// Channels whose requests have all finished or failed once. Their emotes are published as each request finishes, before
// this.
@property (atomic, copy) NSSet<NSString *> *loadedChannelIDs;
// Replaced wholesale on update, like the public registries
@property (atomic, copy) NSDictionary<NSString *, FMEmote *> *globalNameRegistry;
@property (atomic, copy) NSDictionary<NSString *, NSDictionary<NSString *, FMEmote *> *> *confirmedNames;
@end

enum { FMEmoteBucketCount = 64 };

@implementation FMEmoteManager {
    // Keep table growth local to one bucket so a resize rarely blocks a layout lookup.
    NSMutableDictionary<NSString *, FMEmote *> *_emoteBuckets[FMEmoteBucketCount];
    dispatch_queue_t _queue; // serial. The registries are only written, and everything below only used, on it.
    // Each provider's emotes so far (BTTV, FFZ, 7TV), in name precedence order: later lists win a name
    NSMutableArray<NSArray<FMEmote *> *> *_globalLists;
    NSMutableDictionary<NSString *, NSMutableArray<NSArray<FMEmote *> *> *> *_channelLists; // by channel ID
    NSHashTable<NSArray *> *_previews; // provider lists still waiting for a live answer or the normal fallback
    // Entered until each request has finished or failed once. There from when the load starts, so it only starts once.
    dispatch_group_t _globalLoads;
    NSMutableDictionary<NSString *, dispatch_group_t> *_channelLoads; // by channel ID
    NSMutableDictionary<NSString *, NSNumber *> *_ffzAspectRatios; // by emote ID
}

- (id)init {
    self = [super init];

    if(self) {
        _httpClient = [[FMHTTPClient alloc] init];
        for(NSUInteger i = 0; i < FMEmoteBucketCount; i++)
            _emoteBuckets[i] = [NSMutableDictionary dictionary];
        _channelNameRegistries = @{};
        _confirmedNames = @{};
        _previews = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
        _globalNameRegistry = @{};
        _loadedChannelIDs = [NSSet set];
        _queue = dispatch_queue_create("com.gilesgc.freemote.emotes", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
        _globalLists = [@[@[], @[], @[]] mutableCopy];
        _channelLists = [NSMutableDictionary dictionary];
        _channelLoads = [NSMutableDictionary dictionary];
        _ffzAspectRatios = [NSMutableDictionary dictionary];
    }

    return self;
}

- (void)loadEmotesForChannel:(NSString *)channelID completion:(dispatch_block_t)completion {
    dispatch_async(_queue, ^{
        if(!self->_globalLoads)
            [self loadGlobals];
        if(!self->_channelLoads[channelID])
            [self loadChannel:channelID];
        if(completion)
            dispatch_group_notify(self->_channelLoads[channelID], self->_queue, completion);
    });
}

// Only on _queue. A provider turned off in settings is never fetched, so its lists stay empty.
- (void)loadGlobals {
    FMHTTPClient *httpClient = _httpClient;
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    dispatch_group_t loads = _globalLoads = dispatch_group_create();
    if([defaults boolForKey:FMBTTVEnabledKey])
        [self loadList:0 channelID:nil loads:loads request:^(FMJSONHandler handler) { [httpClient bttvGlobalEmotesWithHandler:handler]; } parse:^NSArray *(id info) { return [self emotesFromInfo:info type:BTTVGlobal]; }];
    if([defaults boolForKey:FMFFZEnabledKey]) {
        [self loadList:1 channelID:nil loads:loads request:^(FMJSONHandler handler) { [httpClient ffzGlobalEmotesWithHandler:handler]; } parse:^NSArray *(id info) { return [self emotesFromInfo:info type:FFZGlobal]; }];
        [self loadFFZSizesForChannel:nil request:^(FMJSONHandler handler) { [httpClient ffzGlobalSetsWithHandler:handler]; }];
    }
    if([defaults boolForKey:FMSevenTVEnabledKey])
        [self loadList:2 channelID:nil loads:loads request:^(FMJSONHandler handler) { [httpClient sevenTVGlobalEmotesWithHandler:handler]; } parse:^NSArray *(id info) { return [self emotesFromInfo:info[@"emotes"] type:SevenTVGlobal]; }];
    dispatch_group_notify(loads, _queue, ^{
        FMLog("Global emotes: BTTV %lu, FFZ %lu, 7TV %lu", (unsigned long)self->_globalLists[0].count, (unsigned long)self->_globalLists[1].count, (unsigned long)self->_globalLists[2].count);
    });
}

// Only on _queue. Fetches everything in parallel and publishes each provider's emotes as soon as its request finishes,
// so a slow provider doesn't hold up the others.
- (void)loadChannel:(NSString *)channelID {
    NSDate *start = [NSDate date];
    FMHTTPClient *httpClient = _httpClient;
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSMutableArray<NSArray<FMEmote *> *> *lists = _channelLists[channelID] = [@[@[], @[], @[]] mutableCopy];
    dispatch_group_t loads = _channelLoads[channelID] = dispatch_group_create();
    if([defaults boolForKey:FMBTTVEnabledKey])
        [self loadList:0 channelID:channelID loads:loads request:^(FMJSONHandler handler) { [httpClient bttvEmoteInformationForChannelID:channelID handler:handler]; } parse:^NSArray *(id info) {
            return [[self emotesFromInfo:info[@"channelEmotes"] type:BTTV] arrayByAddingObjectsFromArray:[self emotesFromInfo:info[@"sharedEmotes"] type:BTTV]];
        }];
    if([defaults boolForKey:FMFFZEnabledKey]) {
        [self loadList:1 channelID:channelID loads:loads request:^(FMJSONHandler handler) { [httpClient ffzEmoteInformationForChannelID:channelID handler:handler]; } parse:^NSArray *(id info) { return [self emotesFromInfo:info type:FFZ]; }];
        [self loadFFZSizesForChannel:channelID request:^(FMJSONHandler handler) { [httpClient ffzRoomForChannelID:channelID handler:handler]; }];
    }
    if([defaults boolForKey:FMSevenTVEnabledKey])
        [self loadList:2 channelID:channelID loads:loads request:^(FMJSONHandler handler) { [httpClient sevenTVEmoteInformationForChannelID:channelID handler:handler]; } parse:^NSArray *(id info) { return [self emotesFromInfo:FMValueAtPath(info, @[@"emote_set", @"emotes"]) type:SevenTV]; }];
    // The globals are part of the channel's emotes
    dispatch_group_enter(loads);
    dispatch_group_notify(_globalLoads, _queue, ^{
        dispatch_group_leave(loads);
    });
    dispatch_group_notify(loads, _queue, ^{
        // 0 for a provider usually means the channel has no account there (or the request failed, logged by the client)
        FMLog("Channel %@ emotes: BTTV %lu, FFZ %lu, 7TV %lu (%.1fs)", channelID, (unsigned long)lists[0].count, (unsigned long)lists[1].count, (unsigned long)lists[2].count, -start.timeIntervalSinceNow);
        self.loadedChannelIDs = [self.loadedChannelIDs setByAddingObject:channelID];
    });
}

// Loads one provider's emotes, for a channel or (channelID nil) its globals
- (void)loadList:(NSUInteger)index channelID:(NSString *)channelID loads:(dispatch_group_t)loads request:(void (^)(FMJSONHandler))request parse:(NSArray<FMEmote *> *(^)(id info))parse {
    dispatch_group_enter(loads);
    __block BOOL answered = NO;
    __block id pendingInfo = nil;
    [self sendRequest:request failures:0 handler:^(id info, FMRequestState state) {
        // Retries can replace the first answer only on success. Don't keep saved JSON across retries.
        BOOL preview = state == FMRequestPreview;
        BOOL unchanged = pendingInfo && (pendingInfo == info || [pendingInfo isEqual:info]);
        pendingInfo = !answered && (preview || state == FMRequestPending) ? info : nil;
        if(answered && state != FMRequestSucceeded)
            return;
        BOOL first = !answered && !preview;
        if(first)
            answered = YES;
        NSArray<FMEmote *> *emotes = unchanged ? nil : info ? parse(info) : @[];
        dispatch_async(self->_queue, ^{
            NSMutableArray *lists = channelID ? self->_channelLists[channelID] : self->_globalLists;
            if(unchanged && !first) {
                // The fallback already published these names, but another channel may have replaced a shared ID since.
                if([self registerIDs:lists[index]])
                    [self emotesChangedForChannel:channelID];
                return;
            }
            NSArray<FMEmote *> *previous = lists[index];
            BOOL replacesPreview = emotes && [self->_previews containsObject:previous];
            [self->_previews removeObject:previous];
            // Promote an unchanged preview in place. A live empty list or channel 404 clears its names.
            if(emotes)
                lists[index] = emotes;
            if(preview && emotes.count)
                [self->_previews addObject:emotes];
            // Even with none of its own: the first publish is what gives a channel its table (globals included)
            BOOL updatedIDs = [self publishEmotes:lists[index] channelID:channelID];
            if(replacesPreview)
                [self withdrawIDs:previous];
            if(!unchanged || updatedIDs)
                [self emotesChangedForChannel:channelID];
            if(first)
                dispatch_group_leave(loads);
        });
    }];
}

// FFZ's own API is often several seconds slower and only adds sizes, so nothing waits for it
- (void)loadFFZSizesForChannel:(NSString *)channelID request:(void (^)(FMJSONHandler))request {
    [self sendRequest:request failures:0 handler:^(id info, FMRequestState state) {
        if(!info)
            return;
        dispatch_async(self->_queue, ^{
            // Sizes land on the same emote objects, so messages after this show FFZ emotes at their own size
            [self addFFZSizes:info];
            // Our emote IDs carry the width, so the names are sent again with the new ones
            [self emotesChangedForChannel:channelID];
        });
    }];
}

// Sends the request, and again later for as long as it fails. The handler gets every attempt's answers.
- (void)sendRequest:(void (^)(FMJSONHandler))request failures:(NSUInteger)failures handler:(FMJSONHandler)handler {
    request(^(id info, FMRequestState state) {
        handler(info, state);
        if(state != FMRequestFailed)
            return;
        double delay = MIN(FMRetryDelay * pow(2, failures), FMMaxRetryDelay);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            [self sendRequest:request failures:failures + 1 handler:handler];
        });
    });
}

// channelID: nil for globals, which are in every channel's table
- (void)emotesChangedForChannel:(NSString *)channelID {
    void (^channelEmotesChanged)(NSString *) = self.channelEmotesChanged;
    if(!channelEmotesChanged)
        return;
    for(NSString *changedID in channelID ? @[channelID] : self.channelNameRegistries.allKeys)
        channelEmotesChanged(changedID);
}

// The emotes in the lists by name, on top of the ones in names
static NSDictionary<NSString *, FMEmote *> *addNames(NSDictionary<NSString *, FMEmote *> *names, NSArray<NSArray<FMEmote *> *> *lists, NSHashTable *skip) {
    NSMutableDictionary<NSString *, FMEmote *> *nameRegistry = [names mutableCopy];
    for(NSArray<FMEmote *> *list in lists) {
        if([skip containsObject:list])
            continue;
        for(FMEmote *emote in list)
            nameRegistry[emote.emoteText] = emote;
    }
    return nameRegistry;
}

// Makes the emotes available by ID, and returns whether any IDs changed. A preview must not replace live metadata for a
// shared ID. Only on _queue.
- (BOOL)registerIDs:(NSArray<FMEmote *> *)emotes {
    BOOL preview = [_previews containsObject:emotes], updatedIDs = NO;
    for(FMEmote *emote in emotes) {
        NSString *emoteID = emote.emoteID;
        // FFZ's sizes come separately, and can be in before a late response
        NSNumber *ratio = _ffzAspectRatios[emoteID];
        if(ratio)
            emote.aspectRatio = ratio.doubleValue;
        // Lock one entry at a time for readers on the UI thread
        NSMutableDictionary *bucket = _emoteBuckets[emoteID.hash % FMEmoteBucketCount];
        @synchronized(bucket) {
            FMEmote *existing = bucket[emoteID];
            if(existing == emote || (preview && existing))
                continue;
            bucket[emoteID] = emote;
            updatedIDs = YES;
        }
    }
    return updatedIDs;
}

// Drops the IDs that only a replaced preview supplied. An ID that a confirmed list registered has a different emote
// object by now, and one that another preview still shows is handed over to it. Only on _queue.
- (void)withdrawIDs:(NSArray<FMEmote *> *)emotes {
    NSMutableDictionary<NSString *, FMEmote *> *previewed = [NSMutableDictionary dictionary];
    for(NSArray<FMEmote *> *list in _previews) {
        for(FMEmote *emote in list)
            previewed[emote.emoteID] = emote;
    }
    for(FMEmote *emote in emotes) {
        NSString *emoteID = emote.emoteID;
        FMEmote *other = previewed[emoteID];
        NSNumber *ratio = _ffzAspectRatios[emoteID];
        if(ratio)
            other.aspectRatio = ratio.doubleValue;
        NSMutableDictionary *bucket = _emoteBuckets[emoteID.hash % FMEmoteBucketCount];
        @synchronized(bucket) {
            if(bucket[emoteID] != emote)
                continue;
            if(other)
                bucket[emoteID] = other;
            else
                [bucket removeObjectForKey:emoteID];
        }
    }
}

// Adds the emotes from a request that just finished, and rebuilds the channel's name registry from every list so far, or
// (channelID nil) the global one and every channel's. Returns whether any IDs changed. Only on _queue.
- (BOOL)publishEmotes:(NSArray<FMEmote *> *)emotes channelID:(NSString *)channelID {
    // Register IDs before publishing names so image URLs resolve
    BOOL updatedIDs = [self registerIDs:emotes];
    // The picker and history can time out before the fallback. Keep previews out of their snapshots even then.
    NSDictionary *globals = channelID ? self.globalNameRegistry : addNames(@{}, _globalLists, _previews);
    NSMutableDictionary *confirmed = [self.confirmedNames mutableCopy];
    NSMutableDictionary *rows = _previews.count ? [self.channelNameRegistries mutableCopy] : confirmed;
    NSDictionary *rowGlobals = _previews.count ? addNames(@{}, _globalLists, nil) : globals;
    for(NSString *changedID in channelID ? @[channelID] : _channelLists.allKeys) {
        confirmed[changedID] = addNames(globals, _channelLists[changedID], _previews);
        if(rows != confirmed)
            rows[changedID] = addNames(rowGlobals, _channelLists[changedID], nil);
    }

    self.globalNameRegistry = globals;
    self.confirmedNames = confirmed;
    self.channelNameRegistries = rows == confirmed ? self.confirmedNames : rows;
    return updatedIDs;
}

- (BOOL)hasEmotesForChannel:(NSString *)channelID {
    return [self.loadedChannelIDs containsObject:channelID];
}

- (NSDictionary<NSString *, FMEmote *> *)emoteNameRegistryForChannel:(NSString *)channelID {
    return (channelID ? self.confirmedNames[channelID] : nil) ?: self.globalNameRegistry;
}

- (FMEmote *)emoteForID:(NSString *)emoteID {
    NSDictionary *bucket = _emoteBuckets[emoteID.hash % FMEmoteBucketCount];
    @synchronized(bucket) {
        return bucket[emoteID];
    }
}

- (NSArray<FMEmote *> *)emotesFromInfo:(id)emoteInfo type:(EmoteType)type {
    // Missing or null when a user has no emote set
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
// ratios, and sets them on the ones already in the registry. Only on _queue.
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
            [self emoteForID:emoteID].aspectRatio = ratio;
            count++;
        }
    }
    FMLog("FFZ sizes for %lu emotes", (unsigned long)count);
}

- (NSURL *)imageURLForEmoteID:(NSString *)emoteID {
    FMEmote *emote = [self emoteForID:emoteID];
    // Reduce the pixels decoded per frame when chat repeats the same 7TV GIF.
    if(emote.isAnimated && (emote.emoteType == SevenTV || emote.emoteType == SevenTVGlobal))
        return emote.image1x ?: emote.image2x;
    return emote.image2x ?: emote.image1x;
}

@end
