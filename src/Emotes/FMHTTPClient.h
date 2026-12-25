#import <Foundation/Foundation.h>

// Called with the parsed response, or nil, before the request method returns. If that was the saved copy of a slow response,
// called again on a background thread when the response arrives.
typedef void (^FMJSONHandler)(id json);

@interface FMHTTPClient : NSObject
// The emote APIs' parsed JSON, which is an array or a dictionary depending on the endpoint (and on errors), or nil
- (void)bttvEmoteInformationForChannelID:(NSString *)channelID handler:(FMJSONHandler)handler;
- (void)ffzEmoteInformationForChannelID:(NSString *)channelID handler:(FMJSONHandler)handler;
- (void)sevenTVEmoteInformationForChannelID:(NSString *)channelID handler:(FMJSONHandler)handler;
- (void)bttvGlobalEmotesWithHandler:(FMJSONHandler)handler;
- (void)ffzGlobalEmotesWithHandler:(FMJSONHandler)handler;
- (void)sevenTVGlobalEmotesWithHandler:(FMJSONHandler)handler;
// FFZ's own API, only for emote sizes: BTTV's copy of FFZ emotes doesn't have them, but its images are the ones the
// app can decode (FFZ's animated emotes are webp)
- (id)ffzRoomForChannelID:(NSString *)channelID;
- (id)ffzGlobalSets;

// The channel ID of a VOD's streamer, or nil
- (NSString *)ownerIDForVideoID:(NSString *)videoID;
// The channel ID for a login name, or nil
- (NSString *)channelIDForLogin:(NSString *)login;
@end