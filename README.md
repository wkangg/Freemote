# Freemote

A tweak that brings [BTTV](https://betterttv.com), [FFZ](https://www.frankerfacez.com) and [7TV](https://7tv.app)
emotes to the Twitch iOS app.

Originally written by [gilesgc](https://github.com/gilesgc/Freemote); this fork updates it for Twitch 31.x and newer (last tested: 32.5).

## Features

- BTTV, FFZ and 7TV emotes, global and per channel, in live chat, chat history and VOD chat
- Wide emotes at their own width, and 7TV zero-width emotes drawn over the emote before them
- Emote cards for external emotes, with the provider, uploader and a link to the emote's page
- Emotes show up as each provider loads, even on messages that came in first
- Deleted messages, and messages from users who were timed out or banned, stay in chat, dimmed, and chat stays when a
  moderator clears it. Ones deleted before you opened the stream show in the chat history too
- Chat history from before you opened a stream, up to 150 messages, from
  [recent-messages](https://recent-messages.robotty.de) (React Native chat only)
- Channel points bonuses claimed as soon as they show up
- A Freemote page at the bottom of the account menu to turn each feature on or off

Works on both of Twitch's chat screens: the React Native one most streams open, and the native one vertical streams
still use.

## Install

Grab a build from the latest [CI runs](https://github.com/wkangg/Freemote/actions/workflows/build.yml):

- **Jailbroken:** install the rootless or rootful `.deb` (every push that changes the tweak builds both).
- **Sideloaded:** use a Freemote `.ipa`, then sign and install it with your usual tool.

To build an IPA yourself, run the `CI` workflow by hand with a direct link to a decrypted Twitch IPA:

```sh
gh workflow run build.yml -R wkangg/Freemote --ref master -f ipa_url=<decrypted IPA URL>
```

The run fails without an IPA if [`tools/check.py`](tools/README.md) finds something in that Twitch version Freemote no
longer matches.

## Build

- The debs need [Theos](https://theos.dev).
- The IPA needs Theos and [theos-jailed](https://github.com/level3tjg/theos-jailed), which injects Freemote into a decrypted Twitch IPA.

```sh
# deb for rootful jailbreaks
make package

# deb for rootless jailbreaks
THEOS_PACKAGE_SCHEME=rootless make package

# Twitch IPA with Freemote injected, for sideloading (needs theos-jailed)
SIDELOADED=1 IPA=/path/to/decrypted/Twitch.ipa make package
```

## Project layout

| Path | What's there |
| --- | --- |
| `src/Tweak.x` | Hooks into Twitch's chat, emote rendering and settings |
| `src/Tweak.h` | Declarations for the Twitch classes that get hooked |
| `src/FMUtilities.h` | Small JSON and IRC helpers shared across files |
| `src/Emotes/` | Third-party emote loading (BTTV, FFZ, 7TV), matching emote names in text, and the React Native chat patch (`FMReactNativePatch.js`, built into the dylib) |
| `src/Chat/` | Recent messages history and channel points auto-claim |
| `src/Settings/` | Settings storage, settings screen and log viewer |
| `src/Swift/` | Reading Swift values and class metadata, and replacing vtable entries |
| `src/Log/` | Debug log |

## Logs

Turn on **Debug Log** in Freemote's settings to record a log you can view and share from **View Log**. Freemote also
logs to the system log with a `[Freemote]` prefix, which you can follow from a computer with the phone plugged in:

```sh
uvx --python 3.13 pymobiledevice3 syslog live -m "[Freemote]"
```

## License

[GPL-3.0](LICENSE)
