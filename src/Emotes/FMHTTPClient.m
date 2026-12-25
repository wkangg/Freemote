#import "FMHTTPClient.h"
#import "Log/FMLog.h"
#import "FMUtilities.h"

// How long a request can take before the last good response is used instead. Under FMHistoryEmoteTimeout, which includes
// finding a video's channel first.
#define FMSavedResponseDelay 2

@implementation FMHTTPClient

- (void)bttvEmoteInformationForChannelID:(NSString *)channelID handler:(FMJSONHandler)handler {
    [self getJSON:[NSURL URLWithString:[@"https://api.betterttv.net/3/cached/users/twitch/" stringByAppendingString:channelID]] handler:handler];
}

- (void)ffzEmoteInformationForChannelID:(NSString *)channelID handler:(FMJSONHandler)handler {
    [self getJSON:[NSURL URLWithString:[@"https://api.betterttv.net/3/cached/frankerfacez/users/twitch/" stringByAppendingString:channelID]] handler:handler];
}

- (void)sevenTVEmoteInformationForChannelID:(NSString *)channelID handler:(FMJSONHandler)handler {
    [self getJSON:[NSURL URLWithString:[@"https://7tv.io/v3/users/twitch/" stringByAppendingString:channelID]] handler:handler];
}

- (void)bttvGlobalEmotesWithHandler:(FMJSONHandler)handler {
    [self getJSON:[NSURL URLWithString:@"https://api.betterttv.net/3/cached/emotes/global"] handler:handler];
}

- (void)ffzGlobalEmotesWithHandler:(FMJSONHandler)handler {
    [self getJSON:[NSURL URLWithString:@"https://api.betterttv.net/3/cached/frankerfacez/emotes/global"] handler:handler];
}

- (void)sevenTVGlobalEmotesWithHandler:(FMJSONHandler)handler {
    [self getJSON:[NSURL URLWithString:@"https://7tv.io/v3/emote-sets/global"] handler:handler];
}

- (id)ffzRoomForChannelID:(NSString *)channelID {
    return [self getJSON:[NSURL URLWithString:[@"https://api.frankerfacez.com/v1/room/id/" stringByAppendingString:channelID]]];
}

- (id)ffzGlobalSets {
    return [self getJSON:[NSURL URLWithString:@"https://api.frankerfacez.com/v1/set/global"]];
}

- (NSString *)ownerIDForVideoID:(NSString *)videoID {
    NSDate *start = [NSDate date];
    NSString *ownerID = [self gqlString:@"query($id: ID!) { video(id: $id) { owner { id } } }" variables:@{@"id": videoID} path:@[@"video", @"owner", @"id"]];
    if(!ownerID)
        FMLog("Couldn't find the owner of video %@ after %.1fs", videoID, -start.timeIntervalSinceNow);
    else
        FMLog("Video %@ is from channel %@ (%.1fs)", videoID, ownerID, -start.timeIntervalSinceNow);
    return ownerID;
}

- (NSString *)channelIDForLogin:(NSString *)login {
    NSDate *start = [NSDate date];
    NSString *channelID = [self gqlString:@"query($login: String!) { user(login: $login) { id } }" variables:@{@"login": login} path:@[@"user", @"id"]];
    if(!channelID)
        FMLog("Couldn't find the channel ID of %@ after %.1fs", login, -start.timeIntervalSinceNow);
    else
        FMLog("Chat %@ is channel %@ (%.1fs)", login, channelID, -start.timeIntervalSinceNow);
    return channelID;
}

// The string at `path` under the response's data, or nil
- (NSString *)gqlString:(NSString *)query variables:(NSDictionary *)variables path:(NSArray<NSString *> *)path {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://gql.twitch.tv/gql"]];
    request.HTTPMethod = @"POST";
    request.timeoutInterval = 5;
    // Twitch's web client ID, which takes arbitrary queries
    [request setValue:@"kimne78kx3ncx6brgo4mv6wki5h1ko" forHTTPHeaderField:@"Client-ID"];
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{@"query": query, @"variables": variables} options:0 error:nil];

    __block NSData *data;
    __block NSError *error;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [[[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *responseData, NSURLResponse *response, NSError *responseError) {
        data = responseData;
        error = responseError;
        dispatch_semaphore_signal(done);
    }] resume];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);

    // Any level can be null
    id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    id value = FMValueAtPath(json, [@[@"data"] arrayByAddingObjectsFromArray:path]);
    if(![value isKindOfClass:[NSString class]]) {
        FMLog("GQL query failed (%lu bytes): %@", (unsigned long)data.length, error.localizedDescription);
        return nil;
    }
    return value;
}

// Where the last good response from a URL is kept. iOS can clear this folder when it needs the space.
static NSURL *savedResponseURL(NSURL *url) {
    NSURL *caches = [NSFileManager.defaultManager URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject;
    NSString *name = [url.absoluteString stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.alphanumericCharacterSet];
    return [[caches URLByAppendingPathComponent:@"Freemote" isDirectory:YES] URLByAppendingPathComponent:name];
}

// The response, or the last good one if it fails or takes longer than FMSavedResponseDelay: chat only waits a few seconds
// for its emotes, and 7TV can take longer. The handler gets a late response too once it's in.
- (void)getJSON:(NSURL *)url handler:(FMJSONHandler)handler {
    __block id result;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        result = [self fetchJSON:url];
        dispatch_semaphore_signal(done);
    });
    BOOL late = dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, FMSavedResponseDelay * NSEC_PER_SEC)) != 0;
    if(!late && result) {
        handler(result);
        return;
    }

    NSData *data = [NSData dataWithContentsOfURL:savedResponseURL(url)];
    id saved = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if(saved) {
        FMLog("Using the saved copy of %@ (%s)", url, late ? "slow response" : "request failed");
        handler(saved);
        if(late) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
                if(result)
                    handler(result);
            });
        }
        return;
    }
    if(late)
        dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    handler(result);
}

// Just the first answer
- (id)getJSON:(NSURL *)url {
    __block id json;
    __block BOOL answered = NO;
    [self getJSON:url handler:^(id response) {
        if(!answered)
            json = response;
        answered = YES;
    }];
    return json;
}

- (id)fetchJSON:(NSURL *)url {
    NSDate *start = [NSDate date];
    __block NSData *data;
    __block NSInteger status = 0;
    __block NSError *error;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [[[NSURLSession sharedSession] dataTaskWithURL:url completionHandler:^(NSData *responseData, NSURLResponse *response, NSError *responseError) {
        data = responseData;
        status = [response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        error = responseError;
        dispatch_semaphore_signal(done);
    }] resume];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    NSTimeInterval duration = -start.timeIntervalSinceNow;

    // Providers send their errors as JSON too, which mustn't replace the saved emotes
    if(error || status != 200) {
        FMLog("Request failed after %.1fs: %@ (%@)", duration, url, error.localizedDescription ?: [NSString stringWithFormat:@"HTTP %ld", (long)status]);
        return nil;
    }

    NSError *parseError;
    id result = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&parseError] : nil;
    if(!result) {
        FMLog("Invalid JSON from %@ (%lu bytes): %@", url, (unsigned long)data.length, parseError.localizedDescription);
        return nil;
    }
    FMLog("Fetched %@ in %.1fs (%lu bytes)", url, duration, (unsigned long)data.length);
    NSURL *file = savedResponseURL(url);
    [NSFileManager.defaultManager createDirectoryAtURL:file.URLByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    if(![data writeToURL:file options:NSDataWritingAtomic error:&parseError])
        FMLogFirst(3, "Couldn't save %@: %@", url, parseError.localizedDescription);
    return result;
}

@end
