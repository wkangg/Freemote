# Checks a decrypted Twitch build for everything Freemote hooks, reads or matches at runtime.
#   python -I tools/check.py <Twitch.app or .ipa>
# Exits 1 if anything current is missing or changed. "(legacy)" lines are for 31.x, where Tweak.x tries the ObjC path
# first; MISS is expected there from 32.0 on. Keep the lists in sync with src/.
import os, plistlib, re, struct, sys
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from objcdump import MachO
from fields import records
from twitchapp import TwitchApp
import vtable

app = TwitchApp(sys.argv[1])
IMAGES = ['Twitch', 'TwitchKit', 'TwitchCore', 'React', 'ReactNativeDependencies', 'KMPMobileChat', 'Apollo_']
machos, classes = {}, {}
for image in IMAGES:
    if not app.exists(app.binary_path(image)):
        print('MISS image', image); continue
    machos[image] = MachO(app.binary(image))
    for c in machos[image].classes()[0]:
        if c.get('name'): classes[c['name']] = c

# Class -> members Freemote hooks or reads: '-sel', '+sel', '.ivar'. Not listed: system classes
# (__NSURLSessionWebSocketTask, NSTextAttachment, NSURLRequest, NSMutableURLRequest). K/N (KMPMC*) classes add their
# methods in +[KMPMCBase initialize], so their methods are looked up in KMPMCKotlinSelectorsHolder, which lists every
# exported Kotlin selector. The KMP chat connection manager has no ObjC name (Tweak.x hooks whatever class the factory
# returns), so its selectors are checked on the holder itself.
DEPS = {
    # Settings row
    '_TtC6Twitch25AccountMenuViewController': ['-numberOfSectionsInTableView:', '-tableView:numberOfRowsInSection:',
        '-tableView:cellForRowAtIndexPath:', '-tableView:willDisplayCell:forRowAtIndexPath:', '-tableView:didSelectRowAtIndexPath:'],
    '_TtC6Twitch34ConfigurableAccessoryTableViewCell': ['-initWithStyle:reuseIdentifier:', '-configureWithTitle:',
        '.useDefaultBackgroundColor', '.customImageView'],
    # Emote card, GQL responses
    '_TtC6Twitch18EmoteCardTitleView': ['-layoutSubviews', '.$__lazy_storage_$_titleTextView',
        '.$__lazy_storage_$_subtitleLabel', '.$__lazy_storage_$_labelsStackView'],
    '_TtC6Apollo16URLSessionClient': ['-URLSession:dataTask:didReceiveData:', '-URLSession:task:didCompleteWithError:'],
    '_TtC9TwitchKit18TKURLSessionClient': ['-URLSession:dataTask:didReceiveData:'],
    # React Native
    'RCTTextLayoutManager': ['-_textStorageAndLayoutManagerWithAttributesString:paragraphAttributes:size:'],
    'RCTParagraphComponentView': ['-didMoveToWindow', '-layoutSubviews', '-attributedText'],
    'RCTHTTPRequestHandler': ['-sendRequest:withDelegate:', '-URLSession:dataTask:didReceiveData:',
        '-URLSession:task:didCompleteWithError:'],
    'RCTWebSocketModule': ['-webSocket:didReceiveMessage:'],
    'SRWebSocket': ['-url'],
    'RCTInstance': ['-_loadScriptFromSource:', '-registerSegmentWithId:path:', '-callFunctionOnJSModule:method:args:'],
    'TwitchRNIntegrity': ['-init', '-getIntegrityToken:rejecter:', '-refreshIntegrityToken:rejecter:'],
    # Native chat (KMP)
    'KMPMCBase': ['+initialize'],
    'KMPMCChatConnectionManagerFactory': ['-iosCreateSocketFactory:logger:userEmoteSetsRepository:bitsConfigRepository:'
        'chatModeratorActionsRepository:messageBatchingConfig:channelSettingsRepository:eventLogger:experimentHelper:'
        'sendChatMessageApi:pageLoadTimeProvider:'],
    'KMPMCKotlinSelectorsHolder': ['-joinChannelName:channelId:', '-sendMessageChannelName:message:reply:clientNonce:'],
    'KMPMCChatEvent': ['-event', '-channelName'],
    'KMPMCChatMessageInfo': ['-tokens', '-id', '-messageTags', '-messageType', '-sourceInfo'],
    'KMPMCChatLiveMessage': ['-messageInfo'],
    'KMPMCMessageTokenTextToken': ['-initWithText:flags:', '-text', '-flags'],
    'KMPMCMessageTokenEmoteToken': ['-initWithText:id:'],
    'KMPMCChannelEventChatChannelMessagesReceived': ['-messageList'],
    'KMPMCChannelEventChatChannelMessageDeleted': ['-messageId', '-senderLoginName', '-deletedMessageContent',
        '-initWithMessageId:senderLoginName:deletedMessageContent:'],
    'KMPMCChannelEventChatChannelUserMessagesCleared': ['-clearUserId', '-initWithClearUserId:'],
    'KMPMCChannelEventChatChannelMessagesCleared': [],
    '_TtCC6Twitch17TwitchChatManager25ChannelSettingsRepository': ['-observeChannelSettingsChannelId:'],
    '_TtCC6Twitch17TwitchChatManager20BitsConfigRepository': ['-observeBitsConfigForChannelChannelId:'],
    # Native emote sizes and deleted message dimming (see also the vtable and Swift field checks below)
    '_TtC6Twitch13MessageString': ['-fontAtCharacterIndex:', '.emoteLocationsMap'],
    '_TtC6Twitch17ChatMessageString': ['.chatMessage'],
    '_TtC6Twitch26MessageStringLayoutManager': ['.messageString'],
    '_TtC6Twitch17MessageStringView': ['-layoutSubviews'],
    '_TtC6Twitch18MessageStringLayer': ['.messageString'],
    '_TtC9TwitchKit13TWChatMessage': ['.messageID', '.senderIdentity', '.date', '.badges', '.color'],
    '_TtC9TwitchKit19TWMessageEmoteToken': ['-emoteId'],
}
LEGACY = {  # 31.x: 32.0 dropped these ObjC methods, Tweak.x reads the ivars and the vtable instead
    '_TtC6Twitch13MessageString': ['-sizeOfImageAttachmentAtCharacterIndex:', '-emoteLocationsMap'],
    '_TtC6Twitch17ChatMessageString': ['-sizeOfImageAttachmentAtCharacterIndex:', '-chatMessage'],
    '_TtC9TwitchKit13TWChatMessage': ['-messageID', '-senderId', '-date'],
}
# Swift stored properties Tweak.x reads by layout: (class, field, expected mangled type). Looked up on the class and its
# superclasses. Optional class references (Sg) are read with object_getIvar; the rest are read as raw memory.
FIELDS = [
    ('_TtC6Twitch34ConfigurableAccessoryTableViewCell', 'useDefaultBackgroundColor', 'Sb'),
    ('_TtC6Twitch18EmoteCardTitleView', '$__lazy_storage_$_titleTextView', 'So10UITextViewCSg'),
    ('_TtC6Twitch18EmoteCardTitleView', '$__lazy_storage_$_subtitleLabel', 'So7UILabelCSg'),
    ('_TtC6Twitch18EmoteCardTitleView', '$__lazy_storage_$_labelsStackView', 'So11UIStackViewCSg'),
    ('_TtC6Twitch13MessageString', 'emoteLocationsMap', 'SDySi<9TwitchKit19TWMessageEmoteTokenC>G'),
    ('_TtC6Twitch17ChatMessageString', 'chatMessage', '<9TwitchKit13TWChatMessageC>'),
    ('_TtC6Twitch26MessageStringLayoutManager', 'messageString', '<MessageString>Sg'),
    ('_TtC6Twitch18MessageStringLayer', 'messageString', '<MessageString>Sg'),
    ('_TtC9TwitchKit13TWChatMessage', 'senderIdentity', '<10TwitchCore8IdentityV>Sg'),
    ('_TtC9TwitchKit13TWChatMessage', 'date', '<10Foundation4DateV>Sg'),
    ('_TtC9TwitchKit13TWChatMessage', 'messageID', '<MessageID>Sg'),
]
# Field order Tweak.x's hasKnownChatMessageLayout relies on (consecutive), and value types it decodes by hand
ORDER = ('_TtC9TwitchKit13TWChatMessage', ['senderIdentity', 'badges', 'date', 'messageID', 'color'])
LAYOUTS = [  # (image, type name, the fields it must start with, as 'name : type')
    ('TwitchKit', '<MessageID>', ['live : SS', 'whisper : SS']),
    ('TwitchCore', '<Identity>', ['id : <s6UInt32V>', 'name : SS']),
]

failed = False
def report(ok, text):
    global failed
    failed |= not ok
    print('%-4s %s' % ('OK' if ok else 'BAD', text))


def superclass(name):
    s = classes[name].get('super') or ''
    if s.startswith('_$s') and s.endswith('CN'): s = '_TtC' + s[3:-2]  # Swift class in another image
    return s.replace('_OBJC_CLASS_$_', '')


def chain(cls):
    while cls in classes:
        yield cls
        cls = superclass(cls)


def lookup(cls, member):
    key = {'-': 'methods', '+': 'classMethods', '.': 'ivars'}[member[0]]
    last = cls
    for c in chain(cls):
        if member[1:] in classes[c][key]: return 'OK' if c == cls else 'OK (on %s)' % c
        last = superclass(c)
    holder = 'KMPMCKotlinSelectorsHolder'
    if cls.startswith('KMPMC') and key == 'methods' and member[1:] in classes.get(holder, {}).get('methods', []):
        return 'OK (on %s)' % holder
    # The chain left the checked images (UIKit etc.), so it may be inherited from there
    return 'OUT (not found up to %s)' % last if last and last not in ('NSObject', '_TtCs12_SwiftObject') else 'MISS'


def check_members(deps, legacy):
    global failed
    for cls, members in deps.items():
        tag = '  (legacy)' if legacy else ''
        if cls not in classes:
            failed |= not legacy
            print('MISS %s%s' % (cls, tag)); continue
        print('OK   %s%s' % (cls, tag))
        for m in members:
            s = lookup(cls, m)
            failed |= not s.startswith(('OK', 'OUT')) and not legacy
            print('  %s %s%s' % (s, m, tag))


def short_name(objc_name):
    """_TtC6Twitch13MessageString -> MessageString (the name fieldmd uses), by the last length-prefixed component."""
    m = re.match(r'_TtC+', objc_name)
    if not m: return objc_name
    rest, out = objc_name[m.end():], []
    while rest and rest[0].isdigit():
        n = re.match(r'\d+', rest).group()
        out.append(rest[len(n):len(n) + int(n)]); rest = rest[len(n) + int(n):]
    return out[-1] if out else objc_name


print('== Classes, -methods, +class methods, .ivars')
check_members(DEPS, False)
check_members(LEGACY, True)

print('\n== Swift fields')
types = {}  # '<Name>' -> [fields], from every image (names can repeat across types; all are kept)
for image in ('Twitch', 'TwitchKit', 'TwitchCore'):
    if image in machos:
        for name, fields in records(machos[image]):
            types.setdefault(name, []).append((image, fields))
for cls, field, want in FIELDS:
    got = sorted({t for c in chain(cls) for _, fields in types.get('<%s>' % short_name(c), []) for n, t in fields if n == field})
    report(got == [want], '%s.%s : %s%s' % (short_name(cls), field, want, '' if got == [want] else '  (found %s)' % (got or 'nothing')))
cls, order = ORDER
seqs = [[n for n, _ in fields] for _, fields in types.get('<%s>' % short_name(cls), [])]
ok = any(' '.join(order) in ' '.join(s) for s in seqs)
report(ok, '%s fields in order: %s%s' % (short_name(cls), ', '.join(order), '' if ok else '  (found %s)' % seqs))
for image, name, start in LAYOUTS:
    got = [['%s : %s' % f for f in fields[:len(start)]] for img, fields in types.get(name, []) if img == image]
    ok = start in got
    report(ok, '%s %s starts with %s%s' % (image, name, ', '.join(start), '' if ok else '  (found %s)' % got))

print('\n== MessageString vtable (emote sizes)')
ok, lines = vtable.check(machos['Twitch'])
failed |= not ok
print('\n'.join(l for l in lines if not l.startswith('       ')))

print('\n== Strings')
bundle = app.read('main.jsbundle')
gql = app.binary('TwitchGraphQLAPI')
hashes = []
source = os.path.join(HERE, '..', 'src', 'Chat', 'FMChannelPoints.m')
if os.path.exists(source):
    hashes = re.findall(rb'Hash = @"([0-9a-f]{64})"', open(source, 'rb').read())
for where, data, needles in [
        ('Twitch', machos['Twitch'].d, [b'Twitch Global Emote']),
        ('TwitchGraphQLAPI', gql, [b'query ChatHistory', b'recentChatMessages', b'query EmoteCard',
            b'query VideoCommentsByContentOffset', b'query VideoCommentsByCursor', b'mutation ClaimChannelPoints'] + hashes),
        # The JS patch's hooks (FMReactNativePatch.m) and the queries Freemote rewrites (Tweak.x)
        ('main.jsbundle', bundle, [b'Twitch Global Emote', b'EmotePart', b'makeEmoteURL', b'ChatMessageRow',
            b'toHistoryLines', b'useChatHistoryLines', b'LibraryTmiClient', b'onModeration', b'prependHistory',
            b'historyLoaded', b'historyMessageCount', b'pausedWindow', b'createStore', b'cloneElement',
            b'nativeLoggingHook', b'RN$registerCallableModule', b'query ChatHistory', b'query EmoteCard',
            b'query ChatEmoteSets', b'irc-ws.chat.twitch.tv'])]:
    for n in needles:
        report(n in data, '%s in %s' % (n.decode(), where))
if not hashes: print('     (no persisted query hashes: src/Chat/FMChannelPoints.m not found next to tools/)')

print('\n     Twitch %s, minimum iOS %s, Hermes bytecode v%d' % (app.version(), plistlib.loads(app.read('Info.plist')).get('MinimumOSVersion'),
      struct.unpack_from('<I', bundle, 8)[0]))
sys.exit(1 if failed else 0)
