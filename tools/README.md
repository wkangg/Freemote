# Version check tools

Scripts for checking a new Twitch release against what Freemote depends on. Python 3, standard library only, no
class-dump needed. Each takes a decrypted `.ipa`, an unzipped `Payload/Twitch.app`, or the folder holding `Payload`,
and runs from any directory:

```sh
python -I tools/check.py tv.twitch-32.4.ipa
```

- `check.py <app>`: checks every class, method and ivar Freemote hooks or reads (K/N `KMPMC*` methods via
  `KMPMCKotlinSelectorsHolder`, since Kotlin/Native adds them in `+initialize`), the Swift field types and order it reads
  by layout (`TWChatMessage`, `MessageID`, `Identity`, `messageString`, ...), the MessageString vtable (`vtable.py`), and
  the strings it matches (GQL operations, the persisted query hashes from `src/Chat/FMChannelPoints.m`, the names the
  React Native patch looks for). Prints the Twitch version and Hermes bytecode version, and exits 1 if anything current
  is missing. `(legacy)` lines are 31.x ObjC methods that 32.0 dropped (MISS expected); `OUT` means the chain left the
  checked images (e.g. inherited from UIKit), so it can't say. Update its lists when the hooks change.
- `vtable.py <app>`: the emote size hook's vtable checks (`imageSizeVTableEntries` in `Tweak.x`) run statically, with
  every entry printed. Exits 1 if the hook wouldn't install. To compare two versions, diff the outputs with addresses
  stripped (`sed -E 's/0x[0-9a-f]+//g'`).
- `gql.py <old> <new> [name1,name2,...]`: compares every GQL document in the native `TwitchGraphQLAPI` and in
  `main.jsbundle` (CHANGED, ONLY old, ONLY new). With names (e.g. `ChatHistory,EmoteCard,ChatEmoteSets`) it prints
  only those, plus the old and new text. Also takes two single files.
- `hasmdiff.py <old> <new> name1,name2,... [diff lines]`: compares named Hermes functions in `main.jsbundle`, plus the
  closures they create (e.g. `EmotePart,ChatMessageRowComponent,prependHistory,applyModeration`). "strict" keeps
  operands (nearly always differs); "loose" is opcodes and strings. Give a line count to print the loose diffs. Needs
  `hbc-disassembler` (`pip install hermes-dec`, on PATH or in `HBC_DISASSEMBLER`); each bundle takes about 5 minutes and
  is cached in the temp folder. `.hasm` files are taken as they are.
- `fields.py <app> <image> <part of a type name | field1,field2,...> [min matches]`: Swift stored-property types,
  e.g. `fields.py tv.twitch.ipa TwitchKit MessageID`. `...Sg` is Optional, `_p` an existential, `Sb` a Bool.
- `objcdump.py <app> <out.json> [image]` (or `<Mach-O> <out.json>`): dumps ObjC classes, ivars and methods (Swift
  classes included) to JSON, for diffing two versions. Only `@objc`-visible methods appear.

`image` is `Twitch` for the main binary or a framework name (`TwitchKit`, `TwitchCore`, `React`, `KMPMobileChat`, ...).
`twitchapp.py` is the shared reader for apps and IPAs.
