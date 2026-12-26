#import "FMReactNativePatch.h"

// Run in the React Native screen's JS before its bundle (see the RCTInstance hook). Twitch's EmotePart draws
// every chat emote as a square of its height; our emote IDs say how wide ours are, and this gives them that width.
// Chat rows also add our emotes to messages that came in before their channel's emotes did, and keep deleted messages,
// dimmed.
//
// This is FMReactNativePatch.js as it is, then a NUL. The path is from the repo root, where Theos compiles. Compiler
// dependency files leave .incbin out, so the Makefile has the rule that rebuilds this when the JS changes.
__asm__(
    ".section __TEXT,__const\n"
    ".private_extern _FMReactNativePatchSource\n"
    ".globl _FMReactNativePatchSource\n"
    "_FMReactNativePatchSource:\n"
    ".incbin \"src/Emotes/FMReactNativePatch.js\"\n"
    ".byte 0\n"
    ".previous\n"
);
