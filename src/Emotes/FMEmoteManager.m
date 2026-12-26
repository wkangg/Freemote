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
// Replaced wholesale on update, like the channel name registries
@property (atomic, copy) NSDictionary<NSString *, FMEmote *> *globalNameRegistry;
@end

enum { FMEmoteBucketCount = 64 };

@implementation FMEmoteManager {
    // Keep table growth local to one bucket so a resize rarely blocks a layout lookup.
    NSMutableDictionary<NSString *, FMEmote *> *_emoteBuckets[FMEmoteBucketCount];
    dispatch_queue_t _queue; // serial. The registries are only written, and everything below only used, on it.
    // Each provider's emotes so far (BTTV, FFZ, 7TV), in name precedence order: later lists win a name
    NSMutableArray<NSArray<FMEmote *> *> *_globalLists;
    NSMutableDictionary<NSString *, NSMutableArray<NSArray<FMEmote *> *> *> *_channelLists; // by channel ID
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
        // Compare before building a second set of emotes. Don't retain a large response across retries.
        if(answered) {
            BOOL unchanged = [pendingInfo isEqual:info];
            pendingInfo = nil;
            if(state != FMRequestSucceeded || unchanged)
                return;
        } else if(state == FMRequestPending)
            pendingInfo = info;
        BOOL first = !answered;
        answered = YES;
        NSArray<FMEmote *> *emotes = info ? parse(info) : @[];
        dispatch_async(self->_queue, ^{
            // An answer without emotes doesn't take away the globals there already are
            if(channelID)
                self->_channelLists[channelID][index] = emotes;
            else if(emotes.count)
                self->_globalLists[index] = emotes;
            // Even with none of its own: the first publish is what gives a channel its table (globals included)
            [self publishEmotes:emotes channelID:channelID];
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
static NSDictionary<NSString *, FMEmote *> *addNames(NSDictionary<NSString *, FMEmote *> *names, NSArray<NSArray<FMEmote *> *> *lists) {
    NSMutableDictionary<NSString *, FMEmote *> *nameRegistry = [names mutableCopy];
    for(NSArray<FMEmote *> *list in lists)
        for(FMEmote *emote in list)
            nameRegistry[emote.emoteText] = emote;
    return nameRegistry;
}

// Adds the emotes from a request that just finished, and rebuilds the channel's name registry from every list so far, or
// (channelID nil) the global one and every channel's. Only on _queue.
- (void)publishEmotes:(NSArray<FMEmote *> *)emotes channelID:(NSString *)channelID {
    // Register IDs before publishing names so image URLs resolve. Lock one entry at a time for readers on the UI thread.
    for(FMEmote *emote in emotes) {
        NSString *emoteID = emote.emoteID;
        // FFZ's sizes come separately, and can be in before a late response
        NSNumber *ratio = _ffzAspectRatios[emoteID];
        if(ratio)
            emote.aspectRatio = ratio.doubleValue;
        NSMutableDictionary *bucket = _emoteBuckets[emoteID.hash % FMEmoteBucketCount];
        @synchronized(bucket) {
            bucket[emoteID] = emote;
        }
    }
    // Channel emotes win over globals with the same name
    NSDictionary<NSString *, FMEmote *> *globals = channelID ? self.globalNameRegistry : addNames(@{}, _globalLists);
    NSMutableDictionary<NSString *, NSDictionary<NSString *, FMEmote *> *> *channelNameRegistries = [self.channelNameRegistries mutableCopy];
    for(NSString *changedID in channelID ? @[channelID] : _channelLists.allKeys)
        channelNameRegistries[changedID] = addNames(globals, _channelLists[changedID]);

    self.globalNameRegistry = globals;
    self.channelNameRegistries = channelNameRegistries;
}

- (BOOL)hasEmotesForChannel:(NSString *)channelID {
    return [self.loadedChannelIDs containsObject:channelID];
}

- (NSDictionary<NSString *, FMEmote *> *)emoteNameRegistryForChannel:(NSString *)channelID {
    return (channelID ? self.channelNameRegistries[channelID] : nil) ?: self.globalNameRegistry;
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
