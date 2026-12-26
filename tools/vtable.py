# Runs Tweak.x's hookEmoteSizes checks statically on the main binary. If both MessageString and ChatMessageString still
# have the sizeOfImageAttachmentAtCharacterIndex: ObjC thunk (31.x), each must call one of its class's vtable entries;
# if only one has it, the hook doesn't install. Otherwise imageSizeVTableEntries: MessageString's vtable (offset, size,
# entry kinds), entry 23 = sizeOfImageAttachment(at:) still holding its own impl, ChatMessageString overriding it, and
# fontAtCharacterIndex:'s ObjC thunk still calling entry 28.
#   python -I tools/vtable.py <Twitch.app or .ipa>      (exits 1 if the emote size hook wouldn't install)
# Diff two versions' output with addresses stripped: sed -E 's/0x[0-9a-f]+//g'
import os, struct, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from objcdump import MachO, u32, i32

# Keep in sync with Tweak.x (these) and src/Swift/FMSwift.m (the class metadata layout below)
VTABLE_OFFSET, VTABLE_SIZE, IMAGE_SIZE_INDEX, FONT_INDEX = 21, 39, 23, 28


def check(m):
    """(ok, lines): whether the hook would find sizeOfImageAttachment(at:), and the details."""
    d, out = m.d, []

    def rel(addr, indirectable=False):
        v = i32(d, m.off(addr))
        if not v: return None
        t = addr + (v & ~1 if indirectable else v)
        return m.ptr(t) if indirectable and v & 1 else t

    classes = {}
    for key in (('__DATA', '__objc_classlist'), ('__DATA_CONST', '__objc_classlist')):
        if key not in m.sects: continue
        a, s = m.sects[key]
        for i in range(s // 8):
            c = m.ptr(a + i * 8)
            try: name = m.cstr(m.ptr((m.ptr(c + 32) & ~7) + 24)) if isinstance(c, int) else None  # the name only
            except Exception: continue
            if name in ('_TtC6Twitch13MessageString', '_TtC6Twitch17ChatMessageString'):
                classes[name] = c
    ms, cms = classes.get('_TtC6Twitch13MessageString'), classes.get('_TtC6Twitch17ChatMessageString')
    if not ms or not cms:
        return False, ['MessageString or ChatMessageString is missing']

    def tables(c):
        data = m.ptr(c + 32)
        if not isinstance(data, int) or not data & 2: return None  # not a Swift class
        desc = m.ptr(c + 64)
        flags = u32(d, m.off(desc)); cf = flags >> 16
        if flags & 0x1F != 16 or flags & 0x80: return None  # not a class, or generic
        t = desc + 44 + (4 if cf & 0x2000 else 0) + (12 if cf & 3 == 1 else 4 if cf & 3 == 2 else 0)
        vt = ov = None
        if cf & 0x8000:
            vt = t; t += 8 + u32(d, m.off(vt) + 4) * 8
        if cf & 0x4000: ov = t
        return vt, ov

    def imp_of(c, sel):
        """class_getInstanceMethod's IMP: c's own methods, then its superclasses' (in this image)."""
        for _ in range(16):
            if not isinstance(c, int) or not c: return None
            ml = m.ptr((m.ptr(c + 32) & ~7) + 32)
            if isinstance(ml, int) and ml:
                ef, n = m.list_header(ml, 24, 0xFFFC)  # raises ValueError on a damaged list
                for i in range(n):
                    if ef & 0x80000000:  # relative: 12-byte entries
                        e = ml + 8 + i * 12
                        ref = e + i32(d, m.off(e))
                        if (m.cstr(ref) if ef & 0x40000000 else m.cstr(m.ptr(ref))) == sel:
                            return e + 8 + i32(d, m.off(e + 8))
                    else:  # absolute: {sel, types, imp} pointers
                        e = ml + 8 + i * (ef & 0xFFFC)
                        if m.cstr(m.ptr(e)) == sel: return m.ptr(e + 16)
            c = m.ptr(c + 8)
        return None

    def thunk_entry(c, sel):
        """swiftMethodEntry: the vtable entry (counted from the class's first member) of the first of sel's thunk's calls
        (up to ret) that's one of c's members (from metadata + 80); None if it has no such thunk or call."""
        if not m.ptr(c + 32) & 2: return None  # not a Swift class: swiftMethodEntry gives up too
        imp = imp_of(c, sel)
        if not imp: return None
        o = m.off(c)
        count = max(0, u32(d, o + 56) - u32(d, o + 60) - 80) // 8
        if count > 4096: raise ValueError('class metadata at %#x has %d members' % (c, count))
        members = [m.ptr(c + 80 + j * 8) for j in range(count)]
        fo = m.off(imp)
        for k in range(16):
            ins = u32(d, fo + 4 * k)
            if ins == 0xD65F03C0: break  # ret
            if ins & 0xFC000000 == 0x94000000:  # bl
                target = imp + 4 * k + 4 * (((ins & 0x3FFFFFF) ^ 0x2000000) - 0x2000000)
                if target in members: return members.index(target)
        return None

    ok = True
    def expect(cond, text):
        nonlocal ok
        ok &= bool(cond)
        out.append('%-4s %s' % ('OK' if cond else 'BAD', text))

    # The ObjC thunks first, as hookEmoteSizes does: it falls back to the vtable only when neither thunk gives an entry
    sel = 'sizeOfImageAttachmentAtCharacterIndex:'
    entries = [thunk_entry(c, sel) for c in (ms, cms)]  # None without a thunk (inherited ones count, as at runtime)
    if any(e is not None for e in entries):
        for e, name in zip(entries, ('MessageString', 'ChatMessageString')):
            expect(e is not None, '%s\'s %s thunk calls one of its vtable entries (found %s)' % (name, sel, e))
        return ok, out

    for name, c in (('MessageString', ms), ('ChatMessageString', cms)):
        o = m.off(c)
        out.append('     %s %#x classSize %d addressPoint %d' % (name, c, u32(d, o + 56), u32(d, o + 60)))
    expect(m.ptr(cms + 8) == ms, 'ChatMessageString is a subclass of MessageString')
    t, ct = tables(ms), tables(cms)
    expect(t and t[0] and ct and ct[1], 'both are non-generic Swift classes, MessageString has a vtable, ChatMessageString overrides')
    if not ok: return ok, out
    vt, cov = t[0], ct[1]
    off, size = u32(d, m.off(vt)), u32(d, m.off(vt) + 4)
    expect((off, size) == (VTABLE_OFFSET, VTABLE_SIZE), 'vtable at word %d with %d entries (expected %d, %d)' % (off, size, VTABLE_OFFSET, VTABLE_SIZE))
    if size > 512: return ok, out  # damaged; a real shape change still gets its entries listed below to diff
    kinds = []
    for i in range(size):
        md = vt + 8 + i * 8
        fl, impl = u32(d, m.off(md)), rel(md + 4)
        slot = m.ptr(ms + (off + i) * 8)
        kinds.append('%x' % fl)
        mark = '  <= sizeOfImageAttachment(at:)' if i == IMAGE_SIZE_INDEX else '  <= font' if i == FONT_INDEX else ''
        out.append('       %2d flags %#06x impl %s%s%s' % (i, fl, hex(impl) if impl else '-', ' (in slot)' if impl and slot == impl else '', mark))
    out.append('     entry kinds: ' + ' '.join(kinds))
    if not ok: return ok, out  # the indexes below would test the wrong methods
    for c, name in ((ms, 'MessageString'), (cms, 'ChatMessageString')):
        o = m.off(c)
        expect((off + IMAGE_SIZE_INDEX + 1) * 8 <= u32(d, o + 56) - u32(d, o + 60), 'entry %d is inside %s\'s metadata' % (IMAGE_SIZE_INDEX, name))
    if size <= max(IMAGE_SIZE_INDEX, FONT_INDEX): return False, out
    img = vt + 8 + IMAGE_SIZE_INDEX * 8
    expect(u32(d, m.off(img)) == 0x10 and m.ptr(ms + (off + IMAGE_SIZE_INDEX) * 8) == rel(img + 4),
           'entry %d is an instance method holding its own impl' % IMAGE_SIZE_INDEX)
    n = u32(d, m.off(cov))
    expect(n <= 64, 'ChatMessageString has %d overrides (Tweak.x gives up above 64)' % n)
    if n > 64: return False, out
    overridden = []
    found = False
    for i in range(n):
        e = cov + 4 + i * 12
        meth, impl = rel(e + 4, True), rel(e + 8)
        if isinstance(meth, int) and vt + 8 <= meth < vt + 8 + size * 8:
            overridden.append((meth - vt - 8) // 8)
        found |= meth == img and m.ptr(cms + (off + IMAGE_SIZE_INDEX) * 8) == impl
    out.append('     ChatMessageString overrides entries %s' % ', '.join(map(str, overridden)))
    expect(found, 'ChatMessageString overrides entry %d and holds that override' % IMAGE_SIZE_INDEX)
    entry = thunk_entry(ms, 'fontAtCharacterIndex:')
    if entry is not None: entry += 10 - off  # members start at word 10
    expect(entry == FONT_INDEX, 'fontAtCharacterIndex:\'s thunk calls entry %d (found %s)' % (FONT_INDEX, entry))
    return ok, out


if __name__ == '__main__':
    from twitchapp import TwitchApp
    try: ok, lines = check(MachO(TwitchApp(sys.argv[1]).binary('Twitch')))
    except (ValueError, IndexError, TypeError, struct.error) as e: sys.exit('ERROR: Twitch\'s Swift metadata can\'t be read: %r' % e)
    print('\n'.join(lines))
    sys.exit(0 if ok else 1)
