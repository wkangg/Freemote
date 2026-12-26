#!/usr/bin/env python3
"""Checks a decrypted Twitch build against Freemote.

    python -I tools/check.py <Twitch .ipa | Payload/Twitch.app | folder with Payload/> [--dylib PATH] [-v] [--update]

Audits (exit 1 if any fails):
  1. Hook targets: every class and method hooked in src/ (%hook blocks, with their %init class), every
     objc_getClass/NSClassFromString class, and the members listed in MEMBERS exist in the app (superclasses
     followed; methods inherited from UIKit only if listed in INHERITED). Kotlin/Native adds KMPMC* methods in
     +initialize, so those are read from its per-class export tables.
  2. Swift layouts: the stored properties Freemote reads by layout have the expected types, order and spacing.
  3. Emote size vtable: Tweak.x's imageSizeVTableEntries checks, run statically (tools/vtable.py).
  4. Strings: the GQL operations, persisted query hashes and React Native names Freemote matches, and the React
     functions it looks up with dlsym.
  5. Changed queries: the text of the GQL documents Freemote rewrites or answers matches tools/known-queries.json.
     After reviewing a change, accept it with --update.
  6. Built dylib: when the input is a patched IPA with Freemote.dylib (or --dylib is given, a .dylib or .deb), the
     commit it was built from (FREEMOTE_VERSION's +<hash>) has the same src/ and Makefile as this checkout, so it isn't
     a stale build. A build from uncommitted changes (+<hash>-dirty) fails.
"""
import argparse, difflib, glob, io, json, lzma, os, re, struct, subprocess, sys, tarfile, time, zlib
TOOLS = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, TOOLS)
from objcdump import MachO
from fields import typed_records
from gql import docs as gql_docs
from twitchapp import TwitchApp
import vtable

REPO = os.path.dirname(TOOLS)
HERMES_MAGIC = struct.pack('<Q', 0x1F1903C103BC1FC6)  # then the version, a 20-byte hash and the file length
IMAGES = ['Twitch', 'TwitchKit', 'TwitchCore', 'React', 'ReactNativeDependencies', 'KMPMobileChat', 'Apollo_', 'FLAnimatedImage_']
HOLDER = 'KMPMCKotlinSelectorsHolder'

# Members Freemote reads or calls that aren't hooked methods, so the source parse can't find them: '-sel', '+sel',
# '.ivar'. Keep in sync with src/.
MEMBERS = {
    '_TtC6Twitch28AnimatedImageAttachmentLayer': ['-displayLayer:', '.animatedImage', '.displayLink', '.shouldAnimate'],
    '_TtC6TwitchP33_C726B627434B8E7F95DF96D5670C42A916DisplayLinkProxy': ['-displayDidRefresh:'],
    'FLAnimatedImage': ['-data', '-size', '-frameCount', '-loopCount', '-delayTimesForIndexes', '-imageLazilyCachedAtIndex:'],
    '_TtC6Twitch34ConfigurableAccessoryTableViewCell': ['-initWithStyle:reuseIdentifier:', '-configureWithTitle:',
        '.useDefaultBackgroundColor', '.customImageView'],
    '_TtC6Twitch18EmoteCardTitleView': ['.$__lazy_storage_$_titleTextView', '.$__lazy_storage_$_subtitleLabel',
        '.$__lazy_storage_$_labelsStackView'],
    'RCTParagraphComponentView': ['-attributedText'],
    'SRWebSocket': ['-url'],
    'TwitchRNIntegrity': ['-init', '-getIntegrityToken:rejecter:', '-refreshIntegrityToken:rejecter:'],
    'KMPMCChatEvent': ['-channelName'],
    'KMPMCChatMessageInfo': ['-id', '-messageTags', '-messageType', '-sourceInfo'],
    'KMPMCChatLiveMessage': ['-messageInfo'],
    'KMPMCMessageTokenTextToken': ['-initWithText:flags:', '-text', '-flags'],
    'KMPMCMessageTokenEmoteToken': ['-initWithText:id:'],
    'KMPMCChannelEventChatChannelMessagesReceived': ['-messageList'],
    'KMPMCChannelEventChatChannelMessageDeleted': ['-messageId', '-senderLoginName', '-deletedMessageContent',
        '-initWithMessageId:senderLoginName:deletedMessageContent:'],
    'KMPMCChannelEventChatChannelUserMessagesCleared': ['-clearUserId', '-initWithClearUserId:'],
    'RCTInstance': ['-registerSegmentWithId:path:', '-callFunctionOnJSModule:method:args:'],
    '_TtC6Twitch25AccountMenuViewController': ['-numberOfSectionsInTableView:'],
    '_TtC6Twitch13MessageString': ['-fontAtCharacterIndex:', '.emoteLocationsMap'],
    '_TtC6Twitch17ChatMessageString': ['.chatMessage'],
    '_TtC6Twitch26MessageStringLayoutManager': ['.messageString'],
    '_TtC6Twitch18MessageStringLayer': ['.messageString', '.textLayer', '.lastLayout'],
    '_TtC9TwitchKit13TWChatMessage': ['.messageID', '.senderIdentity', '.date', '.badges', '.color'],
    '_TtC9TwitchKit19TWMessageEmoteToken': ['-emoteId'],
    '_TtC6Twitch29ChatReplayTableViewController': ['.displayedComments', '-numberOfSectionsInTableView:',
        '-tableView:numberOfRowsInSection:'],
}
# %hook names whose class src/ only knows at runtime. The KMP chat connection manager has no ObjC name (Tweak.x hooks
# whatever class the factory returns), so its selectors are checked on the K/N holder, which lists every exported one.
RUNTIME_CLASSES = {'ChatConnectionManager': HOLDER}
# 31.x ObjC methods that 32.0 dropped (Tweak.x reads the ivars and the vtable instead): missing from 32.0 on, so a
# MISS doesn't fail. Members listed here are checked even though src/ only names them in respondsToSelector-style
# lookups.
LEGACY = {
    '_TtC6Twitch13MessageString': ['-sizeOfImageAttachmentAtCharacterIndex:', '-emoteLocationsMap'],
    '_TtC6Twitch17ChatMessageString': ['-sizeOfImageAttachmentAtCharacterIndex:', '-chatMessage'],
    '_TtC9TwitchKit13TWChatMessage': ['-messageID', '-senderId', '-date'],
}
# Swift stored properties Freemote reads by layout: (class, field, expected mangled type), looked up on the class and its
# superclasses. Class references (optional or not) are read with object_getIvar (swiftIvar); the rest as raw memory.
FIELDS = [
    ('_TtC6Twitch18AnimatedImageLayer', 'animatedImage', 'So15FLAnimatedImageCSg'),
    ('_TtC6Twitch18AnimatedImageLayer', 'displayLink', 'So13CADisplayLinkCSg'),
    ('_TtC6Twitch18AnimatedImageLayer', 'shouldAnimate', 'Sb'),
    ('_TtC6Twitch34ConfigurableAccessoryTableViewCell', 'useDefaultBackgroundColor', 'Sb'),
    ('_TtC6Twitch34ConfigurableAccessoryTableViewCell', 'customImageView', '<TwitchCoreUI.TwitchImageView>'),
    ('_TtC6Twitch18EmoteCardTitleView', '$__lazy_storage_$_titleTextView', 'So10UITextViewCSg'),
    ('_TtC6Twitch18EmoteCardTitleView', '$__lazy_storage_$_subtitleLabel', 'So7UILabelCSg'),
    ('_TtC6Twitch18EmoteCardTitleView', '$__lazy_storage_$_labelsStackView', 'So11UIStackViewCSg'),
    ('_TtC6Twitch13MessageString', 'emoteLocationsMap', 'SDySi<9TwitchKit19TWMessageEmoteTokenC>G'),
    ('_TtC6Twitch17ChatMessageString', 'chatMessage', '<9TwitchKit13TWChatMessageC>'),
    ('_TtC6Twitch26MessageStringLayoutManager', 'messageString', '<Twitch.MessageString>Sg'),
    ('_TtC6Twitch29ChatReplayTableViewController', 'displayedComments', 'Say<9TwitchKit12VideoCommentV>G'),
    ('_TtC6Twitch18MessageStringLayer', 'textLayer', 'So7CALayerC'),
    ('_TtC6Twitch18MessageStringLayer', 'lastLayout', '<Twitch.MessageStringLayer.?.LayoutOperation>Sg'),
    ('_TtC6Twitch18MessageStringLayer', 'messageString', '<Twitch.MessageString>Sg'),
    ('_TtC9TwitchKit13TWChatMessage', 'senderIdentity', '<10TwitchCore8IdentityV>Sg'),
    ('_TtC9TwitchKit13TWChatMessage', 'date', '<10Foundation4DateV>Sg'),
    ('_TtC9TwitchKit13TWChatMessage', 'messageID', '<TwitchKit.TWChatMessage.MessageID>Sg'),
    ('_TtC9TwitchKit13TWChatMessage', 'color', 'So7UIColorCSg'),  # 8-byte aligned, after messageID's 24
]
# Field order hasKnownChatMessageLayout relies on (consecutive), and value types decoded by hand
ORDER = ('_TtC9TwitchKit13TWChatMessage', ['senderIdentity', 'badges', 'date', 'messageID', 'color'])
# The spacing it checks, as ivar sizes: senderIdentity to badges is 56, messageID (17) padded to color is 24. Where
# both offsets are in the binary (the runtime computes those after the resilient Date), their gap is checked too.
IVAR_SIZES = {'senderIdentity': 56, 'messageID': 17}
GAPS = [('senderIdentity', 'badges', 56), ('date', 'messageID', 16), ('messageID', 'color', 24)]
LAYOUTS = [  # (image, type name, all its fields, as 'name : type'); hasKnownChatMessageLayout relies on their sizes
    ('TwitchKit', '<TwitchKit.TWChatMessage.MessageID>', ['live : SS', 'whisper : SS']),
    ('TwitchKit', '<TwitchKit.VideoComment.Identifier>', ['rawValue : SS']),
    ('TwitchKit', '<TwitchKit.VideoComment>', ['identifier : <TwitchKit.VideoComment.Identifier>',  # must stay first
        'commenter : <TwitchKit.VideoComment.Commenter>', 'createdAt : <10Foundation4DateV>', 'contentOffset : Sd',
        'state : <TwitchKit.VideoComment.State>', 'message : <TwitchKit.VideoComment.Message>']),
    ('Twitch', '<Twitch.MessageStringLayer.?.LayoutOperation>', ['parameters : <Twitch.MessageStringLayer.?.LayoutOperation.Parameters>',
        'task : ScTy<Twitch.MessageStringLayer.?.LayoutOperation.Result><_$ss5ErrorMp>_pG']),
    ('Twitch', '<Twitch.MessageStringLayer.?.LayoutOperation.Parameters>', ['messageString : <Twitch.MessageString>Sg',
        'bounds : <__C.CGRect>', 'contentInsets : <__C.UIEdgeInsets>', 'maximumNumberOfLines : Si', 'maximumMessageSize : <__C.CGSize>']),
    ('TwitchCore', '<TwitchCore.Identity>', ['id : <s6UInt32V>', 'name : SS', 'rawDisplayName : SSSg', 'displayName : SS']),
]
STRINGS = {
    'Twitch': [b'Twitch Global Emote'],
    'TwitchGraphQLAPI': [b'recentChatMessages'],  # + the persisted query hashes from src/Chat/FMChannelPoints.m
    # The JS patch's hooks (FMReactNativePatch.js) and what Tweak.x matches in React Native traffic
    'main.jsbundle': [b'Twitch Global Emote', b'EmotePart', b'makeEmoteURL', b'ChatMessageRow', b'toHistoryLines',
        b'useChatHistoryLines', b'LibraryTmiClient', b'onModeration', b'prependHistory', b'historyLoaded',
        b'historyMessageCount', b'pausedWindow', b'createStore', b'cloneElement', b'nativeLoggingHook',
        b'RN$registerCallableModule', b'irc-ws.chat.twitch.tv', b'chat-emote-', b'chat-emote-wrapper-'],
}
EXPORTS = {'React': ['_RCTGetLogFunction', '_RCTSetLogFunction'], 'TwitchKit': ['_$s9TwitchKit12VideoCommentVMa']}  # dlsym'd by Tweak.x
# GQL documents Freemote rewrites, answers or sends, with the fragments they spread (added automatically)
QUERIES = {
    'TwitchGraphQLAPI': ['query ChatHistory', 'query EmoteCard', 'query VideoCommentsByContentOffset',
        'query VideoCommentsByCursor', 'query ChannelPoints', 'mutation ClaimChannelPoints'],
    'main.jsbundle': ['query ChatHistory', 'query EmoteCard', 'query ChatEmoteSets'],
}
# Tracked only when the build has them: 31.x also loads chat history with the theater's preload query
OPTIONAL_QUERIES = {'TwitchGraphQLAPI': ['query TheaterPortalPreload']}
SYSTEM = re.compile(r'(__)?(NS|UI|CA)[A-Z]')
# Hooked methods that a class only inherits from UIKit, which isn't in the checked images
INHERITED = {'-didMoveToWindow', '-reloadData', '-layoutSubviews', '-hitTest:withEvent:'}
CLASS_LOOKUP = r'(?:objc_getClass|NSClassFromString)\(\s*@?"([\w.]+)"\s*\)'


def swift_class_name(name):
    """Twitch.Foo (NSClassFromString's form) -> _TtC6Twitch3Foo; other names unchanged."""
    parts = name.split('.')
    return '_TtC' + ''.join('%d%s' % (len(p), p) for p in parts) if len(parts) == 2 else name


def parse_source():
    """(hooked {class: [selectors]}, looked-up classes, ivar names, unresolved %hook names) from src/. A %hook name is
    the class unless %init maps it (Name = objc_getClass("...") or a variable set from one)."""
    hooks, lookups, ivars, aliases, variables = {}, set(), set(), {}, {}
    texts = []
    for path in glob.glob(os.path.join(REPO, 'src', '**', '*.*'), recursive=True):
        if not path.endswith(('.x', '.xm', '.m', '.mm')): continue
        with io.open(path, encoding='utf-8', errors='replace') as f: text = f.read()
        # Drop comments but keep string literals (which can contain // in URLs)
        texts.append(re.sub(r'"(?:\\.|[^"\\\n])*"|/\*.*?\*/|//[^\n]*',
                            lambda m: m.group(0) if m.group(0).startswith('"') else ' ', text, flags=re.S))
    for text in texts:
        variables.update((v, swift_class_name(n)) for v, n in re.findall(r'(\w+)\s*=\s*' + CLASS_LOOKUP, text))
        for args in re.findall(r'%init\(([^;]*)\);', text):
            for name, value in re.findall(r'(\w+)\s*=\s*([^,]+?)\s*(?:,|$)', args):
                m = re.match(CLASS_LOOKUP, value)
                aliases[name] = swift_class_name(m.group(1)) if m else value.split()[0]
        lookups |= {swift_class_name(n) for n in re.findall(CLASS_LOOKUP, text)}
        lookups |= set(re.findall(r'%c\(\s*(\w+)\s*\)', text))
        ivars |= set(re.findall(r'(?:class_getInstanceVariable|swiftIvar|ivarAddress|MSHookIvar<[^>]*>)\([^,]+,\s*"([^"]+)"\s*\)', text))
        for cls, body in re.findall(r'%hook\s+(\w+)(.*?)%end', text, re.S):
            sels = hooks.setdefault(cls, [])
            for new, kind, sig in re.findall(r'(%new(?:\([^)\n]*\))?\s*)?^\s*([-+])\s*\([^)]*\)\s*([^{;]*)\{', body, re.M):
                if new: continue
                while True:  # drop argument types, which can nest: (void (^)(void))
                    stripped = re.sub(r'\([^()]*\)', ' ', sig)
                    if stripped == sig: break
                    sig = stripped
                labels = re.findall(r'(\w+)\s*:', sig)
                sels.append(kind + (''.join(l + ':' for l in labels) if labels else sig.split()[0]))
    resolved, unresolved = {}, []
    for name, sels in hooks.items():
        cls = aliases.get(name, name)
        cls = variables.get(cls, cls)
        if name in RUNTIME_CLASSES: cls = RUNTIME_CLASSES[name]
        elif cls != name and cls not in lookups:  # mapped to something other than an objc_getClass("...") literal
            unresolved.append('%s (%%init gives %s)' % (name, cls)); continue
        resolved.setdefault(cls, []).extend(sels)
    return resolved, lookups, ivars, unresolved


def swift_name(objc_name):
    """_TtC9TwitchKit13TWChatMessage -> TwitchKit.TWChatMessage (the name fields.py gives the type): the length-prefixed
    components, joined."""
    m = re.match(r'_TtC+', objc_name)
    if not m: return objc_name
    rest, out = objc_name[m.end():], []
    while rest and rest[0].isdigit():
        n = re.match(r'\d+', rest).group()
        out.append(rest[len(n):len(n) + int(n)]); rest = rest[len(n) + int(n):]
    return '.'.join(out) if out else objc_name


def short_name(objc_name):
    return swift_name(objc_name).split('.')[-1]


def kotlin_methods(m):
    """{class: [selectors]} from Kotlin/Native's export tables, which add a class's methods in +initialize (so they aren't
    in its ObjC metadata): in __DATA,__data, a pointer to the class name, then to an array of {selector, types, imp}
    (24 bytes each), then the count."""
    out = {}
    if ('__DATA', '__data') not in m.sects: return out
    a, s = m.sects[('__DATA', '__data')]
    for p in range(a, a + s - 16, 8):
        name = m.cstr(m.ptr(p)) if isinstance(m.ptr(p), int) else None
        if not name or not name.startswith('KMPMC'): continue
        arr, n = m.ptr(p + 8), struct.unpack_from('<Q', m.d, m.off(p + 16))[0]
        if not isinstance(arr, int) or not arr or not 0 < n < 5000: continue
        sels = [m.cstr(m.ptr(arr + 24 * i)) for i in range(n)]
        if None not in sels: out.setdefault(name, []).extend(sels)
    return out


def main():
    ap = argparse.ArgumentParser(description='Check a Twitch build against Freemote')
    ap.add_argument('app', help='decrypted Twitch .ipa (patched or not), Payload/Twitch.app, or a folder with Payload/')
    ap.add_argument('--dylib', help='a built Freemote.dylib or .deb to check against the source')
    ap.add_argument('-v', '--verbose', action='store_true', help='print every check, not only problems')
    ap.add_argument('--update', action='store_true',
                    help='store this build\'s text of the tracked queries (after reviewing audit 5)')
    args = ap.parse_args()
    t0 = time.monotonic()
    app = TwitchApp(args.app)
    failures = {}
    def fail(audit, msg): failures.setdefault(audit, []).append(msg)
    def ok(msg):
        if args.verbose: print('  OK  ', msg)
    def check(cond, audit, msg):
        if cond: ok(msg)
        else: fail(audit, msg)

    machos, classes, categories = {}, {}, []
    for image in IMAGES:
        rel = app.binary_path(image)
        if not app.exists(rel):
            fail('1. hook targets', 'image %s is missing' % image); continue
        try:
            machos[image] = MachO(app.binary(image))
            if machos[image].cryptid: sys.exit('ERROR: %s is encrypted (cryptid %d); use a decrypted IPA' % (rel, machos[image].cryptid))
            cls, cats = machos[image].classes()
        except (ValueError, IndexError, KeyError, TypeError, struct.error) as e:
            sys.exit('ERROR: can\'t read %s: %s' % (rel, e or type(e).__name__))
        for c in cls:
            if c.get('name'): classes[c['name']] = c
            elif c.get('error'): fail('1. hook targets', 'a class in %s couldn\'t be read: %s' % (rel, c['error']))
        categories += cats
        if image == 'KMPMobileChat':
            try: kotlin = kotlin_methods(machos[image])
            except (ValueError, IndexError, TypeError, struct.error) as e: sys.exit('ERROR: can\'t read %s\'s Kotlin method tables: %s' % (rel, e))
            if not kotlin: fail('1. hook targets', 'no Kotlin/Native method tables in %s, so KMPMC* methods can\'t be checked' % rel)
            for name, sels in kotlin.items():
                if name in classes: classes[name]['methods'] = classes[name]['methods'] + sels
    # Methods from categories (Swift @objc extensions compile to these) count as the class's own
    for cat in categories:
        if cat.get('error'): fail('1. hook targets', 'a category of %s couldn\'t be read: %s' % (cat.get('class') or '?', cat['error']))
        name = (cat.get('class') or '').replace('_OBJC_CLASS_$_', '')
        if name.startswith('_$s') and name.endswith('CN'): name = '_TtC' + name[3:-2]
        if name in classes:
            classes[name]['methods'] = classes[name]['methods'] + cat['methods']
            classes[name]['classMethods'] = classes[name]['classMethods'] + cat['classMethods']
    if 'Twitch' not in machos: sys.exit('ERROR: no main binary')
    bundle = app.read('main.jsbundle')
    if len(bundle) < 36 or bundle[:8] != HERMES_MAGIC or struct.unpack_from('<I', bundle, 32)[0] != len(bundle):
        sys.exit('ERROR: main.jsbundle is damaged in the app (not Hermes bytecode of its declared length)')
    print('Twitch %s, minimum iOS %s, Hermes bytecode v%d, %d classes' % (
        app.version(), app.plist().get('MinimumOSVersion'), struct.unpack_from('<I', bundle, 8)[0], len(classes)))

    # 1. Hook targets
    hooks, lookups, src_ivars, unresolved = parse_source()
    for name in unresolved:
        fail('1. hook targets', '%%hook %s: add its class to RUNTIME_CLASSES in tools/check.py' % name)
    targets = {}
    for cls, sels in hooks.items(): targets.setdefault(cls, set()).update(sels)
    for cls in lookups: targets.setdefault(cls, set())
    for cls, members in MEMBERS.items(): targets.setdefault(cls, set()).update(members)
    listed = {m[1:] for ms in MEMBERS.values() for m in ms if m[0] == '.'}
    for ivar in sorted(src_ivars - listed):
        fail('1. hook targets', 'src reads ivar %r, which MEMBERS in tools/check.py doesn\'t list (add it with its class)' % ivar)

    def superclass(name):
        s = classes[name].get('super') or ''
        if s.startswith('_$s') and s.endswith('CN'): s = '_TtC' + s[3:-2]  # Swift class in another image
        return s.replace('_OBJC_CLASS_$_', '')

    def chain(cls):
        seen = set()
        while cls in classes and cls not in seen:  # a damaged superclass pointer can loop
            seen.add(cls); yield cls
            cls = superclass(cls)

    def lookup(cls, member):
        key = {'-': 'methods', '+': 'classMethods', '.': 'ivars'}[member[0]]
        last = cls
        for c in chain(cls):
            if member[1:] in classes[c][key]: return None
            last = superclass(c)
        return 'not found (superclass chain ends at %s)' % (last or 'root')

    n_checked = 0
    for cls in sorted(targets):
        n_checked += 1
        if cls not in classes:
            if SYSTEM.match(cls): ok(cls + ' (system class)')
            else: fail('1. hook targets', 'class %s is missing' % cls)
            continue
        broken = [c for c in chain(cls) if classes[c].get('error')]
        if broken:
            fail('1. hook targets', 'class %s couldn\'t be read: %s' % (broken[0], classes[broken[0]]['error'])); continue
        ok(cls)
        for m in sorted(targets[cls]):
            n_checked += 1
            problem = lookup(cls, m)
            if problem and m in INHERITED and re.search(r'ends at (UI|NS|CA)[A-Z]', problem):
                ok('%s %s (inherited from %s)' % (cls, m, problem.split()[-1].rstrip(')')))
            elif problem: fail('1. hook targets', '%s %s %s' % (cls, m, problem))
            else: ok('%s %s' % (cls, m))
    for cls, members in LEGACY.items():
        for m in members:
            ok('%s %s (legacy, %s)' % (cls, m, 'present' if cls in classes and not lookup(cls, m) else 'missing as expected'))

    # 2. Swift layouts
    types = {}  # '<Name>' -> [(image, fields)]; names can repeat across types
    for image in ('Twitch', 'TwitchKit', 'TwitchCore'):
        try:
            for name, fields in typed_records(machos[image]) if image in machos else ():
                types.setdefault(name, []).append((image, fields))
        except (ValueError, IndexError, TypeError, struct.error) as e:  # TypeError: an address outside the file
            fail('2. swift layouts', 'can\'t read %s\'s field metadata: %s' % (image, e))
    for cls, field, want in FIELDS:
        got = sorted({t for c in chain(cls) for _, fields in types.get('<%s>' % swift_name(c), []) for n, t in fields if n == field})
        check(got == [want], '2. swift layouts', '%s.%s : %s%s' % (short_name(cls), field, want, '' if got == [want] else ' (found %s)' % (got or 'nothing')))
    cls, order = ORDER
    seqs = [[n for n, _ in fields] for _, fields in types.get('<%s>' % swift_name(cls), [])]
    check(any(s[i:i + len(order)] == order for s in seqs for i in range(len(s))), '2. swift layouts',
          '%s fields in order %s (found %s)' % (short_name(cls), ', '.join(order), seqs))
    layout = classes.get(cls, {}).get('ivarLayout', {})
    for name, size in IVAR_SIZES.items():
        got = layout.get(name, [None, None])[1]
        check(got == size, '2. swift layouts', '%s.%s is %d bytes (found %s)' % (short_name(cls), name, size, got))
    for a, b, gap in GAPS:
        (oa, _), (ob, _) = layout.get(a, [None, None]), layout.get(b, [None, None])
        if oa is not None and ob is not None:
            check(ob - oa == gap, '2. swift layouts', '%s.%s is %d bytes after %s (found %d)' % (short_name(cls), b, gap, a, ob - oa))
    for image, name, want in LAYOUTS:  # an image can have several types of the same name
        got = [['%s : %s' % f for f in fields] for img, fields in types.get(name, []) if img == image]
        check(want in got, '2. swift layouts', '%s %s is %s (found %s)' % (image, name, ', '.join(want), got))

    # 3. Emote size vtable
    try: good, lines = vtable.check(machos['Twitch'])
    except (ValueError, IndexError, TypeError, struct.error) as e: good, lines = False, ['BAD  Twitch\'s Swift metadata can\'t be read: %r' % e]
    for line in lines:
        if line.startswith('BAD'): fail('3. emote size vtable', line[5:])
        elif line.startswith('OK'): ok(line[5:])
    if not good and not any(l.startswith('BAD') for l in lines): fail('3. emote size vtable', '; '.join(lines))

    # 4. Strings
    gql = app.binary('TwitchGraphQLAPI')
    try: gql = MachO(gql)
    except Exception as e: sys.exit('ERROR: TwitchGraphQLAPI isn\'t a readable Mach-O: %s' % (e or type(e).__name__))
    if gql.cryptid: sys.exit('ERROR: TwitchGraphQLAPI is encrypted (cryptid %d); use a decrypted IPA' % gql.cryptid)
    gql = gql.d  # the arm64 slice only, like the other images
    data = {'Twitch': machos['Twitch'].d, 'TwitchGraphQLAPI': gql, 'main.jsbundle': bundle}
    def exported(image, symbol):
        try: return image in machos and machos[image].exports(symbol)
        except (IndexError, ValueError): return False  # a damaged export trie
    for image, symbols in EXPORTS.items():
        for s in symbols:
            check(exported(image, s), '4. strings', '%s exported by %s' % (s, image))
    strings = {k: list(v) for k, v in STRINGS.items()}
    with io.open(os.path.join(REPO, 'src', 'Chat', 'FMChannelPoints.m'), encoding='utf-8') as f:
        strings['TwitchGraphQLAPI'] += [h.encode() for h in re.findall(r'Hash = @"([0-9a-f]{64})"', f.read())]
    for where, needles in strings.items():
        for s in needles:
            check(s in data[where], '4. strings', '%s in %s' % (s.decode(), where))

    # 5. Changed queries
    current, missing = {}, []
    # Strings and comments can't spread, so they're removed first; a spread is then ... and a name ('... on Type' is an
    # inline fragment)
    code = re.compile(r'"""(?:\\"""|[\s\S])*?"""|"(?:\\.|[^"\\\r\n])*"|#[^\r\n]*')
    spread = re.compile(r'\.\.\.[\s,\ufeff]*([A-Za-z_]\w*)')
    for where in QUERIES:
        found = gql_docs(data[where])
        todo = [(k, None) for k in QUERIES[where]] + [(k, None) for k in OPTIONAL_QUERIES.get(where, []) if k in found]
        seen = set()
        while todo:
            key, parent = todo.pop()
            if key in seen: continue
            seen.add(key)
            if key not in found:
                missing.append('%s is missing from %s%s' % (key, where, ' (spread by %s)' % parent if parent else ''))
                fail('5. changed queries', missing[-1])
                continue
            texts = sorted(t.decode('utf-8', 'replace') for t in found[key])
            current['%s: %s' % (where, key)] = texts
            todo += [('fragment ' + f, key) for t in texts for f in spread.findall(code.sub('', t)) if f != 'on']
    prints_path = os.path.join(TOOLS, 'known-queries.json')
    try:
        with io.open(prints_path, encoding='utf-8') as f: stored = json.load(f)
    except FileNotFoundError: stored = {}
    except ValueError as e: sys.exit('ERROR: tools/known-queries.json isn\'t valid JSON (a merge conflict?): %s' % e)
    if args.update and missing:
        sys.exit('ERROR: not updating tools/known-queries.json, since this build is missing what it tracks: ' + '; '.join(missing))
    if args.update:
        stored.update(current)  # queries this build doesn't have (31.x's TheaterPortalPreload) keep their text
        with io.open(prints_path, 'w', encoding='utf-8', newline='\n') as f:
            json.dump(stored, f, indent=1, sort_keys=True, ensure_ascii=False); f.write('\n')
        print('Wrote %d queries to tools/known-queries.json' % len(stored))
    for name, now in sorted(current.items()):
        was = stored.get(name)
        if was is None:
            fail('5. changed queries', '%s has no stored text (run with --update)' % name)
        elif was == now: ok('%s unchanged' % name)
        else:
            words = lambda t: ' '.join(t).replace('{', ' { ').replace('}', ' } ').split()
            old, new, changes = words(was), words(now), []
            for tag, i1, i2, j1, j2 in difflib.SequenceMatcher(None, old, new, autojunk=False).get_opcodes():
                removed, added = ' '.join(old[i1:i2]), ' '.join(new[j1:j2])
                if tag == 'delete': changes.append('-' + removed)
                elif tag == 'insert': changes.append('+' + added)
                elif tag == 'replace': changes.append('-%s +%s' % (removed, added))
            text = '; '.join(changes) or 'whitespace only: ' + ' | '.join(repr(t) for t in now)
            fail('5. changed queries', '%s: %s' % (name, text[:600]))
    for name in sorted(set(stored) - set(current)):
        print('Stored in known-queries.json but no longer tracked or found: ' + name)

    # 6. Built dylib
    dylib, where = None, None
    if args.dylib:
        where = os.path.basename(args.dylib)
        try:
            if args.dylib.endswith('.deb'): dylib = dylib_from_deb(args.dylib)
            else:
                with open(args.dylib, 'rb') as f: dylib = f.read()
        except OSError as e: sys.exit('ERROR: can\'t read %s: %s' % (args.dylib, e))
    else:
        inside = [f for f in app.list() if os.path.basename(f) == 'Freemote.dylib']
        if inside: where, dylib = inside[0], app.read(inside[0])
    if dylib is not None:
        built = stale_check(dylib)
        if built.startswith('ERROR'): fail('6. built dylib', '%s: %s' % (where, built[6:]))
        else: ok('%s built from %s' % (where, built))

    print('Checked %d hook targets, %d fields, %d strings, %d queries, %s in %.1f s' % (
        n_checked, len(FIELDS) + 1 + len(IVAR_SIZES) + len(LAYOUTS), sum(map(len, strings.values())) +
        sum(map(len, EXPORTS.values())), len(current),
        where if dylib is not None else 'no dylib (patched IPA or --dylib)', time.monotonic() - t0))
    for audit in sorted(failures):
        print('\nFAIL %s' % audit)
        for msg in failures[audit]: print('  - ' + msg)
    if failures: sys.exit(1)
    print('PASS')


def stale_check(dylib):
    """The commit the dylib was built from (FREEMOTE_VERSION, "<version>+<hash>[-dirty]", shown in Settings), or
    'ERROR <why>' when it's unknown, was built from uncommitted changes, or the tweak's sources changed since."""
    try:
        m = MachO(dylib)
    except Exception: return 'ERROR not a Mach-O dylib'
    if struct.unpack_from('<I', m.d, 12)[0] != 6: return 'ERROR not a Mach-O dylib'  # MH_DYLIB
    if any(fileoff + filesize > len(m.d) for _, _, fileoff, filesize in m.segs): return 'ERROR it\'s truncated'
    # "Freemote 1.0.0+abc1234" (Settings) or "Freemote/1.0.0+abc1234" (User-Agent); no "+<hash>" without git. m.d is
    # the arm64 slice of a fat dylib.
    marker = re.search(rb'Freemote[ /]\d[\w.~]*(?:\+([0-9a-f]{7,40})(-dirty)?)?(?=\x00)', m.d)
    if not marker: return 'ERROR no "Freemote <version>+<commit>" build marker in it'
    if not marker.group(1): return 'ERROR built without git, so its source is unknown'
    h = marker.group(1).decode()
    if marker.group(2): return 'ERROR built from uncommitted changes on top of %s, so its source is unknown' % h
    def git(*args):
        try: return subprocess.run(['git', '-C', REPO] + list(args), capture_output=True, text=True)
        except OSError: return None
    if not git('--version'): return 'ERROR git isn\'t installed, so the build commit can\'t be compared'
    if git('rev-parse', '--git-dir').returncode: return 'ERROR %s isn\'t a git checkout' % REPO
    if git('rev-parse', '--verify', '--quiet', h + '^{commit}').returncode:
        return 'ERROR built from %s, which this clone doesn\'t have (git fetch?)' % h
    paths = ['src', 'Makefile']
    diff = git('diff', '--name-only', h, '--', *paths)
    # New files the Makefile's wildcards would build aren't in git diff until they're added
    untracked = git('ls-files', '--others', '--exclude-standard', '--', *paths)
    if diff.returncode or untracked.returncode: return 'ERROR git failed: ' + (diff.stderr or untracked.stderr).strip()
    changed = diff.stdout.split() + untracked.stdout.split()
    if changed: return 'ERROR built from %s, but these changed since: %s' % (h, ', '.join(changed))
    return h


def dylib_from_deb(path):
    """The Freemote.dylib inside a .deb (an ar archive with data.tar.*)."""
    with open(path, 'rb') as f: d = f.read()
    if not d.startswith(b'!<arch>\n'): sys.exit('ERROR: %s isn\'t a .deb (ar archive)' % path)
    o = 8
    try:
        while o + 60 <= len(d):
            name, field = d[o:o + 16].decode().strip(), d[o + 48:o + 58].strip()
            if not field.isdigit(): raise ValueError('%s has a bad size %r' % (name, field))  # a negative size would loop
            size = int(field)
            if o + 60 + size > len(d): raise ValueError('%s is cut short' % name)
            if name.startswith('data.tar'):
                with tarfile.open(fileobj=io.BytesIO(d[o + 60:o + 60 + size])) as t:
                    for m in t.getmembers():
                        if m.isfile() and os.path.basename(m.name) == 'Freemote.dylib':
                            return t.extractfile(m).read()
            o += 60 + size + (size & 1)
    except (ValueError, EOFError, OSError, lzma.LZMAError, zlib.error, tarfile.TarError) as e:  # OSError: bad gzip
        sys.exit('ERROR: %s is damaged: %s' % (path, e))
    sys.exit('ERROR: no Freemote.dylib in ' + path)


if __name__ == '__main__':
    main()
