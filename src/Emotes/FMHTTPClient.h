#import <Foundation/Foundation.h>

typedef NS_ENUM(NSInteger, FMRequestState) {
    FMRequestPreview, // recent saved copy for refreshable rows only
    FMRequestPending, // saved copy at the normal fallback deadline
    FMRequestSucceeded, // json is the response, or nil if the channel has no account there
    FMRequestFailed // json is the saved copy, if available
};

// Called serially on a background thread. Optional preview and pending callbacks precede one success or failure.
typedef void (^FMJSONHandler)(id json, FMRequestState state);

// Nothing here blocks
@interface FMHTTPClient : NSObject
// The emote APIs' parsed JSON: an array or a dictionary depending on the endpoint
- (void)bttvEmoteInformationForChannelID:(NSString *)channelID handler:(FMJSONHandler)handler;
- (void)ffzEmoteInformationForChannelID:(NSString *)channelID handler:(FMJSONHandler)handler;
- (void)sevenTVEmoteInformationForChannelID:(NSString *)channelID handler:(FMJSONHandler)handler;
- (void)bttvGlobalEmotesWithHandler:(FMJSONHandler)handler;
- (void)ffzGlobalEmotesWithHandler:(FMJSONHandler)handler;
- (void)sevenTVGlobalEmotesWithHandler:(FMJSONHandler)handler;
// FFZ's own API, only for emote sizes: BTTV's copy of FFZ emotes doesn't have them, but its images are the ones the
// app can decode (FFZ's animated emotes are webp). Responses aren't saved.
- (void)ffzRoomForChannelID:(NSString *)channelID handler:(FMJSONHandler)handler;
- (void)ffzGlobalSetsWithHandler:(FMJSONHandler)handler;

// The channel ID of a VOD's streamer, or nil. Completion is called on a background thread.
- (void)ownerIDForVideoID:(NSString *)videoID completion:(void (^)(NSString *channelID))completion;
// The channel ID for a login name, or nil. Completion is called on a background thread.
- (void)channelIDForLogin:(NSString *)login completion:(void (^)(NSString *channelID))completion;
@end
