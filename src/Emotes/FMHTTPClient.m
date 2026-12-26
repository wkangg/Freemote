#import "FMHTTPClient.h"
#import "Log/FMLog.h"
#import "FMUtilities.h"

// Give a fast request first chance. Only refreshable rows can use recent names before the normal fallback.
#define FMRecentResponseDelay 0.1
#define FMRecentResponseMaxAge 300
#define FMSavedResponseDelay 2

// How long an emote request can go without receiving anything before it fails
#define FMRequestTimeout 10

// Each request handles its response on its own serial queue, so its handler is never called twice at once and parsing
// a big response doesn't hold up another one
static dispatch_queue_t requestQueue(void) {
    return dispatch_queue_create("com.gilesgc.freemote.request", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
}

// Whether a response is what its endpoint sends. Anything else is a failure, so it's tried again and doesn't replace the
// saved copy.
typedef BOOL (*FMResponseCheck)(id json);

static BOOL isList(id json) {
    return [json isKindOfClass:[NSArray class]];
}

static BOOL isBTTVUser(id json) {
    return isList(FMValueAtPath(json, @[@"channelEmotes"])) && isList(FMValueAtPath(json, @[@"sharedEmotes"]));
}

static BOOL isSevenTVEmoteSet(id json) {
    return isList(FMValueAtPath(json, @[@"emotes"]));
}

// The emote set, or its emotes, can be missing or null, but an error has no ID
static BOOL isSevenTVUser(id json) {
    if(FMIsNull(FMValueAtPath(json, @[@"id"])))
        return NO;
    id emoteSet = json[@"emote_set"];
    return FMIsNull(emoteSet) || ([emoteSet isKindOfClass:[NSDictionary class]] && (FMIsNull(emoteSet[@"emotes"]) || isSevenTVEmoteSet(emoteSet)));
}

static BOOL isFFZSets(id json) {
    return [FMValueAtPath(json, @[@"sets"]) isKindOfClass:[NSDictionary class]];
}

@implementation FMHTTPClient

- (void)bttvEmoteInformationForChannelID:(NSString *)channelID handler:(FMJSONHandler)handler {
    [self getJSON:[@"https://api.betterttv.net/3/cached/users/twitch/" stringByAppendingString:channelID] check:isBTTVUser forChannel:YES handler:handler];
}

- (void)ffzEmoteInformationForChannelID:(NSString *)channelID handler:(FMJSONHandler)handler {
    [self getJSON:[@"https://api.betterttv.net/3/cached/frankerfacez/users/twitch/" stringByAppendingString:channelID] check:isList forChannel:YES handler:handler];
}

- (void)sevenTVEmoteInformationForChannelID:(NSString *)channelID handler:(FMJSONHandler)handler {
    [self getJSON:[@"https://7tv.io/v3/users/twitch/" stringByAppendingString:channelID] check:isSevenTVUser forChannel:YES handler:handler];
}

- (void)bttvGlobalEmotesWithHandler:(FMJSONHandler)handler {
    [self getJSON:@"https://api.betterttv.net/3/cached/emotes/global" check:isList forChannel:NO handler:handler];
}

- (void)ffzGlobalEmotesWithHandler:(FMJSONHandler)handler {
    [self getJSON:@"https://api.betterttv.net/3/cached/frankerfacez/emotes/global" check:isList forChannel:NO handler:handler];
}

- (void)sevenTVGlobalEmotesWithHandler:(FMJSONHandler)handler {
    [self getJSON:@"https://7tv.io/v3/emote-sets/global" check:isSevenTVEmoteSet forChannel:NO handler:handler];
}

- (void)ffzRoomForChannelID:(NSString *)channelID handler:(FMJSONHandler)handler {
    NSURL *url = [NSURL URLWithString:[@"https://api.frankerfacez.com/v1/room/id/" stringByAppendingString:channelID]];
    [self fetchJSON:url check:isFFZSets forChannel:YES saveTo:nil queue:requestQueue() handler:handler];
}

- (void)ffzGlobalSetsWithHandler:(FMJSONHandler)handler {
    NSURL *url = [NSURL URLWithString:@"https://api.frankerfacez.com/v1/set/global"];
    [self fetchJSON:url check:isFFZSets forChannel:NO saveTo:nil queue:requestQueue() handler:handler];
}

- (void)ownerIDForVideoID:(NSString *)videoID completion:(void (^)(NSString *channelID))completion {
    NSDate *start = [NSDate date];
    [self gqlString:@"query($id: ID!) { video(id: $id) { owner { id } } }" variables:@{@"id": videoID} path:@[@"video", @"owner", @"id"] completion:^(NSString *ownerID) {
        if(!ownerID)
            FMLog("Couldn't find the owner of video %@ after %.1fs", videoID, -start.timeIntervalSinceNow);
        else
            FMLog("Video %@ is from channel %@ (%.1fs)", videoID, ownerID, -start.timeIntervalSinceNow);
        completion(ownerID);
    }];
}

- (void)channelIDForLogin:(NSString *)login completion:(void (^)(NSString *channelID))completion {
    NSDate *start = [NSDate date];
    [self gqlString:@"query($login: String!) { user(login: $login) { id } }" variables:@{@"login": login} path:@[@"user", @"id"] completion:^(NSString *channelID) {
        if(!channelID)
            FMLog("Couldn't find the channel ID of %@ after %.1fs", login, -start.timeIntervalSinceNow);
        else
            FMLog("Chat %@ is channel %@ (%.1fs)", login, channelID, -start.timeIntervalSinceNow);
        completion(channelID);
    }];
}

// Calls completion with the string at `path` under the response's data, or nil
- (void)gqlString:(NSString *)query variables:(NSDictionary *)variables path:(NSArray<NSString *> *)path completion:(void (^)(NSString *value))completion {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://gql.twitch.tv/gql"]];
    request.HTTPMethod = @"POST";
    request.timeoutInterval = 5;
    // Twitch's web client ID, which takes arbitrary queries
    [request setValue:@"kimne78kx3ncx6brgo4mv6wki5h1ko" forHTTPHeaderField:@"Client-ID"];
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{@"query": query, @"variables": variables} options:0 error:nil];

    [[[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        // Any level can be null
        id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        id value = FMValueAtPath(json, [@[@"data"] arrayByAddingObjectsFromArray:path]);
        if(![value isKindOfClass:[NSString class]]) {
            FMLog("GQL query failed (%lu bytes): %@", (unsigned long)data.length, error.localizedDescription);
            value = nil;
        }
        completion(value);
    }] resume];
}

// Where the last good response from a URL is kept. iOS can clear this folder when it needs the space.
static NSURL *savedResponseURL(NSURL *url) {
    NSURL *caches = [NSFileManager.defaultManager URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject;
    NSString *name = [url.absoluteString stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.alphanumericCharacterSet];
    return [[caches URLByAppendingPathComponent:@"Freemote" isDirectory:YES] URLByAppendingPathComponent:name];
}

static id savedJSON(NSURL *file, FMResponseCheck check) {
    NSData *data = [NSData dataWithContentsOfURL:file];
    id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    return check(json) ? json : nil;
}

// Emptying the file makes savedJSON reject it when it can't be deleted. Not atomically: that needs the same access to the
// folder as deleting does.
static void discardSavedJSON(NSURL *file) {
    NSError *error;
    if([NSFileManager.defaultManager removeItemAtURL:file error:&error] || ![NSFileManager.defaultManager fileExistsAtPath:file.path])
        return;
    if(![NSData.data writeToURL:file options:0 error:&error])
        FMLogFirst(3, "Couldn't discard %@: %@", file.lastPathComponent, error.localizedDescription);
}

// Chat only waits a few seconds for its emotes. If we use a saved copy the handler still gets the live answer.
- (void)getJSON:(NSString *)urlString check:(FMResponseCheck)check forChannel:(BOOL)forChannel handler:(FMJSONHandler)handler {
    NSURL *url = [NSURL URLWithString:urlString], *file = savedResponseURL(url);
    dispatch_queue_t queue = requestQueue();
    __block BOOL finished = NO; // only on queue
    __block id saved = nil;
    [self fetchJSON:url check:check forChannel:forChannel saveTo:file queue:queue handler:^(id json, FMRequestState state) {
        finished = YES;
        if(state == FMRequestFailed) {
            json = saved ?: savedJSON(file, check);
            if(json)
                FMLog("Using the saved copy of %@ (request failed)", url);
        }
        handler(json, state);
        saved = nil;
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(FMRecentResponseDelay * NSEC_PER_SEC)), queue, ^{
        if(finished)
            return;
        NSDate *modified = [NSFileManager.defaultManager attributesOfItemAtPath:file.path error:nil].fileModificationDate;
        NSTimeInterval age = -modified.timeIntervalSinceNow;
        if(modified && age >= 0 && age <= FMRecentResponseMaxAge) {
            saved = savedJSON(file, check);
            if(saved)
                handler(saved, FMRequestPreview);
        }
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, FMSavedResponseDelay * NSEC_PER_SEC), queue, ^{
        if(finished)
            return;
        saved = saved ?: savedJSON(file, check);
        if(saved) {
            FMLog("Using the saved copy of %@ (slow response)", url);
            handler(saved, FMRequestPending);
        }
    });
}

// Calls the handler once, on queue, with FMRequestSucceeded or FMRequestFailed. forChannel: a 404 means the channel has
// no account there, which is an answer rather than a failure.
- (void)fetchJSON:(NSURL *)url check:(FMResponseCheck)check forChannel:(BOOL)forChannel saveTo:(NSURL *)file queue:(dispatch_queue_t)queue handler:(FMJSONHandler)handler {
    NSDate *start = [NSDate date];
    NSURLRequest *request = [NSURLRequest requestWithURL:url cachePolicy:NSURLRequestUseProtocolCachePolicy timeoutInterval:FMRequestTimeout];
    [[[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSTimeInterval duration = -start.timeIntervalSinceNow;
        NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        dispatch_async(queue, ^{
            if(!error && status == 404 && forChannel) {
                FMLog("No account at %@ (%.1fs)", url, duration);
                if(file)
                    discardSavedJSON(file);
                handler(nil, FMRequestSucceeded);
                return;
            }
            // Providers send their errors as JSON too, which mustn't replace the saved emotes
            if(error || status != 200) {
                FMLog("Request failed after %.1fs: %@ (%@)", duration, url, error.localizedDescription ?: [NSString stringWithFormat:@"HTTP %ld", (long)status]);
                handler(nil, FMRequestFailed);
                return;
            }

            NSError *fileError;
            id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&fileError] : nil;
            if(!check(json)) {
                FMLog("Invalid response from %@ (%lu bytes): %@", url, (unsigned long)data.length, fileError.localizedDescription ?: @"unexpected JSON");
                handler(nil, FMRequestFailed);
                return;
            }
            FMLog("Fetched %@ in %.1fs (%lu bytes)", url, duration, (unsigned long)data.length);
            if(file) {
                [NSFileManager.defaultManager createDirectoryAtURL:file.URLByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
                if(![data writeToURL:file options:NSDataWritingAtomic error:&fileError])
                    FMLogFirst(3, "Couldn't save %@: %@", url, fileError.localizedDescription);
            }
            handler(json, FMRequestSucceeded);
        });
    }] resume];
}

@end
