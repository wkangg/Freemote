#!/bin/sh
# Run with sh tests/emote-advance.sh on macOS, or pass the local GNUstep compiler and linker flags.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -f "$tmp/layout.h" "$tmp/test" "$tmp/test.exe"; rmdir "$tmp"' EXIT

# Compile the layout functions directly, leaving the Logos hooks and UIKit out of the test.
sed -n '
    /^#define FMEmoteIDPrefix /p
    /^#define FMMinimumEmoteAdvance /p
    /^static NSString \*emoteIDFromFreemoteID(/,/^}/p
    /^static FMEmote \*emoteForToken(/,/^}/p
    /^static CGSize emoteImageSize(/,/^}/p
    /^static CGFloat emoteAttachmentWidth(/,/^}/p
    /^static CGFloat emoteAdvance(/,/^}/p
' src/Tweak.x > "$tmp/layout.h"

if [ "$#" -eq 0 ]; then
    set -- -framework Foundation
fi
clang -fobjc-arc -Isrc/Emotes -I"$tmp" tests/emote-advance.m src/Emotes/FMEmote.m "$@" -UNDEBUG -o "$tmp/test"
"$tmp/test"
