#import "Tweak.h"
#import "Chat/FMChannelPoints.h"
#import "Chat/FMRecentMessages.h"
#import "Emotes/FMEmoteManager.h"
#import "Emotes/FMSharedAnimations.h"
#import "Emotes/FMReactNativePatch.h"
#import "FMUtilities.h"
#import "Log/FMLog.h"
#import "Settings/FMSettings.h"
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <mach/mach.h>
#import <dlfcn.h>

// Emote tokens we inject get this ID prefix, so their image requests can be recognized and redirected
#define FMEmoteIDPrefix @"freemote_"

// Any number: the React Native segment our JS patch runs as
#define FMReactNativeSegmentID 0x46524D

// How long a chat history or VOD chat response on a native screen is held back waiting for the channel's emotes.
// React Native chat history isn't held for them: it gets the emotes that are in by then, and its chat rows add the rest as
// they load. (Unless Twitch batched it into one request with the emote picker's ChatEmoteSets, which waits up to
// FMBatchedEmoteSetsTimeout.)
#define FMHistoryEmoteTimeout 5

// How long the React Native emote picker's emote sets wait for the channel's emotes when other queries were batched
// into the same request (they wait too). On their own they wait FMHistoryEmoteTimeout.
#define FMBatchedEmoteSetsTimeout 1.5

// How long VOD chat keeps showing its old rows while new ones are laid out
#define FMReplayCoverTimeout 0.75

// How long the React Native screen's chat history waits for the channel's recent messages (see FMRecentMessages.h).
// Twitch can batch other queries into the same request, which wait with it, so then it's FMBatchedEmoteSetsTimeout.
#define FMRecentMessagesTimeout 2.5

static Class EmoteToken, TextToken, MessagesReceived;
static FMEmoteManager *emoteManager;
static NSMutableDictionary<NSString *, dispatch_group_t> *videoLookups; // by video ID, while its channel is looked up

// freemote_<emote ID>, then _<width per 100 of height> for an emote that isn't square: the React Native screen's chat
// only gets the ID, so our patch to it (FMReactNativePatch.m) reads the emote's width from there
static NSString *freemoteEmoteID(FMEmote *emote) {
    // FFZ sizes only reach the emote in the ID registry, which another channel's copy may have replaced
    double aspectRatio = emoteManager.emoteRegistry[emote.emoteID].aspectRatio;
    long width = MAX(1, lround(aspectRatio * 100));
    if(aspectRatio <= 0 || width == 100)
        return [FMEmoteIDPrefix stringByAppendingString:emote.emoteID];
    return [NSString stringWithFormat:@"%@%@_%ld", FMEmoteIDPrefix, emote.emoteID, width];
}

// The emote ID in one of our IDs, or nil if it isn't ours
static NSString *emoteIDFromFreemoteID(NSString *freemoteID) {
    if(![freemoteID isKindOfClass:[NSString class]] || ![freemoteID hasPrefix:FMEmoteIDPrefix])
        return nil;
    NSString *emoteID = [freemoteID substringFromIndex:FMEmoteIDPrefix.length];
    NSRange width = [emoteID rangeOfString:@"_"];
    return width.location == NSNotFound ? emoteID : [emoteID substringToIndex:width.location];
}

// Chat messages don't say which channel they're from, so it's looked up by message ID from the
// channel event they arrived in, and that event's channel name from the join call
static NSMutableDictionary<NSString *, NSString *> *channelIDsByName; // @synchronized
static NSCache<NSString *, NSString *> *channelIDsByMessageID;
// VOD chat doesn't say whose video it is either, so that's looked up
static NSCache<NSString *, NSString *> *channelIDsByVideoID;
// Your own messages show up before the server gives them an ID, so they're found by the nonce they were sent with
static NSCache<NSString *, NSString *> *channelIDsByNonce;
static NSString *lastSentChannelID; // @synchronized(channelIDsByName)

// Zero-width and blank characters that chat clients add to get around Twitch's duplicate message check, and control
// characters (e.g. a line ending left on the message). Also spaces other than U+0020, which words aren't split at.
static BOOL isInvisibleCharacter(UTF32Char c) {
    return c < 0x20 || (c >= 0x7F && c <= 0x9F) || c == 0xA0 || c == 0xAD || c == 0x034F || c == 0x115F || c == 0x1160 || c == 0x1680 || c == 0x180E
        || (c >= 0x2000 && c <= 0x200F) || c == 0x2028 || c == 0x2029 || c == 0x202F || (c >= 0x205F && c <= 0x2064)
        || c == 0x2800 || c == 0x3000 || c == 0x3164 || (c >= 0xFE00 && c <= 0xFE0F) || c == 0xFEFF || (c >= 0xE0000 && c <= 0xE007F);
}

// The range of the word without invisible characters at either end
static NSRange visibleRange(NSString *word) {
    NSUInteger start = 0, end = word.length;
    while(start < end) {
        // Code points, not composed sequences: U+034F etc. are combining, so they'd join the letter before them
        UTF32Char c = [word characterAtIndex:start];
        if(CFStringIsSurrogateHighCharacter(c) && start + 1 < end)
            c = CFStringGetLongCharacterForSurrogatePair(c, [word characterAtIndex:start + 1]);
        if(!isInvisibleCharacter(c))
            break;
        start += c > 0xFFFF ? 2 : 1;
    }
    while(end > start) {
        UTF32Char c = [word characterAtIndex:end - 1];
        NSUInteger length = 1;
        if(CFStringIsSurrogateLowCharacter(c) && end - 1 > start) {
            c = CFStringGetLongCharacterForSurrogatePair([word characterAtIndex:end - 2], c);
            length = 2;
        }
        if(!isInvisibleCharacter(c))
            break;
        end -= length;
    }
    return NSMakeRange(start, end - start);
}

static NSString *codePointsOf(NSString *word) {
    NSMutableArray *codePoints = [[NSMutableArray alloc] init];
    NSData *utf32 = [word dataUsingEncoding:NSUTF32LittleEndianStringEncoding];
    const uint32_t *chars = (const uint32_t *)utf32.bytes;
    for(NSUInteger i = 0; i < utf32.length / 4; i++)
        [codePoints addObject:[NSString stringWithFormat:@"U+%04X", chars[i]]];
    return [codePoints componentsJoinedByString:@" "];
}

// For finding other characters that keep a word from matching: logs words that are an emote name once everything but
// letters and digits is taken out. Only the first few, and words aren't looked at after that.
static void logNearMiss(NSString *word, NSDictionary<NSString *, FMEmote *> *nameRegistry) {
    static atomic_int logged;
    if(atomic_load(&logged) >= 10 || [word rangeOfCharacterFromSet:[NSCharacterSet alphanumericCharacterSet].invertedSet].location == NSNotFound)
        return;
    NSString *stripped = [[word componentsSeparatedByCharactersInSet:[NSCharacterSet alphanumericCharacterSet].invertedSet] componentsJoinedByString:@""];
    if(stripped.length && nameRegistry[stripped] && atomic_fetch_add(&logged, 1) < 10)
        FMLog("Word looks like emote %@ but doesn't match: %@", stripped, codePointsOf(word));
}

// Splits text at emote names, but only if it contains one: returns NO without calling either block otherwise.
// afterEmote: the text comes right after an emote, which a zero-width emote at its start goes over.
static BOOL splitTextAtEmotes(NSString *text, NSDictionary<NSString *, FMEmote *> *nameRegistry, BOOL afterEmote, void (^onText)(NSString *text), void (^onEmote)(NSString *name, NSString *emoteID)) {
    // Split at every space, even one a combining mark like U+034F follows: componentsSeparatedByString: doesn't, since
    // it compares composed sequences, so "LOL \u034f" would stay one word
    NSMutableArray<NSString *> *words = [[NSMutableArray alloc] init];
    NSUInteger wordStart = 0;
    for(NSUInteger i = 0; i <= text.length; i++) {
        if(i == text.length || [text characterAtIndex:i] == ' ') {
            [words addObject:[text substringWithRange:NSMakeRange(wordStart, i - wordStart)]];
            wordStart = i + 1;
        }
    }
    NSMutableString *pendingText = [[NSMutableString alloc] init];
    BOOL foundEmote = NO, lastWasEmote = afterEmote;
    for(NSUInteger i = 0; i < words.count; i++) {
        NSString *word = words[i];
        NSRange nameRange = NSMakeRange(0, word.length);
        FMEmote *emote = nameRegistry[word];
        if(!emote && word.length) {
            nameRange = visibleRange(word);
            if(nameRange.length < word.length && nameRange.length)
                emote = nameRegistry[[word substringWithRange:nameRange]];
            if(!emote)
                logNearMiss(word, nameRegistry);
        }

        if(emote) {
            foundEmote = YES;
            // Invisible characters around the name stay as text
            [pendingText appendString:[word substringToIndex:nameRange.location]];
            // A zero-width emote goes right after the emote it's drawn over, without the space between them
            if(emote.isZeroWidth && lastWasEmote && [pendingText isEqualToString:@" "])
                [pendingText setString:@""];
            if(pendingText.length)
                onText([pendingText copy]);
            onEmote([word substringWithRange:nameRange], freemoteEmoteID(emote));
            lastWasEmote = YES;
            [pendingText setString:[word substringFromIndex:NSMaxRange(nameRange)]];
        } else {
            [pendingText appendString:word];
        }
        if(i + 1 < words.count)
            [pendingText appendString:@" "];
    }

    if(foundEmote && pendingText.length)
        onText([pendingText copy]);
    return foundEmote;
}

static NSArray *substituteEmoteNamesWithEmoteTokens(NSArray *tokens, NSDictionary<NSString *, FMEmote *> *nameRegistry) {
    if(nameRegistry.count == 0)
        return tokens;

    NSMutableArray *newTokens = [[NSMutableArray alloc] init];
    for(NSUInteger i = 0; i < tokens.count; i++) {
        KMPMCMessageTokenTextToken *textToken = tokens[i];
        if(![textToken isKindOfClass:TextToken]) {
            [newTokens addObject:textToken];
            continue;
        }

        // Twitch splits text at colons (e.g. :tf: comes as ":", "tf", ":"), so text tokens next to each other are
        // matched as one. ends[n] is where the run's nth token ends in the text.
        NSRange run = NSMakeRange(i, 0);
        NSMutableString *text = [[NSMutableString alloc] init];
        NSMutableArray<NSNumber *> *ends = [[NSMutableArray alloc] init];
        while(NSMaxRange(run) < tokens.count && [tokens[NSMaxRange(run)] isKindOfClass:TextToken]) {
            [text appendString:((KMPMCMessageTokenTextToken *)tokens[NSMaxRange(run)]).text ?: @""];
            [ends addObject:@(text.length)];
            run.length++;
        }
        i = NSMaxRange(run) - 1;

        // flags is non-null in Kotlin and holds per-token AutoMod levels, so text keeps the flags of the token it
        // came from, split at token ends. Pieces start where the last one ended (the space dropped before a
        // zero-width emote comes before an emote, not a piece), and emotes are looked up from there.
        __block NSUInteger cursor = 0;
        BOOL afterEmote = [newTokens.lastObject isKindOfClass:EmoteToken];
        BOOL foundEmote = splitTextAtEmotes(text, nameRegistry, afterEmote, ^(NSString *piece) {
            NSUInteger start = cursor, end = MIN(text.length, cursor + piece.length);
            for(NSUInteger n = 0; n < ends.count && start < end; n++) {
                NSUInteger tokenEnd = ends[n].unsignedIntegerValue;
                if(tokenEnd <= start)
                    continue;
                NSUInteger pieceEnd = MIN(tokenEnd, end);
                id flags = ((KMPMCMessageTokenTextToken *)tokens[run.location + n]).flags;
                [newTokens addObject:[[TextToken alloc] initWithText:[text substringWithRange:NSMakeRange(start, pieceEnd - start)] flags:flags]];
                start = pieceEnd;
            }
            cursor = end;
        }, ^(NSString *name, NSString *emoteID) {
            NSRange range = [text rangeOfString:name options:NSLiteralSearch range:NSMakeRange(cursor, text.length - cursor)];
            if(range.location != NSNotFound)
                cursor = NSMaxRange(range);
            [newTokens addObject:[[EmoteToken alloc] initWithText:name id:emoteID]];
        });
        if(!foundEmote)
            [newTokens addObjectsFromArray:[tokens subarrayWithRange:run]];
    }

    return newTokens;
}

// Turns e.g. https://static-cdn.jtvnw.net/emoticons/v1/freemote_<id>/2.0 into the BTTV/FFZ/7TV image URL
static NSURL *rewriteEmoteURL(NSURL *url) {
    NSString *path = url.path;
    if(!path)
        return url;

    NSRange prefixRange = [path rangeOfString:@"/" FMEmoteIDPrefix];
    if(prefixRange.location == NSNotFound)
        return url;

    NSString *freemoteID = [path substringFromIndex:prefixRange.location + 1].pathComponents.firstObject;
    NSString *emoteID = emoteIDFromFreemoteID(freemoteID);
    NSURL *imageURL = [emoteManager imageURLForEmoteID:emoteID];
    if(!imageURL)
        FMLogFirst(10, "No image for emote %@ (%@)", emoteID, url);
    return imageURL ?: url;
}

static void loadChannelEmotes(NSString *channelID, dispatch_block_t completion) {
    [emoteManager loadEmotesForChannel:channelID completion:completion];
}

// Looks up the video's channel, then loads its emotes
static void loadVideoEmotes(NSString *videoID, dispatch_block_t completion) {
    dispatch_block_t load = ^{
        NSString *channelID = [channelIDsByVideoID objectForKey:videoID];
        if(channelID)
            loadChannelEmotes(channelID, completion);
        else if(completion)
            completion();
    };
    // The request and its response both ask, so the second one waits for the first one's lookup
    dispatch_group_t lookup;
    @synchronized(videoLookups) {
        lookup = videoLookups[videoID];
        if(!lookup && ![channelIDsByVideoID objectForKey:videoID]) {
            lookup = videoLookups[videoID] = dispatch_group_create();
            dispatch_group_enter(lookup);
            [emoteManager.httpClient ownerIDForVideoID:videoID completion:^(NSString *channelID) {
                @synchronized(videoLookups) {
                    if(FMIsChannelID(channelID))
                        [channelIDsByVideoID setObject:channelID forKey:videoID];
                    dispatch_group_leave(videoLookups[videoID]);
                    [videoLookups removeObjectForKey:videoID];
                }
            }];
        }
    }
    if(lookup)
        dispatch_group_notify(lookup, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), load);
    else
        load();
}

#pragma mark - Chat history

// Chat history (ChatHistory, and TheaterPortalPreload up to 31.x) and VOD chat (VideoCommentsBy*) come from GQL instead of
// KMPMobileChat
static NSSet<NSString *> *chatHistoryOperations;

static char gqlOperationsKey;

// The GQL operations in a request: its body is one operation or a batch of them. A request is looked at by several
// checks, so an immutable one keeps them rather than having its body parsed each time.
static NSArray *gqlOperations(NSURLRequest *request) {
    if(![request.URL.host isEqualToString:@"gql.twitch.tv"] || !request.HTTPBody)
        return @[];
    BOOL immutable = ![request isKindOfClass:[NSMutableURLRequest class]];
    NSArray *operations = immutable ? objc_getAssociatedObject(request, &gqlOperationsKey) : nil;
    if(operations)
        return operations;

    id json = [NSJSONSerialization JSONObjectWithData:request.HTTPBody options:0 error:nil];
    operations = [json isKindOfClass:[NSArray class]] ? json : @[json ?: @{}];
    if(immutable)
        objc_setAssociatedObject(request, &gqlOperationsKey, operations, OBJC_ASSOCIATION_RETAIN);
    return operations;
}

// Calls the block with each operation in the request and its response: one, or a batch of them
static void enumerateGQLResponses(id json, NSURLRequest *request, void (^block)(NSDictionary *operation, id response)) {
    NSArray *operations = gqlOperations(request);
    NSArray *responses = [json isKindOfClass:[NSArray class]] ? json : @[json];
    for(NSUInteger i = 0; i < operations.count && i < responses.count; i++)
        block(operations[i], responses[i]);
}

// The variables of each chat history operation in the request
static NSArray<NSDictionary *> *chatHistoryVariables(NSURLRequest *request, BOOL log) {
    NSMutableArray *variablesList = [[NSMutableArray alloc] init];
    for(NSDictionary *operation in gqlOperations(request)) {
        if(![operation isKindOfClass:[NSDictionary class]] || ![chatHistoryOperations containsObject:operation[@"operationName"]])
            continue;
        if(log)
            FMLog("Holding back %@ response to add emotes", operation[@"operationName"]);
        NSDictionary *variables = operation[@"variables"];
        [variablesList addObject:[variables isKindOfClass:[NSDictionary class]] ? variables : @{}];
    }
    return variablesList;
}

// VOD comment queries only have the video ID (numeric, like channel IDs)
static NSString *chatHistoryVideoID(NSURLRequest *request) {
    for(NSDictionary *variables in chatHistoryVariables(request, NO)) {
        if(FMIsChannelID(variables[@"videoID"]))
            return variables[@"videoID"];
    }
    return nil;
}

static BOOL isChatHistoryRequest(NSURLRequest *request) {
    NSArray<NSDictionary *> *variablesList = chatHistoryVariables(request, YES);
    // Start on the emotes now so the response doesn't have to wait as long
    for(NSDictionary *variables in variablesList) {
        if(FMIsChannelID(variables[@"channelID"]))
            loadChannelEmotes(variables[@"channelID"], nil);
        if(FMIsChannelID(variables[@"videoID"]))
            loadVideoEmotes(variables[@"videoID"], nil);
    }
    return variablesList.count > 0;
}

static NSArray *addEmotesToFragments(NSArray *fragments, NSDictionary<NSString *, FMEmote *> *nameRegistry, NSUInteger *emoteCount) {
    NSMutableArray *newFragments = [[NSMutableArray alloc] init];
    for(NSDictionary *fragment in fragments) {
        // Plain text fragments have no content
        if(![fragment isKindOfClass:[NSDictionary class]] || ![fragment[@"text"] isKindOfClass:[NSString class]]
           || (fragment[@"content"] && fragment[@"content"] != [NSNull null])) {
            [newFragments addObject:fragment];
            continue;
        }

        NSDictionary *previousContent = [newFragments.lastObject isKindOfClass:[NSDictionary class]] ? newFragments.lastObject[@"content"] : nil;
        BOOL afterEmote = [previousContent isKindOfClass:[NSDictionary class]] && [@"Emote" isEqual:previousContent[@"__typename"]];
        BOOL foundEmote = splitTextAtEmotes(fragment[@"text"], nameRegistry, afterEmote, ^(NSString *text) {
            [newFragments addObject:@{@"__typename": @"MessageFragment", @"text": text, @"content": [NSNull null]}];
        }, ^(NSString *name, NSString *emoteID) {
            [newFragments addObject:@{@"__typename": @"MessageFragment", @"text": name, @"content": @{@"__typename": @"Emote", @"emoteID": emoteID, @"setID": @"", @"token": name}}];
            (*emoteCount)++;
        });
        if(!foundEmote)
            [newFragments addObject:fragment];
    }
    return newFragments;
}

// Finds every channel { id recentChatMessages { content { contentFragments|messageFragments|fragments } } } in a
// response (native ChatHistory and TheaterPortalPreload, React Native ChatHistory)
static void addEmotesToChatHistory(id json) {
    if([json isKindOfClass:[NSArray class]]) {
        for(id item in json)
            addEmotesToChatHistory(item);
        return;
    }
    if(![json isKindOfClass:[NSMutableDictionary class]])
        return;

    NSArray *messages = json[@"recentChatMessages"];
    if([messages isKindOfClass:[NSArray class]] && FMIsChannelID(json[@"id"])) {
        // Whatever's in so far: the providers that answered, or globals at least, once they're in
        NSDictionary<NSString *, FMEmote *> *nameRegistry = [emoteManager emoteNameRegistryForChannel:json[@"id"]];
        BOOL loaded = [emoteManager hasEmotesForChannel:json[@"id"]];
        NSUInteger emoteCount = 0, withoutFragments = 0;
        for(NSDictionary *message in messages) {
            // So native chat knows the channel of history messages too (a timeout only dims messages from its channel)
            if([message isKindOfClass:[NSDictionary class]] && [message[@"id"] isKindOfClass:[NSString class]])
                [channelIDsByMessageID setObject:json[@"id"] forKey:message[@"id"]];
            NSMutableDictionary *content = [message isKindOfClass:[NSDictionary class]] ? message[@"content"] : nil;
            BOOL hasFragments = NO;
            if([content isKindOfClass:[NSMutableDictionary class]]) {
                for(NSString *key in @[@"contentFragments", @"messageFragments", @"fragments"]) {
                    if([content[key] isKindOfClass:[NSArray class]]) {
                        content[key] = addEmotesToFragments(content[key], nameRegistry, &emoteCount);
                        hasFragments = YES;
                    }
                }
            }
            if(!hasFragments)
                withoutFragments++;
        }
        // Many messages without fragments means the response shape changed
        FMLog("Chat history for channel %@: added %lu emotes to %lu messages (%lu without fragments, %lu emote names, %s)",
              json[@"id"], (unsigned long)emoteCount, (unsigned long)messages.count, (unsigned long)withoutFragments, (unsigned long)nameRegistry.count, loaded ? "all loaded" : "still loading");
        return;
    }

    for(id value in [json allValues])
        addEmotesToChatHistory(value);
}

// Adds the channels in a response whose chat history addEmotesToChatHistory adds emotes to
static void findChatHistoryChannels(id json, NSMutableSet<NSString *> *channelIDs) {
    if([json isKindOfClass:[NSArray class]]) {
        for(id item in json)
            findChatHistoryChannels(item, channelIDs);
        return;
    }
    if(![json isKindOfClass:[NSDictionary class]])
        return;
    if([json[@"recentChatMessages"] isKindOfClass:[NSArray class]] && FMIsChannelID(json[@"id"])) {
        [channelIDs addObject:json[@"id"]];
        return;
    }
    for(id value in [json allValues])
        findChatHistoryChannels(value, channelIDs);
}

static NSUInteger codePointCount(NSString *text) {
    return [text lengthOfBytesUsingEncoding:NSUTF32LittleEndianStringEncoding] / 4;
}

// Marks that join onto the character before them, like U+034F, which chatters add to get around the duplicate message
// check. After a space or an emote they'd glue the two into one composed sequence for anything that splits by those,
// so they're taken out there: they're invisible anyway.
static NSString *withoutJoinedMarks(NSString *text, BOOL afterEmote) {
    NSCharacterSet *marks = [NSCharacterSet nonBaseCharacterSet];
    if([text rangeOfCharacterFromSet:marks].location == NSNotFound)
        return text;
    NSMutableString *result = [[NSMutableString alloc] init];
    BOOL strip = afterEmote;
    for(NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        if(strip && [marks characterIsMember:c])
            continue;
        [result appendFormat:@"%C", c];
        strip = c == ' ';
    }
    return result;
}

// VOD comment fragments: plain text has no emote or mention. Emotes say where they are in the message (in code
// points, `to` inclusive), so offsets are counted over every fragment, as the text ends up after any is taken out.
static NSArray *addEmotesToVideoCommentFragments(NSArray *fragments, NSDictionary<NSString *, FMEmote *> *nameRegistry, NSUInteger *emoteCount) {
    NSMutableArray *newFragments = [[NSMutableArray alloc] init];
    __block NSUInteger offset = 0;
    __block BOOL afterEmote = NO;
    for(__strong NSDictionary *fragment in fragments) {
        NSString *text = [fragment isKindOfClass:[NSDictionary class]] ? fragment[@"text"] : nil;
        if(![text isKindOfClass:[NSString class]]) {
            [newFragments addObject:fragment];
            continue;
        }
        NSUInteger length = codePointCount(text);
        NSDictionary *emote = fragment[@"emote"];
        if(!FMIsNull(emote) || !FMIsNull(fragment[@"mention"])) {
            // Twitch's emotes move up by whatever was taken out before them (their ID has the position too)
            if([emote isKindOfClass:[NSDictionary class]] && length && ![emote[@"from"] isEqual:@(offset)]) {
                NSMutableDictionary *movedEmote = [emote mutableCopy];
                movedEmote[@"from"] = @(offset);
                movedEmote[@"to"] = @(offset + length - 1);
                if([emote[@"emoteID"] isKindOfClass:[NSString class]])
                    movedEmote[@"id"] = [NSString stringWithFormat:@"%@;%lu;%lu", emote[@"emoteID"], (unsigned long)offset, (unsigned long)(offset + length - 1)];
                NSMutableDictionary *movedFragment = [fragment mutableCopy];
                movedFragment[@"emote"] = movedEmote;
                fragment = movedFragment;
            }
            [newFragments addObject:fragment];
            offset += length;
            afterEmote = !FMIsNull(emote);
            continue;
        }

        NSString *fragmentType = fragment[@"__typename"] ?: @"VideoCommentMessageFragment";
        void (^addText)(NSString *) = ^(NSString *piece) {
            piece = withoutJoinedMarks(piece, afterEmote);
            if(piece.length)
                [newFragments addObject:@{@"__typename": fragmentType, @"text": piece, @"emote": [NSNull null], @"mention": [NSNull null]}];
            offset += codePointCount(piece);
            afterEmote = NO;
        };
        BOOL foundEmote = splitTextAtEmotes(text, nameRegistry, afterEmote, addText, ^(NSString *name, NSString *emoteID) {
            NSUInteger nameLength = codePointCount(name);
            // Apollo caches EmbeddedEmotes by ID, so it includes the position: with just the emote ID, every use of
            // the emote would share the from/to of whichever comment loaded last
            NSString *embeddedID = [NSString stringWithFormat:@"%@;%lu;%lu", emoteID, (unsigned long)offset, (unsigned long)(offset + nameLength - 1)];
            [newFragments addObject:@{@"__typename": fragmentType, @"text": name, @"mention": [NSNull null], @"emote": @{
                @"__typename": @"EmbeddedEmote", @"emoteID": emoteID, @"id": embeddedID, @"setID": @"", @"from": @(offset), @"to": @(offset + nameLength - 1)
            }}];
            offset += nameLength;
            afterEmote = YES;
            (*emoteCount)++;
        });
        if(!foundEmote) {
            NSString *cleanText = withoutJoinedMarks(text, afterEmote);
            if([cleanText isEqualToString:text]) {
                [newFragments addObject:fragment];
                offset += length;
                afterEmote = NO;
            } else {
                addText(text);
            }
        }
    }

    // Real messages never end in whitespace, and taking the marks out can leave some (in "LOL \u034f")
    NSDictionary *last = newFragments.lastObject;
    if([last isKindOfClass:[NSDictionary class]] && [last[@"text"] isKindOfClass:[NSString class]] && FMIsNull(last[@"emote"]) && FMIsNull(last[@"mention"])) {
        NSString *lastText = last[@"text"];
        NSRange end = [lastText rangeOfCharacterFromSet:[NSCharacterSet whitespaceCharacterSet].invertedSet options:NSBackwardsSearch];
        NSUInteger keep = end.location == NSNotFound ? 0 : NSMaxRange(end);
        if(keep < lastText.length && (keep || newFragments.count > 1)) {
            [newFragments removeLastObject];
            if(keep)
                [newFragments addObject:@{@"__typename": last[@"__typename"] ?: @"VideoCommentMessageFragment", @"text": [lastText substringToIndex:keep], @"emote": [NSNull null], @"mention": [NSNull null]}];
        }
    }

    return newFragments;
}

// Finds every comments { edges { node { message { messageFragments } } } } in a response
static void addEmotesToVideoComments(id json, NSDictionary<NSString *, FMEmote *> *nameRegistry, NSUInteger *emoteCount, NSUInteger *commentCount) {
    if([json isKindOfClass:[NSArray class]]) {
        for(id item in json)
            addEmotesToVideoComments(item, nameRegistry, emoteCount, commentCount);
        return;
    }
    if(![json isKindOfClass:[NSMutableDictionary class]])
        return;

    NSArray *edges = json[@"edges"];
    if([edges isKindOfClass:[NSArray class]]) {
        for(NSDictionary *edge in edges) {
            NSDictionary *node = [edge isKindOfClass:[NSDictionary class]] ? edge[@"node"] : nil;
            NSMutableDictionary *message = [node isKindOfClass:[NSDictionary class]] ? node[@"message"] : nil;
            if([message isKindOfClass:[NSMutableDictionary class]] && [message[@"messageFragments"] isKindOfClass:[NSArray class]]) {
                message[@"messageFragments"] = addEmotesToVideoCommentFragments(message[@"messageFragments"], nameRegistry, emoteCount);
                (*commentCount)++;
            }
        }
        return;
    }

    for(id value in [json allValues])
        addEmotesToVideoComments(value, nameRegistry, emoteCount, commentCount);
}

#pragma mark - Emote cards

// The emote whose card is open, if it's one of ours. Main thread only.
static FMEmote *emoteCardEmote;
// The same, for the React Native card, which is laid out off the main thread
static FMEmote *layoutEmoteCardEmote; // @synchronized([FMEmote class])

// Our emote that an EmoteCard operation asks for, or nil
static FMEmote *emoteCardEmoteFor(NSDictionary *operation) {
    if(![operation isKindOfClass:[NSDictionary class]] || ![@"EmoteCard" isEqual:operation[@"operationName"]])
        return nil;
    NSDictionary *variables = operation[@"variables"];
    NSString *freemoteID = [variables isKindOfClass:[NSDictionary class]] ? variables[@"emoteID"] : nil;
    NSString *emoteID = emoteIDFromFreemoteID(freemoteID);
    if(!emoteID)
        return nil;
    FMEmote *emote = emoteManager.emoteRegistry[emoteID];
    if(!emote)
        FMLogFirst(10, "Emote card for unknown emote %@", freemoteID);
    return emote;
}

// Whether the request is an emote card for one of our emotes. Every emote card request switches which card is open.
static BOOL isEmoteCardRequest(NSURLRequest *request) {
    BOOL isEmoteCard = NO;
    FMEmote *emote;
    for(NSDictionary *operation in gqlOperations(request)) {
        if([operation isKindOfClass:[NSDictionary class]] && [@"EmoteCard" isEqual:operation[@"operationName"]]) {
            isEmoteCard = YES;
            emote = emoteCardEmoteFor(operation);
        }
    }
    if(!isEmoteCard)
        return NO;

    if(emote)
        FMLog("Holding back the emote card for %@ (%@)", emote.emoteText, emote.emoteID);
    @synchronized([FMEmote class]) {
        layoutEmoteCardEmote = emote;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        emoteCardEmote = emote;
    });
    return emote != nil;
}

// Twitch doesn't know our emotes, so their cards get a made-up emote instead: a global one with no owner, which the
// card shows with just the image and name. The image goes through the URL rewrite like in chat.
static void addEmoteCards(id json, NSURLRequest *request) {
    enumerateGQLResponses(json, request, ^(NSDictionary *operation, id response) {
        FMEmote *emote = emoteCardEmoteFor(operation);
        if(!emote || ![response isKindOfClass:[NSMutableDictionary class]])
            return;
        // Its own ID (the image rewrite ignores anything after the emote ID): Apollo caches emotes by ID, and the
        // emote picker's copy of this emote (no type) mustn't turn into a GLOBALS one, or the other way around
        response[@"data"] = @{@"emote": @{
            @"__typename": @"Emote", @"id": [freemoteEmoteID(emote) stringByAppendingString:@"_card"], @"token": emote.emoteText, @"setID": @"",
            @"type": @"GLOBALS", @"owner": [NSNull null], @"subscriptionProduct": [NSNull null], @"bitsBadgeTierSummary": [NSNull null]
        }};
        [response removeObjectForKey:@"errors"];
        FMLog("Answered the emote card for %@", emote.emoteText);
    });
}

#pragma mark - Emote picker

// The React Native screen's emote picker, and its : autocomplete, show the emote sets from Twitch's ChatEmoteSets query:
// channel(id:) { self { availableEmoteSets { id emotes { id setID token type assetType modifiers { code } } owner { id
// login displayName profileImageURL } } } }. Each of our providers is added as a set with its own owner, which the
// picker shows as a section titled with the owner's displayName and its profileImageURL as the avatar. Twitch skips any
// emote whose token an earlier set already has, so Twitch's own emotes win a name.

// The channel of a ChatEmoteSets operation, or nil for any other operation
static NSString *emoteSetsChannelIDFor(NSDictionary *operation) {
    if(![operation isKindOfClass:[NSDictionary class]] || ![@"ChatEmoteSets" isEqual:operation[@"operationName"]])
        return nil;
    NSDictionary *variables = operation[@"variables"];
    NSString *channelID = [variables isKindOfClass:[NSDictionary class]] ? variables[@"channelID"] : nil;
    return FMIsChannelID(channelID) ? channelID : nil;
}

static NSString *emoteSetsChannelID(NSURLRequest *request) {
    for(NSDictionary *operation in gqlOperations(request)) {
        NSString *channelID = emoteSetsChannelIDFor(operation);
        if(channelID)
            return channelID;
    }
    return nil;
}

// Whether the request is ChatEmoteSets, which then starts loading the channel's emotes
static BOOL isEmoteSetsRequest(NSURLRequest *request) {
    NSString *channelID = emoteSetsChannelID(request);
    if(channelID) {
        FMLog("Holding back ChatEmoteSets for channel %@ to add emotes to the emote picker", channelID);
        loadChannelEmotes(channelID, nil);
    }
    return channelID != nil;
}

// Whether Twitch's windows are dark. Twitch's theme setting overrides their interface style, so this follows it.
static BOOL isDarkInterface(void) {
    __block BOOL dark = YES;
    dispatch_block_t read = ^{
        for(UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if([scene isKindOfClass:[UIWindowScene class]] && ((UIWindowScene *)scene).windows.count) {
                dark = ((UIWindowScene *)scene).windows.firstObject.traitCollection.userInterfaceStyle != UIUserInterfaceStyleLight;
                return;
            }
        }
    };
    if(NSThread.isMainThread)
        read();
    else
        dispatch_sync(dispatch_get_main_queue(), read);
    return dark;
}

// 7TV's logo, as a data URL. Their logo is black, or white in dark mode (7tv.app/favicon.svg), so it's drawn here in
// the color for Twitch's current theme: any image URL would be one color in both.
static NSString *sevenTVLogoURL(void) {
    static NSString *urls[2]; // @synchronized, [light, dark]
    BOOL dark = isDarkInterface();
    @synchronized([NSString class]) {
        if(urls[dark])
            return urls[dark];
    }

    // The logo's three shapes, on its 128 x 128 canvas
    static const CGPoint shapes[][16] = {
        {{90.986, 45.953}, {95.9196, 37.3498}, {98.584, 32.801}, {93.65, 24.1978}, {93.65, 24}, {67.3036, 24}, {77.1712, 41.2064}, {79.9344, 45.953}},
        {{36.6158, 103.703}, {66.2184, 52.0842}, {69.8692, 45.7554}, {60.0016, 28.549}, {57.2388, 24.099}, {15.598, 24.099}, {10.6642, 32.7022}, {8, 37.251},
         {12.9338, 45.8542}, {12.9338, 46.052}, {44.5098, 46.052}, {19.841, 89.068}, {16.3874, 95.1992}, {21.3212, 103.802}, {21.3212, 104}, {36.6158, 104}},
        {{77.862, 103.703}, {92.9592, 103.703}, {112.694, 69.29}, {116.148, 63.357}, {111.214, 54.7538}, {111.214, 54.556}, {96.0184, 54.556}, {86.1508, 71.7624},
         {85.46, 73.048}, {75.5924, 55.8415}, {74.902, 54.556}, {65.0344, 71.7624}, {62.2716, 76.5088}, {77.0728, 102.318}},
    };
    static const size_t shapeSizes[] = {8, 16, 14};
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.scale = 1;
    UIImage *image = [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(128, 128) format:format] imageWithActions:^(UIGraphicsImageRendererContext *context) {
        [(dark ? UIColor.whiteColor : UIColor.blackColor) setFill];
        for(size_t i = 0; i < sizeof(shapeSizes) / sizeof(*shapeSizes); i++) {
            UIBezierPath *path = [UIBezierPath bezierPath];
            [path moveToPoint:shapes[i][0]];
            for(size_t j = 1; j < shapeSizes[i]; j++)
                [path addLineToPoint:shapes[i][j]];
            [path closePath];
            [path fill];
        }
    }];
    NSString *url = [@"data:image/png;base64," stringByAppendingString:[UIImagePNGRepresentation(image) base64EncodedStringWithOptions:0]];
    @synchronized([NSString class]) {
        urls[dark] = url;
    }
    return url;
}

// One set per provider, in this order: the channel's emotes first, then globals, each by name
static NSArray<NSDictionary *> *emotePickerSets(NSString *channelID, NSString **summary) {
    NSArray<NSDictionary *> *providers = @[
        @{@"login": @"7tv", @"displayName": @"7TV", @"profileImageURL": sevenTVLogoURL()},
        @{@"login": @"betterttv", @"displayName": @"BetterTTV", @"profileImageURL": @"https://betterttv.com/favicon.png"},
        @{@"login": @"frankerfacez", @"displayName": @"FrankerFaceZ", @"profileImageURL": @"https://www.frankerfacez.com/static/images/favicon-96.png"},
    ];
    // Provider name -> its emotes' names
    NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *namesByProvider = [[NSMutableDictionary alloc] init];
    for(NSDictionary *provider in providers)
        namesByProvider[provider[@"displayName"]] = [NSMutableArray array];
    NSDictionary<NSString *, FMEmote *> *nameRegistry = [emoteManager emoteNameRegistryForChannel:channelID];
    [nameRegistry enumerateKeysAndObjectsUsingBlock:^(NSString *name, FMEmote *emote, BOOL *stop) {
        [namesByProvider[emote.providerName] addObject:name];
    }];

    NSMutableArray<NSDictionary *> *sets = [[NSMutableArray alloc] init];
    NSMutableArray<NSString *> *counts = [[NSMutableArray alloc] init];
    for(NSUInteger i = 0; i < providers.count; i++) {
        NSMutableArray<NSString *> *names = namesByProvider[providers[i][@"displayName"]];
        [names sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
            BOOL globalA = nameRegistry[a].isGlobal, globalB = nameRegistry[b].isGlobal;
            if(globalA != globalB)
                return globalA ? NSOrderedDescending : NSOrderedAscending;
            return [a localizedCaseInsensitiveCompare:b];
        }];
        if(!names.count) {
            [counts addObject:[NSString stringWithFormat:@"%@ 0", providers[i][@"displayName"]]];
            continue;
        }

        // The owner is the same made-up user in every channel; the set (and so its emote list) is per channel
        NSString *setID = [NSString stringWithFormat:@"%@%@_%@", FMEmoteIDPrefix, providers[i][@"login"], channelID];
        NSMutableArray<NSDictionary *> *emotes = [[NSMutableArray alloc] init];
        // A 7TV channel can add a global under an alias: one ID under two names. Apollo would merge the two into one
        // cached emote and the picker would drop one, so only the first (the channel's name) goes in.
        NSMutableSet<NSString *> *addedIDs = [[NSMutableSet alloc] init];
        for(NSString *name in names) {
            FMEmote *emote = nameRegistry[name];
            if([addedIDs containsObject:emote.emoteID])
                continue;
            [addedIDs addObject:emote.emoteID];
            [emotes addObject:@{
                @"__typename": @"Emote", @"id": freemoteEmoteID(emote), @"setID": setID, @"token": name,
                // No type: the picker sorts Twitch's types into their own sections (GLOBALS into Global, etc.)
                @"type": [NSNull null], @"assetType": emote.isAnimated ? @"ANIMATED" : @"STATIC", @"modifiers": @[]
            }];
        }
        [counts addObject:[NSString stringWithFormat:@"%@ %lu", providers[i][@"displayName"], (unsigned long)emotes.count]];
        NSMutableDictionary *owner = [providers[i] mutableCopy];
        owner[@"__typename"] = @"User";
        owner[@"id"] = [FMEmoteIDPrefix stringByAppendingString:providers[i][@"login"]];
        [sets addObject:@{@"__typename": @"EmoteSet", @"id": setID, @"emotes": emotes, @"owner": owner}];
    }
    *summary = [counts componentsJoinedByString:@", "];
    return sets;
}

static void addEmotePickerSets(id json, NSURLRequest *request) {
    enumerateGQLResponses(json, request, ^(NSDictionary *operation, id response) {
        NSString *channelID = emoteSetsChannelIDFor(operation);
        if(!channelID)
            return;
        NSMutableDictionary *channelSelf = FMValueAtPath(response, @[@"data", @"channel", @"self"]);
        NSArray *sets = [channelSelf isKindOfClass:[NSMutableDictionary class]] ? channelSelf[@"availableEmoteSets"] : nil;
        if(![sets isKindOfClass:[NSArray class]]) {
            // Logged out (no self), or the response shape changed
            FMLog("ChatEmoteSets for channel %@ has no availableEmoteSets, the emote picker stays as is", channelID);
            return;
        }
        NSString *summary;
        NSArray<NSDictionary *> *newSets = emotePickerSets(channelID, &summary);
        channelSelf[@"availableEmoteSets"] = [sets arrayByAddingObjectsFromArray:newSets];
        FMLog("Emote picker for channel %@: added %@ emotes (%s)", channelID, summary, [emoteManager hasEmotesForChannel:channelID] ? "all loaded" : "still loading");
    });
}

static id swiftIvar(id object, const char *name) {
    Ivar ivar = class_getInstanceVariable([object class], name);
    return ivar ? object_getIvar(object, ivar) : nil;
}

// Where an ivar's value is stored in the object, or NULL: for Swift values that aren't objects
static const uint8_t *ivarAddress(id object, const char *name) {
    Ivar ivar = object ? class_getInstanceVariable(object_getClass(object), name) : NULL;
    return ivar ? (const uint8_t *)(__bridge void *)object + ivar_getOffset(ivar) : NULL;
}

// Nothing is mapped below 4 GB in an arm64 app, so a Swift reference is never under this, and an Optional's nil (an extra
// inhabitant of a reference in it) always is
#define FMLeastValidPointer 0x100000000ULL

// A Swift String's value, from its two words as the Swift ABI fixes them, or nil for a kind this doesn't read. A small one
// keeps up to 15 UTF-8 bytes inline (bit 61 of the second word, count in bits 56-59). A large one points to its storage,
// whose UTF-8 starts 32 bytes in (bit 60 of the first word, count in its low 48 bits), or (bit 62) to the NSString it was
// bridged from.
static NSString *swiftString(const uint8_t *value) {
    uint64_t countAndFlags = *(const uint64_t *)value, object = *(const uint64_t *)(value + 8);
    if(object & (1ULL << 61))
        return [[NSString alloc] initWithBytes:value length:MIN((object >> 56) & 0xF, 15) encoding:NSUTF8StringEncoding];
    uintptr_t address = (uintptr_t)(object & 0x0FFFFFFFFFFFFFFFULL);
    if(address < FMLeastValidPointer)
        return nil;
    if(object & (1ULL << 62)) {
        id string = (__bridge id)(void *)address;
        return [string isKindOfClass:[NSString class]] ? [string copy] : nil;
    }
    NSUInteger count = (NSUInteger)(countAndFlags & 0xFFFFFFFFFFFFULL);
    if(!(countAndFlags & (1ULL << 60)) || count > 0x100000)
        return nil;
    return [[NSString alloc] initWithBytes:(const void *)(address + 32) length:count encoding:NSUTF8StringEncoding];
}

static BOOL isSwiftDictionaryStorage(Class cls) {
    for(; cls; cls = class_getSuperclass(cls)) {
        if(strstr(class_getName(cls), "RawDictionaryStorage"))
            return YES;
    }
    return NO;
}

// A Swift [Int: SomeClass] as an NSDictionary, or nil for a kind this doesn't read. It's one reference to storage laid out
// as the Swift ABI fixes it: the count at 16, log2 of the bucket count at 32, the keys and values at 48 and 56, and a
// bitmap of the buckets in use from 64.
static NSDictionary<NSNumber *, id> *swiftIntKeyedDictionary(const uint8_t *value) {
    uint64_t reference = *(const uint64_t *)value;
    // Bits 62 and 63 are an NSDictionary it was bridged from, which one built in Swift isn't
    if(reference < FMLeastValidPointer || reference >> 62)
        return nil;
    const uint8_t *storage = (const uint8_t *)(uintptr_t)reference;
    // Held while it's read, so a change to the property meanwhile copies it rather than freeing it
    __attribute__((objc_precise_lifetime)) id owner = (__bridge id)(void *)storage;
    if(!isSwiftDictionaryStorage(object_getClass(owner)))
        return nil;
    NSInteger count = *(const NSInteger *)(storage + 16);
    int8_t scale = *(const int8_t *)(storage + 32);
    if(!count)
        return @{};
    if(count < 0 || scale < 0 || scale > 24 || count > (1L << scale))
        return nil;
    const NSInteger *keys = *(const NSInteger *const *)(storage + 48);
    void *const *values = *(void *const *const *)(storage + 56);
    const uint64_t *bitmap = (const uint64_t *)(storage + 64);
    NSMutableDictionary<NSNumber *, id> *dictionary = [NSMutableDictionary dictionaryWithCapacity:count];
    for(NSUInteger bucket = 0; bucket < (1UL << scale) && dictionary.count < (NSUInteger)count; bucket++) {
        id element = (bitmap[bucket / 64] >> (bucket % 64)) & 1 ? (__bridge id)values[bucket] : nil;
        if(element)
            dictionary[@(keys[bucket])] = element;
    }
    return dictionary.count == (NSUInteger)count ? dictionary : nil;
}

// A row at the end of the account menu's last section opens our settings, like TwitchAdBlock's. TwitchAdBlock hooks the
// same methods and takes whatever the last row is, so ours goes right after the rows from the hooks under ours
// (freemote_settingsRow), and while we pass a call down, our row count leaves our row out. That way the two rows don't
// collide whichever tweak hooks first. Table view calls are main thread only.
static BOOL forwardingAccountMenuCall;

static UIImage *twitchIcon(NSString *name, NSString *systemName) {
    // The icons moved from TwitchCoreUI to TwitchCoreUIAssets
    for(NSString *bundleID in @[@"tv.twitch.TwitchCoreUIAssets", @"twitch.TwitchCoreUI"]) {
        UIImage *image = [UIImage imageNamed:name inBundle:[NSBundle bundleWithIdentifier:bundleID] compatibleWithTraitCollection:nil];
        if(image)
            return image;
    }
    return [UIImage systemImageNamed:systemName];
}

static UITableViewCell *settingsCell(void) {
    Class cellClass = objc_getClass("_TtC6Twitch34ConfigurableAccessoryTableViewCell");
    if(!cellClass) {
        FMLogFirst(1, "No ConfigurableAccessoryTableViewCell, the settings row is a plain one");
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        cell.textLabel.text = @"Freemote";
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }
    ConfigurableAccessoryTableViewCell *cell = [[cellClass alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"Twitch.ConfigurableAccessoryTableViewCell"];
    [cell configureWithTitle:@"Freemote"];
    // Swift-only stored Bool in 31.x (no setter), so set the ivar; without it the cell keeps
    // UIKit's grouped background instead of the theme's
    Ivar defaultBackgroundIvar = class_getInstanceVariable(object_getClass(cell), "useDefaultBackgroundColor");
    if(defaultBackgroundIvar)
        *(BOOL *)((uint8_t *)(__bridge void *)cell + ivar_getOffset(defaultBackgroundIvar)) = YES;
    else if([cell respondsToSelector:@selector(setUseDefaultBackgroundColor:)])
        cell.useDefaultBackgroundColor = YES;
    // No tint, like Twitch's rows: the arrow takes the color it inherits
    cell.accessoryView = [[UIImageView alloc] initWithImage:twitchIcon(@"arrow-forward-Icon", @"chevron.right")];
    UIImageView *iconView = swiftIvar(cell, "customImageView");
    if([iconView isKindOfClass:[UIImageView class]]) {
        iconView.image = twitchIcon(@"Emotes-Icon", @"face.smiling");
        iconView.hidden = NO;
    }
    return cell;
}

%hook AccountMenuViewController

%property (nonatomic, assign) NSInteger freemote_settingsRow;

%new(B@:@@)
- (BOOL)freemote_isSettingsRow:(NSIndexPath *)indexPath tableView:(UITableView *)tableView {
    return indexPath.section == [self numberOfSectionsInTableView:tableView] - 1 && indexPath.row == [self freemote_settingsRow];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    NSInteger rows = %orig;
    if(forwardingAccountMenuCall || section != [self numberOfSectionsInTableView:tableView] - 1)
        return rows;
    [self setFreemote_settingsRow:rows];
    return rows + 1;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if([self freemote_isSettingsRow:indexPath tableView:tableView])
        return settingsCell();
    forwardingAccountMenuCall = YES;
    UITableViewCell *cell = %orig;
    forwardingAccountMenuCall = NO;
    return cell;
}

// Twitch looks the row up in its own row model here, which doesn't have ours
- (void)tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell forRowAtIndexPath:(NSIndexPath *)indexPath {
    if([self freemote_isSettingsRow:indexPath tableView:tableView])
        return;
    forwardingAccountMenuCall = YES;
    %orig;
    forwardingAccountMenuCall = NO;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if([self freemote_isSettingsRow:indexPath tableView:tableView]) {
        [tableView deselectRowAtIndexPath:indexPath animated:YES];
        [[self navigationController] pushViewController:[[FMSettingsViewController alloc] initWithStyle:UITableViewStyleInsetGrouped] animated:YES];
        return;
    }
    forwardingAccountMenuCall = YES;
    %orig;
    forwardingAccountMenuCall = NO;
}

%end

// Twitch's link purple
static UIColor *linkColor(void) {
    return [UIColor colorWithRed:0xA9 / 255.0 green:0x70 / 255.0 blue:0xFF / 255.0 alpha:1];
}

// e.g. 7tv.app/emotes/<id>
static NSString *pageURLText(NSURL *pageURL) {
    return [pageURL.host stringByAppendingString:pageURL.path];
}

// The made-up card says "Twitch Global Emote": say where the emote is really from, and link to its page
static void updateEmoteCardTitle(EmoteCardTitleView *titleView, FMEmote *emote) {
    // Lazy Swift properties: nil until the card first uses them
    UITextView *titleTextView = swiftIvar(titleView, "$__lazy_storage_$_titleTextView");
    UILabel *subtitleLabel = swiftIvar(titleView, "$__lazy_storage_$_subtitleLabel");
    UIStackView *labelsStackView = swiftIvar(titleView, "$__lazy_storage_$_labelsStackView");
    if(![titleTextView isKindOfClass:[UITextView class]] || ![subtitleLabel isKindOfClass:[UILabel class]] || ![labelsStackView isKindOfClass:[UIStackView class]])
        return;
    // A Twitch emote's card that opened before its request went out
    if([titleTextView.text rangeOfString:emote.emoteText].location == NSNotFound)
        return;

    NSString *description = [emote emoteDescription];
    if(![subtitleLabel.text isEqualToString:description]) {
        subtitleLabel.text = description;
        subtitleLabel.hidden = NO;
    }

    if(!emote.pageURL || titleView.freemote_emoteCardLink)
        return;
    // A text view opens its links when tapped, like a link in chat
    NSURL *pageURL = emote.pageURL;
    NSMutableParagraphStyle *paragraphStyle = [[NSMutableParagraphStyle alloc] init];
    paragraphStyle.alignment = subtitleLabel.textAlignment;
    UITextView *link = [[UITextView alloc] init];
    link.attributedText = [[NSAttributedString alloc] initWithString:pageURLText(pageURL) attributes:@{
        NSLinkAttributeName: pageURL, NSFontAttributeName: subtitleLabel.font, NSParagraphStyleAttributeName: paragraphStyle
    }];
    link.linkTextAttributes = @{NSForegroundColorAttributeName: linkColor()};
    link.editable = NO;
    link.scrollEnabled = NO;
    link.backgroundColor = [UIColor clearColor];
    link.textContainerInset = UIEdgeInsetsZero;
    link.textContainer.lineFragmentPadding = 0;
    link.textContainer.maximumNumberOfLines = 1;
    link.textContainer.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [labelsStackView addArrangedSubview:link];
    titleView.freemote_emoteCardLink = link;
    FMLog("Added details to the emote card for %@", emote.emoteText);
}

%hook EmoteCardTitleView

%property (nonatomic, strong) UITextView *freemote_emoteCardLink;

// The card fills in its labels after the view is created, so check whenever it lays out
- (void)layoutSubviews {
    %orig;
    if(emoteCardEmote)
        updateEmoteCardTitle(self, emoteCardEmote);
}

%end

// The React Native stream screen's card is drawn by Fabric, whose text all goes through here (to measure and to draw), so
// its "Twitch Global Emote" subtitle is swapped out, with the emote's page under it. paragraphAttributes is a C++ struct,
// passed by pointer.
%hook RCTTextLayoutManager

- (NSTextStorage *)_textStorageAndLayoutManagerWithAttributesString:(NSAttributedString *)attributedString paragraphAttributes:(void *)paragraphAttributes size:(CGSize)size {
    FMEmote *emote;
    @synchronized([FMEmote class]) {
        emote = layoutEmoteCardEmote;
    }
    if(emote && [attributedString.string isEqualToString:@"Twitch Global Emote"]) {
        NSMutableAttributedString *newString = [attributedString mutableCopy];
        [newString replaceCharactersInRange:NSMakeRange(0, newString.length) withString:[emote emoteDescription]];
        if(emote.pageURL) {
            NSMutableDictionary *attributes = [[attributedString attributesAtIndex:0 effectiveRange:NULL] mutableCopy];
            attributes[NSForegroundColorAttributeName] = linkColor();
            [newString appendAttributedString:[[NSAttributedString alloc] initWithString:[@"\n" stringByAppendingString:pageURLText(emote.pageURL)] attributes:attributes]];
        }
        attributedString = newString;
        FMLogFirst(5, "Replaced the React Native emote card's subtitle for %@", emote.emoteText);
    }
    return %orig(attributedString, paragraphAttributes, size);
}

%end

// attributedText is the text before the swap above. Fabric reuses its views for other text, so this is checked again
// when tapped.
static BOOL isEmoteCardSubtitle(RCTParagraphComponentView *view) {
    return emoteCardEmote.pageURL && [view respondsToSelector:@selector(attributedText)]
        && [view.attributedText.string isEqualToString:@"Twitch Global Emote"];
}

@interface FMEmoteCardLinkOpener : NSObject <UIGestureRecognizerDelegate>
@end

@implementation FMEmoteCardLinkOpener

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)recognizer {
    return isEmoteCardSubtitle((RCTParagraphComponentView *)recognizer.view);
}

- (void)open:(UITapGestureRecognizer *)recognizer {
    if(isEmoteCardSubtitle((RCTParagraphComponentView *)recognizer.view))
        [[UIApplication sharedApplication] openURL:emoteCardEmote.pageURL options:@{} completionHandler:nil];
}

@end

// Tapping the React Native card's subtitle opens the emote's page
static void addEmoteCardLink(RCTParagraphComponentView *view) {
    static FMEmoteCardLinkOpener *opener; // gesture recognizers don't keep their target or delegate
    if(!view.window || !isEmoteCardSubtitle(view) || view.freemote_emoteCardLinkTap)
        return;
    if(!opener)
        opener = [[FMEmoteCardLinkOpener alloc] init];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:opener action:@selector(open:)];
    tap.delegate = opener;
    tap.cancelsTouchesInView = NO;
    [view addGestureRecognizer:tap];
    view.freemote_emoteCardLinkTap = tap;
    FMLog("Added a link to the React Native emote card for %@", emoteCardEmote.emoteText);
}

%hook RCTParagraphComponentView

%property (nonatomic, strong) UITapGestureRecognizer *freemote_emoteCardLinkTap;

- (void)didMoveToWindow {
    %orig;
    addEmoteCardLink(self);
}

- (void)layoutSubviews {
    %orig;
    addEmoteCardLink(self);
}

%end

#pragma mark - Recent messages

// Twitch's ChatHistory only has a chat's last few messages, so the React Native screen's gets the ones from
// recent-messages.robotty.de merged in. Its chat (prependHistory) puts the history above whatever came in live, leaves
// out messages it already has, and keeps 150 lines in all. Native chat's ChatHistory is another query, left as is.

static char recentMessagesKey;

// Deleted messages in the history are kept like live ones (see FMReactNativePatch.m), defined with the rest of the
// React Native patch's calls
static BOOL canKeepDeletedHistoryMessages(void);
static void sendDeletedHistoryMessages(NSSet<NSString *> *messageIDs);
static BOOL sendLateHistory(NSString *channelLogin, NSDictionary *data);

// The channel a React Native ChatHistory operation asks for (the native one has no channelLogin), or nil
static NSString *chatHistoryChannelLoginFor(NSDictionary *operation) {
    if(![operation isKindOfClass:[NSDictionary class]] || ![@"ChatHistory" isEqual:operation[@"operationName"]])
        return nil;
    NSDictionary *variables = operation[@"variables"];
    NSString *login = [variables isKindOfClass:[NSDictionary class]] ? variables[@"channelLogin"] : nil;
    if(![login isKindOfClass:[NSString class]] || !login.length)
        return nil;
    // It goes into a URL
    login = login.lowercaseString;
    NSCharacterSet *loginCharacters = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz0123456789_"];
    return [login rangeOfCharacterFromSet:loginCharacters.invertedSet].location == NSNotFound ? login : nil;
}

// The recent messages for a React Native task's ChatHistory, or nil for any other task. The request for them starts
// the first time this is called, which is when the task is sent.
static FMRecentMessages *recentMessagesForTask(NSURLSessionTask *task, NSURLRequest *request) {
    id recent = objc_getAssociatedObject(task, &recentMessagesKey);
    if(!recent) {
        recent = [NSNull null];
        if([NSUserDefaults.standardUserDefaults boolForKey:FMChatHistoryKey]) {
            for(NSDictionary *operation in gqlOperations(request)) {
                NSString *login = chatHistoryChannelLoginFor(operation);
                if(!login)
                    continue;
                FMLog("Getting recent messages for %@ to add to its chat history", login);
                recent = [[FMRecentMessages alloc] initWithChannelLogin:login];
                break;
            }
        }
        objc_setAssociatedObject(task, &recentMessagesKey, recent, OBJC_ASSOCIATION_RETAIN);
    }
    return [recent isKindOfClass:[FMRecentMessages class]] ? recent : nil;
}

// Recent messages that come in after Twitch's history was handed over: the ones from before Twitch's oldest message go
// to the React Native patch, which puts them above the chat's lines (see addHistory in FMReactNativePatch.m).
// twitchMessages: a copy of Twitch's recentChatMessages, as they were handed over.
static void addLateRecentMessages(FMRecentMessages *recent, NSArray *twitchMessages, NSString *channelID) {
    if(!recent.messages.count) {
        FMLog("Recent messages for %@ came in late, but there were none", recent.channelLogin);
        return;
    }
    NSMutableSet<NSString *> *deletedIDs = canKeepDeletedHistoryMessages() ? [[NSMutableSet alloc] init] : nil;
    NSArray *merged = FMMergeChatHistory(twitchMessages, recent, deletedIDs);
    if(!merged) {
        FMLog("Recent messages for %@ came in late, but couldn't be merged", recent.channelLogin);
        return;
    }
    NSMutableSet<NSString *> *twitchIDs = [[NSMutableSet alloc] init];
    for(NSDictionary *message in twitchMessages) {
        if([message isKindOfClass:[NSDictionary class]] && [message[@"id"] isKindOfClass:[NSString class]])
            [twitchIDs addObject:message[@"id"]];
    }
    // Oldest first, so everything before Twitch's first message is older than all of Twitch's history
    NSMutableArray *older = [[NSMutableArray alloc] init];
    for(NSDictionary *message in merged) {
        if([twitchIDs containsObject:message[@"id"]])
            break;
        [older addObject:message];
    }
    // Also dims Twitch's own messages that were deleted, even when none are older
    if(deletedIDs.count)
        sendDeletedHistoryMessages(deletedIDs);
    if(!older.count) {
        FMLog("Recent messages for %@ came in late, but none are older than its chat history", recent.channelLogin);
        return;
    }
    NSMutableDictionary *channel = [@{@"__typename": @"Channel", @"id": channelID, @"recentChatMessages": older} mutableCopy];
    addEmotesToChatHistory(channel);
    if(sendLateHistory(recent.channelLogin, @{@"channel": channel}))
        FMLog("Recent messages for %@ came in late: sent %lu older than its chat history to add above it", recent.channelLogin, (unsigned long)older.count);
}

// Before emotes are added, so the recent messages get ours too
static void addRecentMessages(id json, NSURLRequest *request, FMRecentMessages *recent) {
    if(!recent)
        return;
    BOOL late = !recent.done;
    enumerateGQLResponses(json, request, ^(NSDictionary *operation, id response) {
        if(![recent.channelLogin isEqual:chatHistoryChannelLoginFor(operation)])
            return;
        NSMutableDictionary *channel = FMValueAtPath(response, @[@"data", @"channel"]);
        if(![channel isKindOfClass:[NSMutableDictionary class]]) {
            FMLog("ChatHistory for %@ has no channel, its chat history stays as is", recent.channelLogin);
            return;
        }
        NSArray *messages = [channel[@"recentChatMessages"] isKindOfClass:[NSArray class]] ? channel[@"recentChatMessages"] : @[];
        if(late) {
            // A copy: the response is still being rewritten (emotes) when the request can finish
            NSData *messagesData = [NSJSONSerialization dataWithJSONObject:messages options:0 error:nil];
            NSArray *twitchMessages = messagesData ? [NSJSONSerialization JSONObjectWithData:messagesData options:NSJSONReadingMutableContainers error:nil] : nil;
            NSString *channelID = channel[@"id"];
            if(![twitchMessages isKindOfClass:[NSArray class]] || !FMIsChannelID(channelID)) {
                FMLog("Recent messages for %@ didn't come in time, its chat history stays as is", recent.channelLogin);
                return;
            }
            FMLog("Recent messages for %@ didn't come in time, they'll be added when they do", recent.channelLogin);
            [recent whenDone:^{
                addLateRecentMessages(recent, twitchMessages, channelID);
            }];
            return;
        }
        NSMutableSet<NSString *> *deletedIDs = canKeepDeletedHistoryMessages() ? [[NSMutableSet alloc] init] : nil;
        NSArray *merged = FMMergeChatHistory(messages, recent, deletedIDs);
        if(!merged) {
            // The response shape changed
            FMLog("ChatHistory for %@ has a message without an ID or time, its chat history stays as is", recent.channelLogin);
            return;
        }
        channel[@"recentChatMessages"] = merged;
        // Before the response is handed over, so the rows know by the time they're drawn
        if(deletedIDs.count)
            sendDeletedHistoryMessages(deletedIDs);
        FMLog("Chat history for %@: %lu messages from Twitch and %lu recent messages make %lu (%lu deleted, %s)", recent.channelLogin,
              (unsigned long)messages.count, (unsigned long)recent.messages.count, (unsigned long)merged.count, (unsigned long)deletedIDs.count, deletedIDs ? "kept" : "left out");
    });
}

#pragma mark - Held back responses

static NSData *responseDataWithEmotes(NSData *data, NSURLRequest *request, FMRecentMessages *recentMessages) {
    NSError *error;
    id json = [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:&error];
    if(!json) {
        FMLog("Held back response isn't JSON (%lu bytes), left as is: %@", (unsigned long)data.length, error.localizedDescription);
        return data;
    }
    addRecentMessages(json, request, recentMessages);
    addEmotesToChatHistory(json);
    addEmoteCards(json, request);
    addEmotePickerSets(json, request);

    NSString *videoID = chatHistoryVideoID(request);
    if(videoID) {
        NSString *channelID = [channelIDsByVideoID objectForKey:videoID];
        NSDictionary<NSString *, FMEmote *> *nameRegistry = [emoteManager emoteNameRegistryForChannel:channelID];
        NSUInteger emoteCount = 0, commentCount = 0;
        addEmotesToVideoComments(json, nameRegistry, &emoteCount, &commentCount);
        // No comments means the response shape changed
        FMLog("VOD chat for video %@ (channel %@): added %lu emotes to %lu comments (%lu emote names)",
              videoID, channelID, (unsigned long)emoteCount, (unsigned long)commentCount, (unsigned long)nameRegistry.count);
    }

    NSData *newData = [NSJSONSerialization dataWithJSONObject:json options:0 error:&error];
    if(!newData)
        FMLog("Couldn't serialize held back response, left as is: %@", error.localizedDescription);
    return newData ?: data;
}

static char heldResponseBufferKey;

// The response buffer for a chat history, emote card or emote picker task, or nil for any other task
static NSMutableData *heldResponseBuffer(NSURLSessionTask *task) {
    id buffer = objc_getAssociatedObject(task, &heldResponseBufferKey);
    if(!buffer) {
        // Every check has to run: they start loading emotes and track which emote card is open
        BOOL hold = isChatHistoryRequest(task.originalRequest);
        hold = isEmoteCardRequest(task.originalRequest) || hold;
        hold = isEmoteSetsRequest(task.originalRequest) || hold;
        buffer = hold ? [[NSMutableData alloc] init] : [NSNull null];
        objc_setAssociatedObject(task, &heldResponseBufferKey, buffer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return [buffer isKindOfClass:[NSMutableData class]] ? buffer : nil;
}

// YES if the chunk was held back
static BOOL holdResponseData(NSURLSessionDataTask *task, NSData *data) {
    NSMutableData *buffer = heldResponseBuffer(task);
    [buffer appendData:data];
    return buffer != nil;
}

// The rewritten response to hand over before the task completes, or nil if it wasn't held back.
static NSData *finishHeldResponse(NSURLSessionTask *task, NSError *error) {
    NSMutableData *buffer = heldResponseBuffer(task);
    if(!buffer || ![task isKindOfClass:[NSURLSessionDataTask class]])
        return nil;
    objc_setAssociatedObject(task, &heldResponseBufferKey, [NSNull null], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if(error)
        FMLog("Held back request failed, left as is: %@", error.localizedDescription);
    // Only set on React Native's ChatHistory tasks
    id recentMessages = objc_getAssociatedObject(task, &recentMessagesKey);
    return error ? buffer : responseDataWithEmotes(buffer, task.originalRequest, [recentMessages isKindOfClass:[FMRecentMessages class]] ? recentMessages : nil);
}

// Something a held back response waits for: starts it, and calls the completion once it's in
typedef void (^FMHeldResponseLoad)(dispatch_block_t completion);

// Runs finish on the session's delegate queue once every load is in, or at the timeout with whatever is. Not by
// blocking: the session's other responses share that queue.
static void finishAfterLoads(NSArray<FMHeldResponseLoad> *loads, double timeout, NSOperationQueue *queue, dispatch_block_t finish) {
    NSDate *start = [NSDate date];
    // Whichever comes first
    __block BOOL finished = NO;
    NSObject *finishLock = [[NSObject alloc] init];
    void (^finishOnce)(BOOL) = ^(BOOL timedOut) {
        @synchronized(finishLock) {
            if(finished)
                return;
            finished = YES;
        }
        FMLog("Held back response waited %.1fs%s", -start.timeIntervalSinceNow, timedOut ? " (timed out)" : "");
        [queue addOperationWithBlock:finish];
    };
    dispatch_group_t waits = dispatch_group_create();
    for(FMHeldResponseLoad load in loads) {
        dispatch_group_enter(waits);
        load(^{
            dispatch_group_leave(waits);
        });
    }
    dispatch_queue_t finishQueue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    dispatch_group_notify(waits, finishQueue, ^{
        finishOnce(NO);
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)), finishQueue, ^{
        finishOnce(YES);
    });
}

// The load for a VOD chat response's emotes, or nil if it isn't one (or has no JSON to add them to) or they're in
static FMHeldResponseLoad videoEmotesLoad(NSURLSessionTask *task) {
    NSString *videoID = chatHistoryVideoID(task.originalRequest);
    NSString *channelID = videoID ? [channelIDsByVideoID objectForKey:videoID] : nil;
    if(!videoID || (channelID && [emoteManager hasEmotesForChannel:channelID])
       || ![NSJSONSerialization JSONObjectWithData:heldResponseBuffer(task) options:0 error:nil])
        return nil;
    FMLog("VOD chat for video %@ is waiting for its emotes", videoID);
    return ^(dispatch_block_t completion) {
        loadVideoEmotes(videoID, completion);
    };
}

// Apollo (native screens) and React Native's fetch (the React Native stream screen) both collect a task's data and
// only parse it on completion, so hold the chunks back and hand over the rewritten response right before that
%hook ApolloURLSessionClient

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data {
    if(!holdResponseData(dataTask, data))
        %orig;
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    FMChannelPointsNoteRequest(task.originalRequest, session, YES);

    // Logos' self isn't retained by blocks
    id<NSURLSessionDataDelegate> client = (id)self;
    dispatch_block_t finish = ^{
        NSData *data = finishHeldResponse(task, error);
        if(data.length)
            [client URLSession:session dataTask:(NSURLSessionDataTask *)task didReceiveData:data];
        %orig(session, task, error);
    };

    // Nothing adds emotes to native chat history or VOD chat later, so they wait for them
    NSMutableArray<FMHeldResponseLoad> *loads = [[NSMutableArray alloc] init];
    NSData *response = !error && session.delegateQueue ? heldResponseBuffer(task) : nil;
    if(response) {
        // From the response, as not every chat history request has the channel's ID
        NSMutableSet<NSString *> *channelIDs = [[NSMutableSet alloc] init];
        findChatHistoryChannels([NSJSONSerialization JSONObjectWithData:response options:0 error:nil], channelIDs);
        for(NSString *channelID in channelIDs) {
            if([emoteManager hasEmotesForChannel:channelID])
                continue;
            FMLog("Chat history for channel %@ is waiting for its emotes", channelID);
            [loads addObject:^(dispatch_block_t completion) {
                loadChannelEmotes(channelID, completion);
            }];
        }
        FMHeldResponseLoad videoEmotes = videoEmotesLoad(task);
        if(videoEmotes)
            [loads addObject:videoEmotes];
    }
    if(loads.count)
        finishAfterLoads(loads, FMHistoryEmoteTimeout, session.delegateQueue, finish);
    else
        finish();
}

%end

// TwitchKit's subclass, which Twitch uses. A tweak that hooks didReceiveData on it (TwitchAdBlock does) gets a copy of
// Apollo's method from before ours if it loads first, and skips our hook, so ours goes on the subclass too.
// The chunks that come back through here are already held back, so going through both hooks is fine.
%hook TKURLSessionClient

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data {
    if(!holdResponseData(dataTask, data))
        %orig;
}

%end

%hook RCTHTTPRequestHandler

// Recent messages are asked for as the chat history request goes out, so they're usually in by the time it's answered
- (NSURLSessionDataTask *)sendRequest:(NSURLRequest *)request withDelegate:(id)delegate {
    NSURLSessionDataTask *task = %orig;
    if(task && [request.URL.host isEqualToString:@"gql.twitch.tv"])
        recentMessagesForTask(task, request);
    return task;
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data {
    if(!holdResponseData(dataTask, data))
        %orig;
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    FMChannelPointsNoteRequest(task.originalRequest, session, NO);

    // Logos' self isn't retained by blocks; React Native can free its handler (reload) during the wait
    RCTHTTPRequestHandler *handler = self;
    dispatch_block_t finish = ^{
        NSData *data = finishHeldResponse(task, error);
        if(data.length)
            [handler URLSession:session dataTask:(NSURLSessionDataTask *)task didReceiveData:data];
        %orig(session, task, error);
    };

    // The emote picker only reads its sets when chat opens, so ChatEmoteSets waits for the channel's emotes, and chat
    // history waits for the channel's recent messages, but not for emotes: the chat rows add ones that load later.
    // Twitch's Apollo batches queries sent together (badges, locked emotes, sometimes chat history) into one request,
    // which all wait with it, so a batch only waits briefly for emotes.
    BOOL held = !error && heldResponseBuffer(task) && session.delegateQueue;
    NSString *emoteSetsChannel = held ? emoteSetsChannelID(task.originalRequest) : nil;
    if(emoteSetsChannel && [emoteManager hasEmotesForChannel:emoteSetsChannel])
        emoteSetsChannel = nil;
    FMRecentMessages *recentMessages = held ? recentMessagesForTask(task, task.originalRequest) : nil;
    if(recentMessages.done)
        recentMessages = nil;
    FMHeldResponseLoad videoEmotes = held ? videoEmotesLoad(task) : nil;
    NSMutableArray<FMHeldResponseLoad> *loads = [[NSMutableArray alloc] init];
    double timeout = 0;
    if(emoteSetsChannel || recentMessages) {
        BOOL batched = gqlOperations(task.originalRequest).count > 1;
        timeout = !recentMessages ? 0 : batched ? FMBatchedEmoteSetsTimeout : FMRecentMessagesTimeout;
        if(emoteSetsChannel) {
            timeout = MAX(timeout, batched ? FMBatchedEmoteSetsTimeout : FMHistoryEmoteTimeout);
            FMLog("Emote picker for channel %@ is waiting for its emotes (%.1fs max%s)", emoteSetsChannel, timeout, batched ? ", batched with other queries" : "");
        }
        if(recentMessages)
            FMLog("Chat history for %@ is waiting for its recent messages (%.1fs max)", recentMessages.channelLogin, timeout);
        if(emoteSetsChannel) {
            [loads addObject:^(dispatch_block_t completion) {
                loadChannelEmotes(emoteSetsChannel, completion);
            }];
        }
        if(recentMessages) {
            [loads addObject:^(dispatch_block_t completion) {
                [recentMessages whenDone:completion];
            }];
        }
    }
    if(videoEmotes) {
        timeout = MAX(timeout, FMHistoryEmoteTimeout);
        [loads addObject:videoEmotes];
    }
    if(loads.count)
        finishAfterLoads(loads, timeout, session.delegateQueue, finish);
    else
        finish();
}

%end

#pragma mark - React Native chat

// Most streams open a React Native screen whose chat is its own IRC client on a WebSocket, without KMPMobileChat
// (vertical streams still open the native one). Twitch's IRC messages carry their channel in room-id and say where
// their emotes are in the emotes tag (<id>:<from>-<to>,.../..., in code points, `to` inclusive), so ours are added to
// that tag. The JS builds the image URL from the ID.

// The positions the message's emotes tag already covers
static NSIndexSet *ircEmotePositions(NSString *emotes) {
    NSMutableIndexSet *positions = [[NSMutableIndexSet alloc] init];
    FMEnumerateIRCEmotes(emotes, ^(NSString *emoteID, NSUInteger from, NSUInteger to) {
        [positions addIndexesInRange:NSMakeRange(from, to - from + 1)];
    });
    return positions;
}

// Our emotes in the text as <id>:<from>-<to>,.../..., or nil if there are none
static NSString *ircEmotesForText(NSString *text, NSDictionary<NSString *, FMEmote *> *nameRegistry, NSIndexSet *taken, NSUInteger *emoteCount) {
    NSMutableArray<NSString *> *emoteIDs = [[NSMutableArray alloc] init];
    NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *ranges = [[NSMutableDictionary alloc] init];
    // Where the next piece starts in the text. The pieces leave out the space before a zero-width emote, so emotes
    // are looked up from there rather than counted.
    __block NSUInteger cursor = 0;
    splitTextAtEmotes(text, nameRegistry, NO, ^(NSString *piece) {
        cursor = MIN(text.length, cursor + piece.length);
    }, ^(NSString *name, NSString *emoteID) {
        NSRange range = [text rangeOfString:name options:NSLiteralSearch range:NSMakeRange(cursor, text.length - cursor)];
        if(range.location == NSNotFound)
            return;
        cursor = NSMaxRange(range);
        NSUInteger from = codePointCount([text substringToIndex:range.location]), length = codePointCount(name);
        if([taken intersectsIndexesInRange:NSMakeRange(from, length)])
            return;
        if(!ranges[emoteID]) {
            ranges[emoteID] = [[NSMutableArray alloc] init];
            [emoteIDs addObject:emoteID];
        }
        [ranges[emoteID] addObject:[NSString stringWithFormat:@"%lu-%lu", (unsigned long)from, (unsigned long)(from + length - 1)]];
        (*emoteCount)++;
    });

    NSMutableArray<NSString *> *emotes = [[NSMutableArray alloc] init];
    for(NSString *emoteID in emoteIDs)
        [emotes addObject:[NSString stringWithFormat:@"%@:%@", emoteID, [ranges[emoteID] componentsJoinedByString:@","]]];
    return emotes.count ? [emotes componentsJoinedByString:@"/"] : nil;
}

// "10 minutes", in the largest unit it's a whole number of
static NSString *durationText(long long seconds) {
    long long sizes[] = {86400, 3600, 60, 1};
    NSString *units[] = {@"day", @"hour", @"minute", @"second"};
    int i = 0;
    // Any number of seconds is a whole number of the last unit
    while(seconds % sizes[i])
        i++;
    return [NSString stringWithFormat:@"%lld %@%@", seconds / sizes[i], units[i], seconds / sizes[i] == 1 ? @"" : @"s"];
}

// Channels ("#name") where you're a moderator or the broadcaster, from your USERSTATE there. @synchronized
static NSMutableSet<NSString *> *moderatedChannels;

static void noteUserState(NSArray<NSString *> *tags, NSString *channel) {
    BOOL moderator = NO;
    for(NSString *tag in tags) {
        if([tag isEqualToString:@"mod=1"] || ([tag hasPrefix:@"badges="] && [[@"," stringByAppendingString:[tag substringFromIndex:7]] containsString:@",broadcaster/"]))
            moderator = YES;
    }
    @synchronized(moderatedChannels) {
        if(moderator)
            [moderatedChannels addObject:channel.lowercaseString];
        else
            [moderatedChannels removeObject:channel.lowercaseString];
    }
}

// Twitch shows viewers nothing when someone is timed out or banned, so a CLEARCHAT with a user gets a NOTICE after it,
// which the React Native chat draws as a system line ({type: 'notice'}, any msg-id it doesn't know). Moderators already
// get Twitch's own lines for it, so they don't get ours.
// "@ban-duration=600;room-id=…;target-user-id=…;tmi-sent-ts=… :tmi.twitch.tv CLEARCHAT #channel :login"
static NSString *timeoutNoticeLine(NSArray<NSString *> *tags, NSString *rest, NSArray<NSString *> *words, NSString *channelID) {
    NSRange textStart = [rest rangeOfString:@" :"];
    if(words.count < 3 || textStart.location == NSNotFound || ![NSUserDefaults.standardUserDefaults boolForKey:FMKeepDeletedMessagesKey])
        return nil;
    @synchronized(moderatedChannels) {
        if([moderatedChannels containsObject:words[2].lowercaseString])
            return nil;
    }
    NSString *login = [[rest substringFromIndex:NSMaxRange(textStart)] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if(!login.length)
        return nil;
    NSString *duration, *sentTs = @"";
    for(NSString *tag in tags) {
        if([tag hasPrefix:@"ban-duration="])
            duration = [tag substringFromIndex:13];
        else if([tag hasPrefix:@"tmi-sent-ts="])
            sentTs = [tag substringFromIndex:12];
    }
    NSString *text = duration.longLongValue > 0
        ? [NSString stringWithFormat:@"%@ has been timed out for %@.", login, durationText(duration.longLongValue)]
        : [NSString stringWithFormat:@"%@ has been banned.", login];
    FMLogFirst(3, "React Native chat: %@", text);
    return [NSString stringWithFormat:@"@msg-id=freemote_moderation;room-id=%@;tmi-sent-ts=%@ :tmi.twitch.tv NOTICE %@ :%@", channelID, sentTs, words[2], text];
}

// "@<tags> :<prefix> <command> <params> :<text>". Starts loading the channel's emotes from any line with a room-id
// (ROOMSTATE comes right after joining), and adds them to PRIVMSG and USERNOTICE lines.
static NSString *ircLineWithEmotes(NSString *line) {
    NSRange tagsEnd = [line rangeOfString:@" "];
    if(![line hasPrefix:@"@"] || tagsEnd.location == NSNotFound)
        return line;
    NSMutableArray<NSString *> *tags = [[[line substringWithRange:NSMakeRange(1, tagsEnd.location - 1)] componentsSeparatedByString:@";"] mutableCopy];
    NSString *rest = [line substringFromIndex:NSMaxRange(tagsEnd)];
    NSArray<NSString *> *words = [rest componentsSeparatedByString:@" "];
    NSString *command = words.count > 1 ? words[1] : nil;
    // Has no room-id
    if([command isEqualToString:@"USERSTATE"] && words.count > 2)
        noteUserState(tags, words[2]);

    NSString *channelID, *emotes = @"";
    NSUInteger emotesIndex = NSNotFound;
    for(NSUInteger i = 0; i < tags.count; i++) {
        if([tags[i] hasPrefix:@"room-id="]) {
            channelID = [tags[i] substringFromIndex:8];
        } else if([tags[i] hasPrefix:@"emotes="]) {
            emotes = [tags[i] substringFromIndex:7];
            emotesIndex = i;
        }
    }
    if(!FMIsChannelID(channelID))
        return line;
    if(![emoteManager hasEmotesForChannel:channelID]) {
        if([command isEqualToString:@"ROOMSTATE"])
            FMLog("React Native chat joined channel %@", channelID);
        loadChannelEmotes(channelID, nil);
    }
    if([command isEqualToString:@"ROOMSTATE"])
        FMChannelPointsCheckChannel(channelID);
    if([command isEqualToString:@"CLEARCHAT"]) {
        NSString *notice = timeoutNoticeLine(tags, rest, words, channelID);
        return notice ? [NSString stringWithFormat:@"%@\r\n%@", line, notice] : line;
    }
    if(![command isEqualToString:@"PRIVMSG"] && ![command isEqualToString:@"USERNOTICE"])
        return line;

    NSRange textStart = [rest rangeOfString:@" :"];
    if(textStart.location == NSNotFound)
        return line;
    NSString *text = [rest substringFromIndex:NSMaxRange(textStart)];
    text = FMIRCActionText(text);

    NSUInteger emoteCount = 0;
    NSString *ourEmotes = ircEmotesForText(text, [emoteManager emoteNameRegistryForChannel:channelID], ircEmotePositions(emotes), &emoteCount);
    if(!ourEmotes)
        return line;
    NSString *tag = [@"emotes=" stringByAppendingString:emotes.length ? [NSString stringWithFormat:@"%@/%@", emotes, ourEmotes] : ourEmotes];
    if(emotesIndex != NSNotFound)
        tags[emotesIndex] = tag;
    else
        [tags addObject:tag];
    FMLogFirst(5, "React Native chat: added %lu emotes to a %@ in channel %@", (unsigned long)emoteCount, command, channelID);
    return [NSString stringWithFormat:@"@%@ %@", [tags componentsJoinedByString:@";"], rest];
}

%hook RCTWebSocketModule

// One WebSocket message can hold several IRC lines
- (void)webSocket:(SRWebSocket *)webSocket didReceiveMessage:(id)message {
    NSURL *url = [webSocket respondsToSelector:@selector(url)] ? webSocket.url : nil;
    if([message isKindOfClass:[NSString class]] && [url.host isEqualToString:@"irc-ws.chat.twitch.tv"]) {
        NSMutableArray<NSString *> *lines = [[message componentsSeparatedByString:@"\r\n"] mutableCopy];
        for(NSUInteger i = 0; i < lines.count; i++)
            lines[i] = ircLineWithEmotes(lines[i]);
        message = [lines componentsJoinedByString:@"\r\n"];
    } else if([url.host isEqualToString:@"hermes.twitch.tv"]) {
        // Channel points bonuses
        FMChannelPointsHandleMessage(message);
    }
    %orig(webSocket, message);
}

%end

// Native Hermes (Twitch.HermesWebSocket) is a URLSessionWebSocketTask, whose messages come through here
%hook NSURLSessionWebSocketTask

- (void)receiveMessageWithCompletionHandler:(void (^)(NSURLSessionWebSocketMessage *message, NSError *error))completionHandler {
    if(!completionHandler || ![[self originalRequest].URL.host isEqualToString:@"hermes.twitch.tv"]) {
        %orig;
        return;
    }
    %orig(^(NSURLSessionWebSocketMessage *message, NSError *error) {
        if(message.type == NSURLSessionWebSocketMessageTypeString)
            FMChannelPointsHandleMessage(message.string);
        completionHandler(message, error);
    });
}

%end

// A message that comes in before its channel's emotes is drawn without them, so our JS patch takes each channel's
// emote names (name -> our emote ID) as they load, and its chat rows add the ones their message is missing. It
// registers a callable module for that; calling one that isn't registered is a fatal JS error, so nothing is sent
// until the patch logs that it's ready.
static __weak RCTInstance *reactInstance;
static atomic_bool reactNativeReadyForEmotes;
// Whether the patch was loaded with freemoteKeepDeletedMessages on: the setting applies after restarting Twitch
static atomic_bool reactNativeKeepsDeletedMessages;
// Whether the patch said it can't change chat rows, which is what dims deleted messages
static atomic_bool reactNativeChatRowsUnpatched;

// Only when the patch can be told which ones they are, and hasn't said it can't dim them: they'd look like any other
// message. It patches chat rows when their module is first used, which can be after the first history comes in, so
// this doesn't wait for it to say it has. (If Twitch changes the rows so much the patch never finds them, it says
// nothing, and deleted history messages aren't dimmed.)
static BOOL canKeepDeletedHistoryMessages(void) {
    return atomic_load(&reactNativeKeepsDeletedMessages) && atomic_load(&reactNativeReadyForEmotes) && !atomic_load(&reactNativeChatRowsUnpatched)
        && reactInstance != nil && [NSUserDefaults.standardUserDefaults boolForKey:FMKeepDeletedMessagesKey];
}

static void sendDeletedHistoryMessages(NSSet<NSString *> *messageIDs) {
    RCTInstance *instance = reactInstance;
    if(atomic_load(&reactNativeReadyForEmotes) && instance)
        [instance callFunctionOnJSModule:@"Freemote" method:@"setDeletedHistoryMessages" args:@[messageIDs.allObjects]];
}

// data is ChatHistory's data: {channel: {id, recentChatMessages}}. YES if it was sent.
static BOOL sendLateHistory(NSString *channelLogin, NSDictionary *data) {
    RCTInstance *instance = reactInstance;
    if(!atomic_load(&reactNativeReadyForEmotes) || !instance) {
        FMLog("Recent messages for %@ came in late, but React Native can't take them", channelLogin);
        return NO;
    }
    [instance callFunctionOnJSModule:@"Freemote" method:@"addHistory" args:@[channelLogin, data]];
    return YES;
}

static dispatch_queue_t reactNativeEmoteQueue; // serial, so a channel's last table sent is its newest
// Both only on reactNativeEmoteQueue
static NSMutableDictionary<NSString *, NSDictionary<NSString *, NSString *> *> *sentEmoteTables; // by channel, what the current JS runtime has
static NSMutableSet<NSString *> *waitingEmoteTables; // channels with a send coming up

// Each table sent redraws its channel's chat, and providers often finish together (slow ones all give up and use their
// saved emotes at the same time), so changes this close to the first one go out with it
#define FMEmoteTableDelay 0.1

#define FMReactNativeReadyMessage @"[Freemote] Ready for emote tables"

// Only on reactNativeEmoteQueue
static void sendEmoteTableNow(NSString *channelID) {
    RCTInstance *instance = reactInstance;
    NSDictionary<NSString *, FMEmote *> *nameRegistry = emoteManager.channelNameRegistries[channelID];
    if(!atomic_load(&reactNativeReadyForEmotes) || !instance || !nameRegistry)
        return;
    NSMutableDictionary<NSString *, NSString *> *names = [NSMutableDictionary dictionaryWithCapacity:nameRegistry.count];
    [nameRegistry enumerateKeysAndObjectsUsingBlock:^(NSString *name, FMEmote *emote, BOOL *stop) {
        names[name] = freemoteEmoteID(emote);
    }];
    if([names isEqual:sentEmoteTables[channelID]])
        return;
    sentEmoteTables[channelID] = names;
    [instance callFunctionOnJSModule:@"Freemote" method:@"setEmotes" args:@[channelID, names]];
    FMLogFirst(10, "Sent %lu emote names for channel %@ to React Native", (unsigned long)names.count, channelID);
}

static void sendEmoteTable(NSString *channelID) {
    dispatch_async(reactNativeEmoteQueue, ^{
        if([waitingEmoteTables containsObject:channelID])
            return;
        [waitingEmoteTables addObject:channelID];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(FMEmoteTableDelay * NSEC_PER_SEC)), reactNativeEmoteQueue, ^{
            [waitingEmoteTables removeObject:channelID];
            sendEmoteTableNow(channelID);
        });
    });
}

// React Native passes the JS's log lines to its log function. The patch logs at error level, since release builds drop
// anything lower, so its lines are taken out here and logged as ours instead of as React Native errors.
static void watchForReactNativeReady(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        RCTLogFunction (*getLogFunction)(void) = (RCTLogFunction (*)(void))dlsym(RTLD_DEFAULT, "RCTGetLogFunction");
        void (*setLogFunction)(RCTLogFunction) = (void (*)(RCTLogFunction))dlsym(RTLD_DEFAULT, "RCTSetLogFunction");
        if(!getLogFunction || !setLogFunction) {
            FMLog("No RCTSetLogFunction, React Native messages from before emotes load stay as text");
            return;
        }
        RCTLogFunction reactLogFunction = getLogFunction();
        setLogFunction(^(NSInteger level, NSInteger source, NSString *fileName, NSNumber *lineNumber, NSString *message) {
            NSRange prefix = [message isKindOfClass:[NSString class]] ? [message rangeOfString:@"[Freemote] "] : (NSRange){NSNotFound, 0};
            if(prefix.location == NSNotFound) {
                if(reactLogFunction)
                    reactLogFunction(level, source, fileName, lineNumber, message);
                return;
            }
            FMLog("%@", [message substringFromIndex:NSMaxRange(prefix)]);
            // The patch's lines for when it can't wrap chat rows, or has no view to dim them with
            for(NSString *failure in @[@"before ChatMessageRow", @"Couldn't patch React Native chat:", @"No React Native View"]) {
                if([message containsString:failure])
                    atomic_store(&reactNativeChatRowsUnpatched, true);
            }
            if(![message hasSuffix:FMReactNativeReadyMessage])
                return;
            atomic_store(&reactNativeReadyForEmotes, true);
            dispatch_async(reactNativeEmoteQueue, ^{
                // A new runtime has no tables. Cleared here and not when it starts loading, since a send to the old one
                // can still be running then.
                [sentEmoteTables removeAllObjects];
                for(NSString *channelID in emoteManager.channelNameRegistries)
                    sendEmoteTableNow(channelID);
            });
        });
    });
}

// The React Native screen draws each emote as a square in its JS, so a JS patch makes ours wide. A registered segment
// is evaluated on the JS thread's queue, and the bundle gets queued from here, so the patch runs before the bundle.
%hook RCTInstance

- (void)_loadScriptFromSource:(id)source {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"freemote-react-native.js"];
    NSError *error;
    BOOL keepDeletedMessages = [NSUserDefaults.standardUserDefaults boolForKey:FMKeepDeletedMessagesKey];
    if(![self respondsToSelector:@selector(registerSegmentWithId:path:)])
        FMLog("RCTInstance changed, React Native emotes stay square");
    else if(![[NSString stringWithFormat:@"globalThis.freemoteKeepDeletedMessages = %@;\n%@", keepDeletedMessages ? @"true" : @"false", FMReactNativePatchSource]
                writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:&error])
        FMLog("Couldn't write the React Native patch, emotes stay square: %@", error.localizedDescription);
    else {
        // A new runtime: wait for its patch to say it's ready
        atomic_store(&reactNativeReadyForEmotes, false);
        atomic_store(&reactNativeKeepsDeletedMessages, keepDeletedMessages);
        atomic_store(&reactNativeChatRowsUnpatched, false);
        if([self respondsToSelector:@selector(callFunctionOnJSModule:method:args:)]) {
            reactInstance = self;
            watchForReactNativeReady();
        } else {
            FMLog("RCTInstance changed, React Native messages from before emotes load stay as text");
        }
        [self registerSegmentWithId:@(FMReactNativeSegmentID) path:path];
        FMLog("Registered the React Native patch");
    }
    %orig;
}

%end

#pragma mark - Live chat

static NSString *chatMessageID(KMPMCChatMessageInfo *messageInfo) {
    NSString *messageID = messageInfo.id;
    return [messageID isKindOfClass:[NSString class]] && messageID.length ? messageID : nil;
}

static NSString *channelKey(NSString *channelName) {
    return [channelName isKindOfClass:[NSString class]] ? [channelName.lowercaseString stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"#"]] : nil;
}

// Logs each kind of chat event the first time it shows up: messages that arrive through an event type
// other than MessagesReceived aren't tagged with a channel
static void logChatEventType(id event, NSString *channelName) {
    static NSMutableSet<NSString *> *seenTypes;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        seenTypes = [[NSMutableSet alloc] init];
    });

    NSString *type = event ? NSStringFromClass([event class]) : @"nil";
    @synchronized(seenTypes) {
        if([seenTypes containsObject:type])
            return;
        [seenTypes addObject:type];
    }
    FMLog("First chat event %@ (chat %@)", type, channelName);
}

// For figuring out where an untagged message came from
static NSString *describeChatMessage(KMPMCChatMessageInfo *messageInfo, NSArray *tokens) {
    NSMutableString *text = [[NSMutableString alloc] init];
    for(id token in tokens) {
        if([token isKindOfClass:TextToken])
            [text appendString:((KMPMCMessageTokenTextToken *)token).text ?: @""];
        else
            [text appendFormat:@"[%@]", NSStringFromClass([token class])];
    }
    if(text.length > 80)
        [text replaceCharactersInRange:NSMakeRange(80, text.length - 80) withString:@"..."];

    NSString *type = [messageInfo respondsToSelector:@selector(messageType)] ? messageInfo.messageType : nil;
    BOOL sharedChat = [messageInfo respondsToSelector:@selector(sourceInfo)] && messageInfo.sourceInfo;
    NSDictionary *tags = messageInfo.messageTags;
    NSArray *tagNames = [tags isKindOfClass:[NSDictionary class]] ? tags.allKeys : nil;
    return [NSString stringWithFormat:@"id %@, type %@, shared chat %@, tags [%@], text \"%@\"",
            chatMessageID(messageInfo), type, sharedChat ? @"yes" : @"no", [tagNames componentsJoinedByString:@","], text];
}

// Your own message, before the server echoes it back with an ID: it only has the client-nonce tag it was sent with
static NSString *sentMessageChannelID(KMPMCChatMessageInfo *messageInfo) {
    NSDictionary *tags = messageInfo.messageTags;
    NSString *nonce = [tags isKindOfClass:[NSDictionary class]] ? tags[@"client-nonce"] : nil;
    if(![nonce isKindOfClass:[NSString class]])
        return nil;
    NSString *channelID = [channelIDsByNonce objectForKey:nonce];
    if(channelID)
        return channelID;
    // The app made up the nonce itself: it's most likely from the chat you last sent to
    @synchronized(channelIDsByName) {
        channelID = lastSentChannelID;
    }
    FMLogFirst(5, "Sent message's nonce %@ is unknown, using the last chat sent to (%@)", nonce, channelID);
    return channelID;
}

#pragma mark - Deleted messages (native chat)

// Native chat takes a message out when Kotlin hands Swift a MessageDeleted event, and all of a user's messages on a
// UserMessagesCleared one (a timeout or ban). Swift skips either when its ID is empty, so they're swapped for copies with
// an empty ID, and the messages stay, dimmed by the MessageStringView hook. Timeout and ban notices are other events.
// A /clear (MessagesCleared) empties chat and adds Twitch's "Chat was cleared by a moderator" in one go, so keeping chat
// means it's swapped for a MessageDeleted with an empty ID, which Swift does nothing with.
static Class MessageDeleted, UserMessagesCleared, MessagesCleared, MessageStringViewClass, MessageStringLayerClass;
static NSCache<NSString *, NSNumber *> *deletedMessageIDs;
// User ID -> channel ID ("" if unknown) -> when their messages were cleared there. @synchronized
static NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSDate *> *> *userClearDates;
static atomic_bool keptDeletedMessages; // whether anything is dimmed at all

#define FMDeletedMessageAlpha 0.45

static void dimIfDeleted(MessageStringView *view);

static void dimDeletedMessagesInView(UIView *view) {
    if([view isKindOfClass:MessageStringViewClass])
        dimIfDeleted((MessageStringView *)view);
    for(UIView *subview in view.subviews)
        dimDeletedMessagesInView(subview);
}

// Rows already on screen. A ban wave can bring hundreds of events at once, so only one walk is queued at a time.
static atomic_bool deletedMessagesRefreshQueued;

static void refreshDeletedMessages(void) {
    if(atomic_exchange(&deletedMessagesRefreshQueued, true))
        return;
    dispatch_async(dispatch_get_main_queue(), ^{
        atomic_store(&deletedMessagesRefreshQueued, false);
        for(UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if([scene isKindOfClass:[UIWindowScene class]])
                for(UIWindow *window in ((UIWindowScene *)scene).windows)
                    dimDeletedMessagesInView(window);
        }
    });
}

static id eventKeepingMessages(id event, NSString *channelName) {
    // Every chat event comes through here, so the setting is only read for these (isKindOfClass: of nil is NO)
    if(![event isKindOfClass:MessageDeleted] && ![event isKindOfClass:UserMessagesCleared] && ![event isKindOfClass:MessagesCleared])
        return event;
    if(![NSUserDefaults.standardUserDefaults boolForKey:FMKeepDeletedMessagesKey])
        return event;
    if([event isKindOfClass:MessageDeleted]) {
        KMPMCChannelEventChatChannelMessageDeleted *deleted = event;
        NSString *messageID = deleted.messageId;
        if(![messageID isKindOfClass:[NSString class]] || !messageID.length)
            return event;
        [deletedMessageIDs setObject:@YES forKey:messageID];
        atomic_store(&keptDeletedMessages, true);
        FMLogFirst(1, "Kept a deleted message in native chat");
        refreshDeletedMessages();
        return [[MessageDeleted alloc] initWithMessageId:@"" senderLoginName:deleted.senderLoginName deletedMessageContent:deleted.deletedMessageContent];
    }
    if([event isKindOfClass:UserMessagesCleared]) {
        NSString *userID = ((KMPMCChannelEventChatChannelUserMessagesCleared *)event).clearUserId;
        if(![userID isKindOfClass:[NSString class]] || !userID.length)
            return event;
        NSString *channelID, *name = channelKey(channelName);
        @synchronized(channelIDsByName) {
            channelID = name ? channelIDsByName[name] : nil;
        }
        @synchronized(userClearDates) {
            if(userClearDates.count > 5000)
                [userClearDates removeAllObjects];
            NSMutableDictionary<NSString *, NSDate *> *dates = userClearDates[userID];
            if(!dates)
                userClearDates[userID] = dates = [[NSMutableDictionary alloc] init];
            dates[channelID ?: @""] = [NSDate date];
        }
        atomic_store(&keptDeletedMessages, true);
        FMLogFirst(1, "Kept a timed out or banned user's messages in native chat");
        refreshDeletedMessages();
        return [[UserMessagesCleared alloc] initWithClearUserId:@""];
    }
    if([event isKindOfClass:MessagesCleared]) {
        FMLogFirst(1, "Kept native chat through a /clear");
        return [[MessageDeleted alloc] initWithMessageId:@"" senderLoginName:nil deletedMessageContent:nil];
    }
    return event;
}

// Whether TWChatMessage's fields are still spaced as their 31.9 and 32.0 types lay them out (Identity? 56 bytes, Date? 9
// padded to 16, MessageID? 17 padded to 24), so a later version that changed one isn't read as if it hadn't
static BOOL hasKnownChatMessageLayout(Class cls) {
    static dispatch_once_t once;
    static BOOL known;
    dispatch_once(&once, ^{
        Ivar identity = class_getInstanceVariable(cls, "senderIdentity"), badges = class_getInstanceVariable(cls, "badges");
        Ivar date = class_getInstanceVariable(cls, "date"), messageID = class_getInstanceVariable(cls, "messageID");
        Ivar color = class_getInstanceVariable(cls, "color");
        known = identity && badges && date && messageID && color && ivar_getOffset(badges) - ivar_getOffset(identity) == 56
            && ivar_getOffset(messageID) - ivar_getOffset(date) == 16 && ivar_getOffset(color) - ivar_getOffset(messageID) == 24;
        if(!known)
            FMLog("TWChatMessage changed, deleted native chat messages aren't dimmed");
    });
    return known;
}

// A native chat message's ID, its sender's user ID and when it was sent, each nil if it isn't known
static void chatMessageDetails(TWChatMessage *message, NSString **messageID, NSString **senderID, NSDate **date) {
    *messageID = *senderID = nil;
    *date = nil;
    if(!message)
        return;
    if([message respondsToSelector:@selector(messageID)] && [message respondsToSelector:@selector(senderId)] && [message respondsToSelector:@selector(date)]) {
        // 31.x
        id sender = message.senderId;
        *messageID = message.messageID;
        *senderID = sender ? [NSString stringWithFormat:@"%@", sender] : nil;
        *date = message.date;
        return;
    }

    // 32.0 dropped the ObjC getters, so the Swift values are read where they're stored (same types in 31.9 and 32.0)
    if(!hasKnownChatMessageLayout(object_getClass(message)))
        return;
    // messageID: MessageID? = live(String) or whisper(String), 17 bytes: the String, then the case (0, 1, else nil)
    const uint8_t *value = ivarAddress(message, "messageID");
    if(value && value[16] <= 1)
        *messageID = swiftString(value);
    else if(value)
        FMLogFirst(3, "Native chat message without an ID (tag %d)", value[16]);
    // senderIdentity: Identity? = {id: UInt32, name: String, rawDisplayName: String?, displayName: String}. Its nil is an
    // extra inhabitant in name's (or displayName's) object word, which is never that low for a real String.
    value = ivarAddress(message, "senderIdentity");
    if(value && *(const uint64_t *)(value + 16) >= FMLeastValidPointer && *(const uint64_t *)(value + 48) >= FMLeastValidPointer
       && *(const uint32_t *)value)
        *senderID = [NSString stringWithFormat:@"%u", *(const uint32_t *)value];
    // date: Date? = seconds since 2001 as a Double, then a tag byte that's 0 when there's a date
    value = ivarAddress(message, "date");
    if(value && !value[8] && isfinite(*(const double *)value) && *(const double *)value > 0)
        *date = [NSDate dateWithTimeIntervalSinceReferenceDate:*(const double *)value];
}

static BOOL isDeletedMessage(TWChatMessage *message) {
    NSString *messageID, *senderID;
    NSDate *sent;
    chatMessageDetails(message, &messageID, &senderID, &sent);
    if([messageID isKindOfClass:[NSString class]] && [deletedMessageIDs objectForKey:messageID])
        return YES;
    if(![senderID isKindOfClass:[NSString class]])
        return NO;
    // Only a timeout or ban in the message's own channel, when it's known (live messages)
    NSString *channelID = [messageID isKindOfClass:[NSString class]] ? [channelIDsByMessageID objectForKey:messageID] : nil;
    NSDate *cleared;
    @synchronized(userClearDates) {
        NSDictionary<NSString *, NSDate *> *dates = userClearDates[senderID];
        if(channelID)
            cleared = dates[channelID] ?: dates[@""];
        else
            for(NSDate *date in dates.allValues)
                cleared = !cleared || [date compare:cleared] == NSOrderedDescending ? date : cleared;
    }
    // Only what they sent before it (with a second for the server's clock), not after a timeout runs out
    return cleared && [sent isKindOfClass:[NSDate class]] && [sent timeIntervalSinceDate:cleared] <= 1;
}

static TWChatMessage *chatMessageInView(MessageStringView *view) {
    for(CALayer *layer in view.layer.sublayers) {
        if(![layer isKindOfClass:MessageStringLayerClass])
            continue;
        TWChatMessageString *messageString = swiftIvar(layer, "messageString");
        if([messageString respondsToSelector:@selector(chatMessage)])
            return messageString.chatMessage;
        // 32.0 dropped the getter. A plain MessageString has no chatMessage, so that's nil.
        return swiftIvar(messageString, "chatMessage");
    }
    return nil;
}

static void dimIfDeleted(MessageStringView *view) {
    BOOL deleted = atomic_load(&keptDeletedMessages) && isDeletedMessage(chatMessageInView(view));
    if(deleted) {
        if(!view.freemote_dimmed) {
            view.freemote_undimmedAlpha = view.alpha;
            view.freemote_dimmed = YES;
        }
        // Each time, in case Twitch set the view's alpha since
        view.alpha = FMDeletedMessageAlpha;
    } else if(view.freemote_dimmed) {
        view.freemote_dimmed = NO;
        view.alpha = view.freemote_undimmedAlpha;
    }
}

%group KMP

%hook KMPMCChatEvent

// Swift reads the event to get at its messages, so tag them with this event's channel on the way
- (id)event {
    id event = %orig;
    logChatEventType(event, self.channelName);
    event = eventKeepingMessages(event, self.channelName);
    if(![event isKindOfClass:MessagesReceived])
        return event;

    NSString *channelName = channelKey(self.channelName), *channelID;
    NSArray *joinedNames;
    @synchronized(channelIDsByName) {
        channelID = channelName ? channelIDsByName[channelName] : nil;
        joinedNames = channelID ? nil : channelIDsByName.allKeys;
    }
    if(!channelID) {
        FMLogFirst(5, "No channel ID for chat %@ (joined: %@)", channelName, [joinedNames componentsJoinedByString:@", "]);
        return event;
    }

    for(KMPMCChatLiveMessage *message in [event messageList]) {
        NSString *messageID = chatMessageID(message.messageInfo);
        if(messageID)
            [channelIDsByMessageID setObject:channelID forKey:messageID];
    }
    return event;
}

%end

%hook KMPMCChatMessageInfo

- (NSArray *)tokens {
    NSArray *tokens = %orig;

    // Several channels' chats can be joined at once (e.g. your own in the background), so use the message's channel
    NSString *messageID = chatMessageID(self);
    NSString *channelID = messageID ? [channelIDsByMessageID objectForKey:messageID] : nil;
    // Messages from other event types (e.g. resubs) aren't tagged, but carry the chat's ID in room-id
    if(!channelID) {
        NSDictionary *tags = self.messageTags;
        NSString *roomID = [tags isKindOfClass:[NSDictionary class]] ? tags[@"room-id"] : nil;
        if(FMIsChannelID(roomID))
            channelID = roomID;
    }
    if(!channelID)
        channelID = sentMessageChannelID(self);
    if(!channelID)
        FMLogFirst(10, "Message has no known channel, using global emotes: %@", describeChatMessage(self, tokens));

    return substituteEmoteNamesWithEmoteTokens(tokens, [emoteManager emoteNameRegistryForChannel:channelID]);
}

%end

%end

// Chat rows are reused, and a row lays its text out again when it gets a new message
%hook MessageStringView

%property (nonatomic, assign) BOOL freemote_dimmed;
%property (nonatomic, assign) CGFloat freemote_undimmedAlpha;

- (void)layoutSubviews {
    %orig;
    dimIfDeleted(self);
}

%end

// The IDs of the comments a ChatReplayTableViewController shows, in order, or nil if they can't be read. displayedComments
// is a Swift [VideoComment]: one reference to storage with the count at 16 and the elements from 32, rounded up to their
// alignment. The stride (72) and alignment mask (80) are in the type's value witness table, just before its metadata. A
// comment starts with its identifier, a struct of one String.
static NSOrderedSet<NSString *> *replayCommentIDs(id controller) {
    static const uint8_t *witnesses;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const uint8_t *const *(*metadata)(uintptr_t) = (const uint8_t *const *(*)(uintptr_t))dlsym(RTLD_DEFAULT, "$s9TwitchKit12VideoCommentVMa");
        if(metadata)
            witnesses = metadata(0)[-1];
        else
            FMLog("VideoComment changed, reloading VOD chat as Twitch does");
    });
    const uint8_t *field = ivarAddress(controller, "displayedComments");
    uint64_t reference = field ? *(const uint64_t *)field : 0;
    if(!witnesses || reference < FMLeastValidPointer || reference >> 62)
        return nil;
    const uint8_t *storage = (const uint8_t *)(uintptr_t)reference;
    NSUInteger count = *(const NSUInteger *)(storage + 16), stride = *(const NSUInteger *)(witnesses + 72), mask = witnesses[80];
    if(count > 10000) // Twitch keeps 250
        return nil;
    NSMutableOrderedSet<NSString *> *commentIDs = [NSMutableOrderedSet orderedSetWithCapacity:count];
    for(NSUInteger i = 0; i < count; i++) {
        NSString *commentID = swiftString(storage + ((32 + mask) & ~mask) + i * stride);
        if(!commentID.length)
            return nil;
        [commentIDs addObject:commentID];
    }
    return commentIDs.count == count ? commentIDs : nil;
}

// Whether every message in a layer tree is showing its text, laid out for the size it has now. Twitch hides a message's text
// while it lays it out in the background, and does so twice for a new row: first for the cell's initial height (cut off
// with "..."), then for its real one. lastLayout starts with the message, then the bounds it was laid out for.
static BOOL messagesAreShown(CALayer *layer) {
    if([layer isKindOfClass:MessageStringLayerClass]) {
        CALayer *textLayer = swiftIvar(layer, "textLayer");
        const uint8_t *layout = ivarAddress(layer, "lastLayout");
        if(!textLayer || !layout)
            return YES; // Twitch changed: don't wait
        CGRect bounds;
        memcpy(&bounds, layout + 8, sizeof(bounds));
        return !textLayer.hidden && CGSizeEqualToSize(bounds.size, layer.bounds.size);
    }
    for(CALayer *sublayer in layer.sublayers) {
        if(!messagesAreShown(sublayer))
            return NO;
    }
    return YES;
}

// Uncovers the table once its new rows show their text, or it's scrolled, moved or out of time
static void uncoverWhenShown(ThemeableTableView *table, CFTimeInterval start) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 60), dispatch_get_main_queue(), ^{
        UIView *cover = table.freemote_cover;
        CFTimeInterval waited = CACurrentMediaTime() - start;
        BOOL shown = YES;
        for(UITableViewCell *cell in table.visibleCells)
            shown = shown && messagesAreShown(cell.layer);
        if(!shown && waited < FMReplayCoverTimeout && table.window && cover.superview == table.superview &&
            CGRectEqualToRect(cover.frame, table.frame) && !table.tracking && !table.dragging && !table.decelerating) {
            uncoverWhenShown(table, start);
            return;
        }
        FMLogFirst(40, "VOD chat rows %s after %.0f ms", shown ? "shown" : "not shown yet", waited * 1000);
        table.alpha = 1;
        [cover removeFromSuperview];
        table.freemote_cover = nil;
    });
}

// Keeps a picture of the table as it is now over it until the rows about to be added show their text, so they don't appear
// blank first. Cells are see-through, so the table is transparent meanwhile (hitTest: below keeps it scrollable).
static void coverReplayTable(ThemeableTableView *table) {
    if(table.freemote_cover || table.alpha < 1 || !table.superview || table.tracking || table.dragging || table.decelerating)
        return;
    UIView *cover = [table snapshotViewAfterScreenUpdates:NO];
    if(!cover)
        return;
    cover.frame = table.frame;
    cover.userInteractionEnabled = NO;
    [table.superview insertSubview:cover aboveSubview:table];
    table.alpha = 0;
    table.freemote_cover = cover;
    uncoverWhenShown(table, CACurrentMediaTime());
}

// Adds and removes just the rows that changed. NO if the table needs a full reload: nothing was added (so whatever changed
// can affect every row), nothing was kept, or the table's rows aren't the ones in `shown`.
static BOOL updateReplayRows(ThemeableTableView *table, NSOrderedSet<NSString *> *shown, NSOrderedSet<NSString *> *commentIDs) {
    id<UITableViewDataSource> source = table.dataSource;
    if(!shown || !commentIDs || !table.window)
        return NO;
    NSMutableOrderedSet<NSString *> *kept = [shown mutableCopy], *keptNow = [commentIDs mutableCopy];
    [kept intersectOrderedSet:commentIDs];
    [keptNow intersectOrderedSet:shown];
    if(!kept.count || kept.count == commentIDs.count || ![kept isEqualToOrderedSet:keptNow])
        return NO;

    // One section has the comments. UIKit throws if any row count doesn't add up.
    NSInteger sections = [source numberOfSectionsInTableView:table], comments = NSNotFound;
    if(sections != table.numberOfSections)
        return NO;
    for(NSInteger section = 0; section < sections; section++) {
        NSUInteger before = [table numberOfRowsInSection:section], after = [source tableView:table numberOfRowsInSection:section];
        if(comments == NSNotFound && before == shown.count && after == commentIDs.count)
            comments = section;
        else if(before != after)
            return NO;
    }
    if(comments == NSNotFound)
        return NO;

    NSMutableArray<NSIndexPath *> *removed = [NSMutableArray array], *added = [NSMutableArray array];
    [shown enumerateObjectsUsingBlock:^(NSString *commentID, NSUInteger row, BOOL *stop) {
        if(![kept containsObject:commentID])
            [removed addObject:[NSIndexPath indexPathForRow:row inSection:comments]];
    }];
    [commentIDs enumerateObjectsUsingBlock:^(NSString *commentID, NSUInteger row, BOOL *stop) {
        if(![kept containsObject:commentID])
            [added addObject:[NSIndexPath indexPathForRow:row inSection:comments]];
    }];
    CFTimeInterval start = CACurrentMediaTime();
    __block CFTimeInterval covered;
    [UIView performWithoutAnimation:^{
        coverReplayTable(table);
        covered = CACurrentMediaTime();
        [table performBatchUpdates:^{
            [table deleteRowsAtIndexPaths:removed withRowAnimation:UITableViewRowAnimationNone];
            [table insertRowsAtIndexPaths:added withRowAnimation:UITableViewRowAnimationNone];
        } completion:nil];
    }];
    FMLogFirst(40, "VOD chat rows: added %lu, removed %lu, kept %lu (picture %.1f ms, update %.1f ms)", (unsigned long)added.count, (unsigned long)removed.count,
        (unsigned long)kept.count, (covered - start) * 1000, (CACurrentMediaTime() - covered) * 1000);
    return YES;
}

// Twitch reloads the whole VOD chat table whenever comments come in, about once a second. Every visible row then hides its
// text, throws away its emote layers and lays out again in the background, so all of chat blinks, longest with many GIFs.
%hook ThemeableTableView

%property (nonatomic, strong) NSOrderedSet *freemote_commentIDs;
%property (nonatomic, strong) NSNumber *freemote_reloading;
%property (nonatomic, strong) UIView *freemote_cover;

- (void)reloadData {
    ThemeableTableView *table = self;
    Class replay = objc_getClass("_TtC6Twitch29ChatReplayTableViewController");
    if(!replay || ![table.dataSource isKindOfClass:replay]) {
        %orig;
        return;
    }
    NSOrderedSet *shown = [self freemote_commentIDs], *commentIDs = replayCommentIDs(table.dataSource);
    // Set first: if UIKit reloads the table during the update, nothing is new and it's a full reload
    [self setFreemote_commentIDs:commentIDs];
    // Until a full reload is laid out, the rows on screen aren't the ones in `shown`
    if([[self freemote_reloading] boolValue] || !updateReplayRows(table, shown, commentIDs)) {
        [self setFreemote_reloading:@YES];
        FMLogFirst(10, "VOD chat reloaded: %lu comments, then %lu", (unsigned long)shown.count, (unsigned long)commentIDs.count);
        %orig;
    }
}

- (void)layoutSubviews {
    %orig;
    if([[self freemote_reloading] boolValue])
        [self setFreemote_reloading:@NO];
}

// While covered, the rows have already moved under the picture, so a tap on a row's menu button could open the menu (jump,
// block, report) of someone else's comment. Scrolling still works, though UIKit skips transparent views.
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if([self freemote_cover])
        return [self pointInside:point withEvent:event] ? self : nil;
    return %orig;
}

%end

static void joinedChannel(id channelID);

%group KMPConnectionManager

%hook ChatConnectionManager

- (id)joinChannelName:(NSString *)channelName channelId:(NSString *)channelID {
    NSString *key = channelKey(channelName);
    if(key && FMIsChannelID(channelID)) {
        @synchronized(channelIDsByName) {
            channelIDsByName[key] = channelID;
        }
        FMLog("Joining chat %@ (%@)", key, channelID);
    } else if(key.length) {
        // The ID is optional in Kotlin (join(String, String?)), and without it the channel repositories aren't asked
        // either, so look it up by name
        FMLog("Joining chat %@ without a channel ID", key);
        [emoteManager.httpClient channelIDForLogin:key completion:^(NSString *lookedUpID) {
            if(!FMIsChannelID(lookedUpID))
                return;
            @synchronized(channelIDsByName) {
                channelIDsByName[key] = lookedUpID;
            }
            joinedChannel(lookedUpID);
        }];
    }
    return %orig;
}

%end

%end

%group KMPSend

%hook ChatConnectionManager

- (id)sendMessageChannelName:(NSString *)channelName message:(NSString *)message reply:(id)reply clientNonce:(NSString *)clientNonce {
    NSString *key = channelKey(channelName), *channelID;
    @synchronized(channelIDsByName) {
        channelID = key ? channelIDsByName[key] : nil;
        if(channelID)
            lastSentChannelID = channelID;
    }
    if(channelID && [clientNonce isKindOfClass:[NSString class]])
        [channelIDsByNonce setObject:channelID forKey:clientNonce];
    FMLogFirst(5, "Sending a message to chat %@ (%@, nonce %@)", key, channelID, clientNonce);
    return %orig;
}

%end

%end

%group KMPFactory

%hook KMPMCChatConnectionManagerFactory

// The connection manager is a Kotlin class without an ObjC name, so hook whatever class the factory returns
- (id)iosCreateSocketFactory:(id)socketFactory logger:(id)logger userEmoteSetsRepository:(id)userEmoteSetsRepository bitsConfigRepository:(id)bitsConfigRepository chatModeratorActionsRepository:(id)chatModeratorActionsRepository messageBatchingConfig:(id)messageBatchingConfig channelSettingsRepository:(id)channelSettingsRepository eventLogger:(id)eventLogger experimentHelper:(id)experimentHelper sendChatMessageApi:(id)sendChatMessageApi pageLoadTimeProvider:(id)pageLoadTimeProvider {
    id manager = %orig;

    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class managerClass = object_getClass(manager);
        if(class_getInstanceMethod(managerClass, @selector(joinChannelName:channelId:))) {
            %init(KMPConnectionManager, ChatConnectionManager = managerClass);
            FMLog("Hooked chat joins");
        } else {
            FMLog("KMPMobileChat API changed, not hooking chat joins");
        }
        if(class_getInstanceMethod(managerClass, @selector(sendMessageChannelName:message:reply:clientNonce:))) {
            %init(KMPSend, ChatConnectionManager = managerClass);
            FMLog("Hooked sent messages");
        } else {
            FMLog("KMPMobileChat API changed, not hooking sent messages");
        }
    });
    return manager;
}

%end

%end

// Kotlin/Native adds a class's ObjC methods in its +initialize, and the factory is used before any channel
// is joined, so it's hooked right then. Don't look its methods up any earlier: the method resolver runs
// +initialize, i.e. this hook, from inside the lookup.
%hook KMPMCBase

+ (void)initialize {
    %orig;
    if(self != objc_getClass("KMPMCChatConnectionManagerFactory"))
        return;
    if(class_getInstanceMethod(self, @selector(iosCreateSocketFactory:logger:userEmoteSetsRepository:bitsConfigRepository:chatModeratorActionsRepository:messageBatchingConfig:channelSettingsRepository:eventLogger:experimentHelper:sendChatMessageApi:pageLoadTimeProvider:))) {
        %init(KMPFactory);
    } else {
        FMLog("KMPMobileChat API changed, not hooking chat joins");
    }
}

%end

// The other classes are touched here instead. Called from the chat join hooks, i.e. after the Kotlin runtime is up.
static void hookKMPIfNeeded(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class messageInfo = objc_getClass("KMPMCChatMessageInfo");
        Class chatEvent = objc_getClass("KMPMCChatEvent");
        Class liveMessage = objc_getClass("KMPMCChatLiveMessage");
        TextToken = objc_getClass("KMPMCMessageTokenTextToken");
        EmoteToken = objc_getClass("KMPMCMessageTokenEmoteToken");
        MessagesReceived = objc_getClass("KMPMCChannelEventChatChannelMessagesReceived");
        Class messageDeleted = objc_getClass("KMPMCChannelEventChatChannelMessageDeleted");
        Class userMessagesCleared = objc_getClass("KMPMCChannelEventChatChannelUserMessagesCleared");
        [messageDeleted class];
        [userMessagesCleared class];
        if(class_getInstanceMethod(messageDeleted, @selector(messageId))
           && class_getInstanceMethod(messageDeleted, @selector(senderLoginName))
           && class_getInstanceMethod(messageDeleted, @selector(deletedMessageContent))
           && class_getInstanceMethod(messageDeleted, @selector(initWithMessageId:senderLoginName:deletedMessageContent:))
           && class_getInstanceMethod(userMessagesCleared, @selector(clearUserId))
           && class_getInstanceMethod(userMessagesCleared, @selector(initWithClearUserId:))) {
            MessageDeleted = messageDeleted;
            UserMessagesCleared = userMessagesCleared;
            MessagesCleared = objc_getClass("KMPMCChannelEventChatChannelMessagesCleared");
            [MessagesCleared class];
        } else {
            FMLog("KMPMobileChat deleted message events changed, native chat removes deleted messages");
        }
        [messageInfo class];
        [chatEvent class];
        [liveMessage class];
        [TextToken class];
        [EmoteToken class];
        [MessagesReceived class];

        if(class_getInstanceMethod(messageInfo, @selector(tokens))
           && class_getInstanceMethod(messageInfo, @selector(id))
           && class_getInstanceMethod(chatEvent, @selector(event))
           && class_getInstanceMethod(chatEvent, @selector(channelName))
           && class_getInstanceMethod(liveMessage, @selector(messageInfo))
           && class_getInstanceMethod(MessagesReceived, @selector(messageList))
           && class_getInstanceMethod(TextToken, @selector(initWithText:flags:))
           && class_getInstanceMethod(EmoteToken, @selector(initWithText:id:))) {
            %init(KMP);
            FMLog("Hooked chat messages");
        } else {
            FMLog("KMPMobileChat API changed, not hooking chat messages");
        }
    });
}

static void joinedChannel(id channelID) {
    hookKMPIfNeeded();

    NSString *channel = [NSString stringWithFormat:@"%@", channelID];
    FMLog("Joined channel %@", channel);
    if(FMIsChannelID(channel)) {
        loadChannelEmotes(channel, nil);
        FMChannelPointsCheckChannel(channel);
    }
}

// KMPMobileChat calls into these Swift repositories (through ObjC) when it joins a channel's chat
%hook ChannelSettingsRepository

- (id)observeChannelSettingsChannelId:(id)channelID {
    joinedChannel(channelID);
    return %orig;
}

%end

%hook BitsConfigRepository

- (id)observeBitsConfigForChannelChannelId:(id)channelID {
    joinedChannel(channelID);
    return %orig;
}

%end

#pragma mark - Emote sizes

// Chat lays out an emote as a text attachment, then draws its image from the left edge of the attachment's space.
// Twitch sizes both by Twitch emote ID, which makes ours 28pt squares, so ours get their own width here: the
// attachment's bounds are the space it takes in the line, and MessageString's sizeOfImageAttachment(at:) is the size
// of the image drawn there.

// An empty glyph rect doesn't get its image drawn, so an emote always takes up a little space
#define FMMinimumEmoteAdvance 0.01

// Set once the image sizes are replaced: widening the attachments without them would draw images over the text
static Class MessageStringLayoutManager;

static FMEmote *emoteForToken(TWMessageEmoteToken *token) {
    NSString *emoteID = emoteIDFromFreemoteID([token respondsToSelector:@selector(emoteId)] ? token.emoteId : nil);
    return emoteID ? emoteManager.emoteRegistry[emoteID] : nil;
}

static NSDictionary<NSNumber *, TWMessageEmoteToken *> *emoteTokens(TWMessageString *messageString) {
    NSDictionary *tokens;
    if([messageString respondsToSelector:@selector(emoteLocationsMap)]) {
        tokens = messageString.emoteLocationsMap;
    } else {
        // 32.0 dropped the getter: read the [Int: TWMessageEmoteToken] itself
        const uint8_t *value = ivarAddress(messageString, "emoteLocationsMap");
        tokens = value ? swiftIntKeyedDictionary(value) : nil;
    }
    return [tokens isKindOfClass:[NSDictionary class]] ? tokens : nil;
}

// Our emotes keep Twitch's height, with their own width
static CGSize emoteImageSize(FMEmote *emote, CGSize size) {
    if(emote.aspectRatio > 0)
        size.width = MAX(1, floor(size.height * emote.aspectRatio));
    return size;
}

// Swift calls sizeOfImageAttachment(at:) through the class's vtable rather than the ObjC method, so the vtable entry is
// replaced. A Swift method gets self in x20, which clang calls swift_context.
typedef __attribute__((swiftcall)) CGSize (*FMImageSizeFunction)(NSInteger index, __attribute__((swift_context)) void *messageString);
static FMImageSizeFunction originalMessageStringImageSize, originalChatMessageStringImageSize;

static CGSize messageStringImageSize(void *messageString, NSInteger index, CGSize size) {
    FMEmote *emote = emoteForToken(emoteTokens((__bridge TWMessageString *)messageString)[@(index)]);
    return emote ? emoteImageSize(emote, size) : size;
}

__attribute__((swiftcall)) static CGSize newMessageStringImageSize(NSInteger index, __attribute__((swift_context)) void *messageString) {
    return messageStringImageSize(messageString, index, originalMessageStringImageSize(index, messageString));
}

__attribute__((swiftcall)) static CGSize newChatMessageStringImageSize(NSInteger index, __attribute__((swift_context)) void *messageString) {
    return messageStringImageSize(messageString, index, originalChatMessageStringImageSize(index, messageString));
}

// The vtable entry for the Swift method behind an ObjC method: the ObjC method is a thunk that calls it directly, so
// it's whichever of the thunk's calls is also in the vtable
static void **swiftMethodEntry(Class cls, SEL selector) {
    Method method = cls ? class_getInstanceMethod(cls, selector) : NULL;
    uint8_t *metadata = (uint8_t *)(__bridge void *)cls;
    // Swift class metadata: ObjC class data at 32 (bit 1 set for Swift), class size and address point at 56 and 60,
    // then the class's members (field offsets and the vtable) from 80
    if(!method || !(*(uintptr_t *)(metadata + 32) & 2))
        return NULL;
    uint32_t classSize = *(uint32_t *)(metadata + 56), addressPoint = *(uint32_t *)(metadata + 60);
    void **members = (void **)(metadata + 80);
    NSUInteger memberCount = classSize > addressPoint + 80 ? (classSize - addressPoint - 80) / sizeof(void *) : 0;

    const uint32_t *code = (const uint32_t *)method_getImplementation(method);
    for(int i = 0; i < 16 && code[i] != 0xD65F03C0; i++) { // up to ret
        if((code[i] & 0xFC000000) != 0x94000000) // bl
            continue;
        const uint32_t *target = code + i + ((int32_t)(code[i] << 6) >> 6);
        for(NSUInteger j = 0; j < memberCount; j++) {
            if(members[j] == target)
                return &members[j];
        }
    }
    return NULL;
}

static BOOL replaceSwiftMethod(void **entry, void *replacement, void **original) {
    // Class metadata is writable data already; this only makes sure
    if(vm_protect(mach_task_self(), (vm_address_t)entry & ~(vm_address_t)vm_page_mask, vm_page_size, NO, VM_PROT_READ | VM_PROT_WRITE) != KERN_SUCCESS)
        return NO;
    *original = *entry;
    *entry = replacement;
    return YES;
}

// Parts of a Swift class descriptor (swift/ABI/Metadata.h). A relative pointer is an offset from its own address; an
// indirectable one with bit 0 set points to a pointer to the target.
typedef struct {
    uint32_t flags;
    int32_t impl;
} FMSwiftMethodDescriptor;

typedef struct {
    int32_t cls, method, impl;
} FMSwiftMethodOverride;

static const void *relativeTarget(const int32_t *field, BOOL indirectable) {
    int32_t offset = *field;
    if(!offset)
        return NULL;
    const uint8_t *target = (const uint8_t *)field + (indirectable ? (offset & ~1) : offset);
    return indirectable && (offset & 1) ? *(const void *const *)target : target;
}

// A Swift class's vtable ({offset in words, entry count}, then that many method descriptors) and override table ({count},
// then that many overrides), each NULL if it has none. NO if it isn't a non-generic Swift class.
static BOOL swiftClassTables(Class cls, const uint32_t **vtable, const uint32_t **overrides) {
    const uint8_t *metadata = (const uint8_t *)(__bridge void *)cls;
    if(!cls || !(*(const uintptr_t *)(metadata + 32) & 2))
        return NO;
    const uint8_t *descriptor = *(const uint8_t *const *)(metadata + 64);
    if(!descriptor)
        return NO;
    uint32_t flags = *(const uint32_t *)descriptor, classFlags = flags >> 16;
    // A class (kind 16) that isn't generic
    if((flags & 0x1F) != 16 || (flags & 0x80))
        return NO;
    // After the 44 bytes every class descriptor has: a resilient superclass, then how its metadata is initialized
    const uint8_t *tables = descriptor + 44 + (classFlags & 0x2000 ? 4 : 0) + ((classFlags & 3) == 1 ? 12 : (classFlags & 3) == 2 ? 4 : 0);
    *vtable = classFlags & 0x8000 ? (const uint32_t *)tables : NULL;
    if(*vtable)
        tables += 8 + (*vtable)[1] * sizeof(FMSwiftMethodDescriptor);
    *overrides = classFlags & 0x4000 ? (const uint32_t *)tables : NULL;
    return YES;
}

// 32.0 dropped the ObjC method, so there's no thunk to follow. sizeOfImageAttachment(at:) is entry 23 of MessageString's
// 39-entry vtable from word 21 (0x160 in the metadata), an instance method that ChatMessageString overrides, in both 31.9
// and 32.0. All of that is checked, so a vtable that changed leaves the sizes alone rather than replacing another method.
// So is fontAtCharacterIndex:, whose thunk 32.0 kept, still calling entry 28: methods moved around entry 23 would move it.
#define FMMessageStringVTableOffset 21
#define FMMessageStringVTableSize 39
#define FMImageSizeVTableIndex 23
#define FMFontVTableIndex 28

static BOOL imageSizeVTableEntries(Class messageString, Class chatMessageString, void ***entry, void ***chatEntry) {
    const uint32_t *vtable, *overrides, *chatVTable, *chatOverrides;
    if(!messageString || !chatMessageString || class_getSuperclass(chatMessageString) != messageString
       || !swiftClassTables(messageString, &vtable, &overrides) || !swiftClassTables(chatMessageString, &chatVTable, &chatOverrides)
       || !vtable || vtable[0] != FMMessageStringVTableOffset || vtable[1] != FMMessageStringVTableSize || !chatOverrides
       || chatOverrides[0] > 64 || swiftMethodEntry(messageString, @selector(fontAtCharacterIndex:))
          != (void **)((uint8_t *)(__bridge void *)messageString + (FMMessageStringVTableOffset + FMFontVTableIndex) * sizeof(void *)))
        return NO;
    size_t slot = (FMMessageStringVTableOffset + FMImageSizeVTableIndex) * sizeof(void *);
    // Class size and address point: the slot has to be in both classes' metadata
    Class classes[] = {messageString, chatMessageString};
    for(size_t i = 0; i < 2; i++) {
        const uint8_t *metadata = (const uint8_t *)(__bridge void *)classes[i];
        if(slot + sizeof(void *) > *(const uint32_t *)(metadata + 56) - *(const uint32_t *)(metadata + 60))
            return NO;
    }
    const FMSwiftMethodDescriptor *method = (const FMSwiftMethodDescriptor *)(vtable + 2) + FMImageSizeVTableIndex;
    void **messageStringEntry = (void **)((uint8_t *)(__bridge void *)messageString + slot);
    void **chatMessageStringEntry = (void **)((uint8_t *)(__bridge void *)chatMessageString + slot);
    // An instance method, not an accessor, that's still the original
    if(method->flags != 0x10 || *messageStringEntry != relativeTarget(&method->impl, NO))
        return NO;
    const FMSwiftMethodOverride *chatOverride = (const FMSwiftMethodOverride *)(chatOverrides + 1);
    for(uint32_t i = 0; i < chatOverrides[0]; i++) {
        if(relativeTarget(&chatOverride[i].method, YES) == method && *chatMessageStringEntry == relativeTarget(&chatOverride[i].impl, NO)) {
            *entry = messageStringEntry;
            *chatEntry = chatMessageStringEntry;
            return YES;
        }
    }
    return NO;
}

static void hookEmoteSizes(void) {
    SEL selector = @selector(sizeOfImageAttachmentAtCharacterIndex:);
    Class messageString = objc_getClass("_TtC6Twitch13MessageString"), chatMessageString = objc_getClass("_TtC6Twitch17ChatMessageString");
    void **entry = swiftMethodEntry(messageString, selector);
    void **chatEntry = swiftMethodEntry(chatMessageString, selector);
    BOOL fromVTable = NO;
    if(!entry && !chatEntry)
        fromVTable = imageSizeVTableEntries(messageString, chatMessageString, &entry, &chatEntry);
    // Both or neither, so a message's attachments and images always agree
    if(entry && chatEntry && replaceSwiftMethod(entry, (void *)newMessageStringImageSize, (void **)&originalMessageStringImageSize)
       && replaceSwiftMethod(chatEntry, (void *)newChatMessageStringImageSize, (void **)&originalChatMessageStringImageSize)) {
        MessageStringLayoutManager = objc_getClass("_TtC6Twitch26MessageStringLayoutManager");
        FMLog("Hooked emote sizes%s", fromVTable ? " (from the vtable)" : "");
    } else {
        FMLog("MessageString changed, emotes stay square (%d, %d)", entry != NULL, chatEntry != NULL);
    }
}

// The width an emote takes in the line. A zero-width emote is drawn over the emote before it: the emotes in such a
// stack start in the same place and take up as much space as the widest one. Each one after the first is centered
// as far as it can be, since an image can't start further left than the one before it.
static CGFloat emoteAdvance(NSDictionary<NSNumber *, TWMessageEmoteToken *> *tokens, NSTextStorage *textStorage, NSUInteger index, CGSize size) {
    BOOL (^isOverlay)(NSUInteger) = ^BOOL(NSUInteger i) {
        return i > 0 && i < textStorage.length && tokens[@(i - 1)] && emoteForToken(tokens[@(i)]).isZeroWidth;
    };
    CGFloat (^width)(NSUInteger) = ^CGFloat(NSUInteger i) {
        if(i == index)
            return emoteImageSize(emoteForToken(tokens[@(i)]), size).width;
        NSTextAttachment *attachment = [textStorage attribute:NSAttachmentAttributeName atIndex:i effectiveRange:NULL];
        return [attachment isKindOfClass:[NSTextAttachment class]] ? emoteImageSize(emoteForToken(tokens[@(i)]), attachment.bounds.size).width : 0;
    };

    NSUInteger first = index, last = index;
    while(isOverlay(first))
        first--;
    while(isOverlay(last + 1))
        last++;
    if(first == last)
        return width(index);

    CGFloat stackWidth = 0;
    for(NSUInteger i = first; i <= last; i++)
        stackWidth = MAX(stackWidth, width(i));
    // Where this emote's image and the next one's start, from the left of the stack
    CGFloat start = 0, nextStart = stackWidth;
    for(NSUInteger i = first + 1; i <= last; i++) {
        CGFloat centered = MAX(start, (stackWidth - width(i)) / 2);
        if(i > index) {
            nextStart = centered;
            break;
        }
        start = centered;
    }
    FMLogFirst(5, "Emote at %lu is stacked with %lu others, %.1fpt wide", (unsigned long)index, (unsigned long)(last - first), stackWidth);
    return MAX(FMMinimumEmoteAdvance, nextStart - start);
}

%hook NSTextAttachment

- (CGRect)attachmentBoundsForTextContainer:(NSTextContainer *)textContainer proposedLineFragment:(CGRect)lineFragment glyphPosition:(CGPoint)position characterIndex:(NSUInteger)characterIndex {
    CGRect bounds = %orig;
    NSLayoutManager *layoutManager = textContainer.layoutManager;
    if(!MessageStringLayoutManager || ![layoutManager isKindOfClass:MessageStringLayoutManager])
        return bounds;
    NSDictionary<NSNumber *, TWMessageEmoteToken *> *tokens = emoteTokens(swiftIvar(layoutManager, "messageString"));
    if(tokens[@(characterIndex)]) {
        bounds.size.width = emoteAdvance(tokens, layoutManager.textStorage, characterIndex, bounds.size);
        FMLogFirst(5, "Emote at %lu takes %.1fpt", (unsigned long)characterIndex, bounds.size.width);
    }
    return bounds;
}

%end

#pragma mark - Emote images

%hook NSURLRequest

- (instancetype)initWithURL:(NSURL *)url cachePolicy:(NSURLRequestCachePolicy)cachePolicy timeoutInterval:(NSTimeInterval)timeoutInterval {
    return %orig(rewriteEmoteURL(url), cachePolicy, timeoutInterval);
}

%end

%hook NSMutableURLRequest

- (void)setURL:(NSURL *)url {
    %orig(rewriteEmoteURL(url));
}

%end

%ctor {
    FMRegisterDefaults();
    FMInstallSharedAnimations();
    FMLog("--- launch: Freemote %s, Twitch %@, %@", FREEMOTE_VERSION, NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"], NSProcessInfo.processInfo.operatingSystemVersionString);
    emoteManager = [[FMEmoteManager alloc] init];
    hookEmoteSizes();
    videoLookups = [[NSMutableDictionary alloc] init];
    reactNativeEmoteQueue = dispatch_queue_create("com.gilesgc.freemote.react-native-emotes", DISPATCH_QUEUE_SERIAL);
    sentEmoteTables = [[NSMutableDictionary alloc] init];
    waitingEmoteTables = [[NSMutableSet alloc] init];
    emoteManager.channelEmotesChanged = ^(NSString *channelID) {
        sendEmoteTable(channelID);
    };
    chatHistoryOperations = [NSSet setWithArray:@[@"ChatHistory", @"TheaterPortalPreload", @"VideoCommentsByContentOffset", @"VideoCommentsByCursor"]];
    channelIDsByName = [[NSMutableDictionary alloc] init];
    channelIDsByMessageID = [[NSCache alloc] init];
    channelIDsByMessageID.countLimit = 5000;
    channelIDsByVideoID = [[NSCache alloc] init];
    channelIDsByNonce = [[NSCache alloc] init];
    channelIDsByNonce.countLimit = 100;
    deletedMessageIDs = [[NSCache alloc] init];
    deletedMessageIDs.countLimit = 5000;
    userClearDates = [[NSMutableDictionary alloc] init];
    moderatedChannels = [[NSMutableSet alloc] init];
    MessageStringViewClass = objc_getClass("_TtC6Twitch17MessageStringView");
    MessageStringLayerClass = objc_getClass("_TtC6Twitch18MessageStringLayer");
    %init(MessageStringView = MessageStringViewClass, ThemeableTableView = objc_getClass("_TtC12TwitchCoreUI18ThemeableTableView"), ChannelSettingsRepository = objc_getClass("_TtCC6Twitch17TwitchChatManager25ChannelSettingsRepository"), BitsConfigRepository = objc_getClass("_TtCC6Twitch17TwitchChatManager20BitsConfigRepository"), ApolloURLSessionClient = objc_getClass("_TtC6Apollo16URLSessionClient"), TKURLSessionClient = objc_getClass("_TtC9TwitchKit18TKURLSessionClient"), EmoteCardTitleView = objc_getClass("_TtC6Twitch18EmoteCardTitleView"), AccountMenuViewController = objc_getClass("_TtC6Twitch25AccountMenuViewController"), NSURLSessionWebSocketTask = objc_getClass("__NSURLSessionWebSocketTask") ?: [NSURLSessionWebSocketTask class]);
}
