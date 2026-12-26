#import <Foundation/Foundation.h>

typedef NS_ENUM(NSInteger, FMRequestState) {
    FMRequestPending, // json is the saved copy of a slow response, which the handler is called again for
    FMRequestSucceeded, // json is the response, or nil if the channel has no account there
    FMRequestFailed // json is the saved copy, if there is one and the handler doesn't have it yet
};

// Called on a background thread, once or (after FMRequestPending) twice, never at the same time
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
