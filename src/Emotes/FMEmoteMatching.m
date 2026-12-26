#import "FMEmoteMatching.h"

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

BOOL FMSplitTextAtEmotes(NSString *text, NSDictionary<NSString *, FMEmote *> *nameRegistry, BOOL afterEmote,
    void (^onText)(NSString *piece, NSUInteger location), void (^onEmote)(NSString *name, NSUInteger location, FMEmote *emote)) {
    BOOL foundEmote = NO;
    NSUInteger textStart = 0, wordStart = 0; // textStart: where the text not handed to a block yet starts
    // Split at every space, even one a combining mark like U+034F follows: componentsSeparatedByString: doesn't, since
    // it compares composed sequences, so "LOL \u034f" would stay one word
    for(NSUInteger i = 0; i <= text.length; i++) {
        if(i < text.length && [text characterAtIndex:i] != ' ')
            continue;
        NSString *name = [text substringWithRange:NSMakeRange(wordStart, i - wordStart)];
        NSUInteger nameStart = wordStart;
        wordStart = i + 1;
        FMEmote *emote = nameRegistry[name];
        if(!emote) {
            // Invisible characters around the name stay as text
            NSRange visible = visibleRange(name);
            if(visible.length == 0 || visible.length == name.length)
                continue;
            name = [name substringWithRange:visible];
            nameStart += visible.location;
            emote = nameRegistry[name];
            if(!emote)
                continue;
        }

        NSString *piece = [text substringWithRange:NSMakeRange(textStart, nameStart - textStart)];
        // A zero-width emote goes right after the emote it's drawn over, without the space between them
        BOOL joinsEmote = emote.isZeroWidth && (foundEmote || afterEmote) && [piece isEqualToString:@" "];
        if(piece.length && !joinsEmote)
            onText(piece, textStart);
        onEmote(name, nameStart, emote);
        foundEmote = YES;
        textStart = nameStart + name.length;
    }

    if(foundEmote && textStart < text.length)
        onText([text substringFromIndex:textStart], textStart);
    return foundEmote;
}

NSUInteger FMCodePointCount(NSString *text) {
    return [text lengthOfBytesUsingEncoding:NSUTF32LittleEndianStringEncoding] / 4;
}
