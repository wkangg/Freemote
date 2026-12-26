#import "FMHTTPClient.h"
#import "FMEmote.h"

@interface FMEmoteManager : NSObject
@property (nonatomic, strong) FMHTTPClient *httpClient;
// React Native rows refresh when these tables change, so they can include provisional names.
@property (atomic, copy) NSDictionary<NSString *, NSDictionary<NSString *, FMEmote *> *> *channelNameRegistries; // channel ID -> name -> emote, globals included
// Called on a background thread each time more of a channel's emotes are in
@property (atomic, copy) void (^channelEmotesChanged)(NSString *channelID);

// Returns right away. Each provider's emotes are usable as soon as its request finishes, and completion (optional) is
// called on a background thread when hasEmotesForChannel: is YES. It mustn't block. The channel is only loaded the
// first time.
- (void)loadEmotesForChannel:(NSString *)channelID completion:(dispatch_block_t)completion;
// Whether each of the channel's requests has finished, or failed once: failed ones are tried again in the background,
// which nothing should wait for
- (BOOL)hasEmotesForChannel:(NSString *)channelID;
// Excludes provisional names. Falls back to globals until one of the channel's requests finishes.
- (NSDictionary<NSString *, FMEmote *> *)emoteNameRegistryForChannel:(NSString *)channelID;
// Looks up a loaded emote across all channels, from any thread
- (FMEmote *)emoteForID:(NSString *)emoteID;
- (NSURL *)imageURLForEmoteID:(NSString *)emoteID;

@end
