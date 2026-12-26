# Version check tools

Scripts for checking a new Twitch release against what Freemote depends on. Python 3.9+, standard library only, no
class-dump or unzip needed. Each takes a decrypted `.ipa`, an unzipped `Payload/Twitch.app`, `Payload/`, or the folder
holding it, and runs from any directory (the examples are from the repo root):

```sh
python -I tools/check.py tv.twitch-32.4.ipa                                        # a decrypted IPA
python -I tools/check.py Freemote_32.4.ipa                                         # a patched IPA: also checks its dylib
python -I tools/check.py tv.twitch-32.4.ipa --dylib com.gilesgc.freemote_1.0.0_iphoneos-arm64.deb
```

`check.py` prints problems and a summary (`-v` prints every check) and exits 1 if any audit fails:

1. **Hook targets.** Every `%hook` class (resolved through `%init(Name = objc_getClass("…"))`) and its hooked methods,
   and every `objc_getClass` / `NSClassFromString` class, read from `src/`, plus the methods and ivars in `MEMBERS`,
   exist in the app. Superclasses and categories (Swift `@objc` extensions) are followed. Kotlin/Native adds `KMPMC*`
   methods in `+initialize`, so they're read from its per-class export tables in `KMPMobileChat`. Hooks on classes only
   known at runtime (the KMP chat connection manager) are checked on `KMPMCKotlinSelectorsHolder`, which lists every
   exported selector (`RUNTIME_CLASSES`). A method inherited from UIKit can't be
   confirmed (the chain leaves the app), so it passes only if listed in `INHERITED`. `LEGACY` lists 31.x ObjC methods
   that 32.0 dropped. If `src/` reads a new ivar by name, the check asks for it to be added to `MEMBERS`.
2. **Swift layouts.** The stored properties Freemote reads by layout have the expected types (`FIELDS`), the
   `TWChatMessage` fields are in the order `hasKnownChatMessageLayout` assumes (`ORDER`) with the ivar sizes and,
   where the binary has their offsets, the spacing it checks (`IVAR_SIZES`, `GAPS`), and `TWChatMessage.MessageID` and
   `TwitchCore.Identity` have exactly the fields their hand-written decoders and sizes expect (`LAYOUTS`). Types are
   matched by their full name, so another type with the same short name (`TwitchCore.Game.Identity`) doesn't count.
3. **Emote size vtable.** `hookEmoteSizes`'s choice from `Tweak.x`, run statically (`vtable.py`): 31.x's ObjC thunks
   when either one leads to a vtable entry (then both must), otherwise `imageSizeVTableEntries`'s checks. The
   class metadata reading it mirrors is in `src/Swift/FMSwift.m`.
4. **Strings.** What Freemote matches (`STRINGS`): the names the React Native patch looks for, the emote card's
   "Twitch Global Emote" and the persisted query hashes from `src/Chat/FMChannelPoints.m` (a dropped hash still works,
   since Freemote resends the query as text, but it costs every claim a round trip, so update it). The React log
   functions `Tweak.x` looks up with `dlsym` must be in React's export trie (`EXPORTS`). `main.jsbundle` (its Hermes
   header has to be intact) is searched as bytes: Hermes stores its strings packed together, so a name can also match
   inside a longer one (`EmotePart` in `insertChatEmotePartyBackdrop`), and a rename can go unnoticed. Check the JS
   patch on a device when the bundle changes.
5. **Changed queries.** The text of each GQL document Freemote rewrites, answers or sends (`QUERIES`, plus every fragment
   they spread) matches `known-queries.json`. `TheaterPortalPreload` (31.x) is tracked when the build has it
   (`OPTIONAL_QUERIES`). Changes are listed as `-old +new` words. After reviewing them, accept with `--update`, which
   stores the text from the build given (and refuses if the build is missing a tracked query); commit the JSON with the
   version bump.
6. **Built dylib.** In a patched IPA (`Freemote.dylib`) or with `--dylib` (a `.dylib` or `.deb`): the dylib's build
   commit (the `+<hash>` in `FREEMOTE_VERSION`, shown in Settings) has the same `src/` and `Makefile` as this checkout,
   uncommitted changes and new files included. The `Makefile` stamps a build from uncommitted sources `+<hash>-dirty`,
   and that fails too, as does a build without git, from a commit this clone doesn't have (fetch first), or a truncated
   or damaged dylib or `.deb`. Without a dylib the summary says so.

When hooks change, update `MEMBERS`, `FIELDS`, `STRINGS` or `EXPORTS` for anything the source parse can't see.

Other scripts:

- `vtable.py <app>`: the emote size hook's vtable checks with every entry printed. Exits 1 if the hook wouldn't
  install. To compare two versions, diff the outputs with addresses stripped (`sed -E 's/0x[0-9a-f]+//g'`).
- `gql.py <old> <new> [name1,name2,...]`: compares every GQL document in the native `TwitchGraphQLAPI` and in
  `main.jsbundle` (CHANGED, ONLY old, ONLY new). With names (e.g. `ChatHistory,EmoteCard,ChatEmoteSets`) it prints only
  those, plus the old and new text. Also takes two single files.
- `hasmdiff.py <old> <new> name1,name2,... [diff lines]`: compares named Hermes functions in `main.jsbundle`, plus the
  closures they create (e.g. `EmotePart,ChatMessageRowComponent,prependHistory,applyModeration`). "strict" keeps
  operands (nearly always differs); "loose" is opcodes and strings, and doesn't see object literal keys. Give a line
  count to print the loose diffs. Needs `hbc-disassembler` (`pip install hermes-dec`, on PATH or in
  `HBC_DISASSEMBLER`); each bundle takes about 5 minutes and is cached in the temp folder. `.hasm` files are taken
  as they are.
- `fields.py <app> <image> <part of a type name | field1,field2,...> [min matches]`: Swift stored-property types,
  e.g. `fields.py tv.twitch.ipa TwitchKit MessageID`. A comma searches fields instead (one field: `senderIdentity,`).
  `...Sg` is Optional, `_p` an existential, `Sb` a Bool; `<Module.Type>` is a type reference.
- `objcdump.py <app> <out.json> [image]` (or `<Mach-O> <out.json>`): dumps ObjC classes, ivars and methods (Swift
  classes included) to JSON, for diffing two versions. Only `@objc`-visible methods appear.

`image` is `Twitch` for the main binary or a framework name (`TwitchKit`, `TwitchCore`, `React`, `KMPMobileChat`, ...).
`twitchapp.py` is the shared reader for apps and IPAs.
