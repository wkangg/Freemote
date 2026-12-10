# Swift stored-property types, from __swift5_fieldmd.
#   python -I tools/fields.py <Twitch.app or .ipa> <image> <part of a type name | field1,field2,...> [min matches]
# image is Twitch (the main binary) or a framework name (TwitchKit, TwitchCore, ...). With a comma (one field: "name,"),
# prints every type that has at least <min matches> (default 1) of the fields; otherwise every type whose name contains
# the text. Types are mangled, with <Module.Type> for a reference to a type in the same image (nested types include
# their parents: <TwitchKit.TWChatMessage.MessageID>) and the mangled name for one in another image:
#   ...Sg = Optional (nil is safe), <Name> without Sg = non-optional, _p = existential (never object_setIvar it), Sb = Bool
import os, struct, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from objcdump import MachO, i32, u32


def context_name(m, addr):
    """Module.Type.Nested for a type's context descriptor, following its parents (a relative, indirectable pointer at +4).
    Contexts without a name (extensions, anonymous) show as '?'."""
    try:
        names = []
        for _ in range(16):
            kind = u32(m.d, m.off(addr)) & 0x1F
            names.append(m.cstr(addr + 8 + i32(m.d, m.off(addr) + 8)) if kind in (0, 16, 17, 18) else '?')
            v = i32(m.d, m.off(addr) + 4)
            if kind == 0 or not v: break  # a module is the root
            addr = addr + 4 + (v & ~1)
            if v & 1: addr = m.ptr(addr)
            if not isinstance(addr, int): names.append('?'); break
        return '.'.join(reversed(names))
    except Exception:
        return '?'


def mangled(m, addr):
    """The mangled type at addr, with symbolic references replaced by <Name> (<?> if unresolved)."""
    d, o, out = m.d, m.off(addr), ''
    while d[o]:
        b = d[o]
        if 1 <= b <= 0x17:
            target = addr + (o - m.off(addr)) + 1 + i32(d, o + 1)
            if b == 2: target = m.ptr(target)  # indirect: a pointer to the descriptor
            if isinstance(target, tuple):  # bound to another image: its descriptor symbol, e.g. _$s10Foundation4DateVMn
                sym = target[1]
                out += '<%s>' % (sym[3:-2] if sym.startswith('_$s') and sym.endswith('Mn') else sym)
            else:
                out += '<%s>' % (context_name(m, target) if b in (1, 2) and isinstance(target, int) else '?')
            o += 5; continue
        if 0x18 <= b <= 0x1f: out += '<?>'; o += 9; continue
        out += chr(b); o += 1
    return out


def typed_records(m):
    """Yields (type name, [(field name, mangled type)]) for every type with field metadata."""
    d = m.d
    if ('__TEXT', '__swift5_fieldmd') not in m.sects: raise ValueError('no __swift5_fieldmd section')
    a, s = m.sects[('__TEXT', '__swift5_fieldmd')]
    p = a
    while p < a + s:
        o = m.off(p)
        tref = i32(d, o)
        rsz, nf = struct.unpack_from('<HI', d, o + 10)
        if rsz < 12 or p + 16 + nf * rsz > a + s: raise ValueError('bad field record at %#x' % p)
        fields = []
        for i in range(nf):
            fo = p + 16 + i * rsz; ff = m.off(fo)
            tn = i32(d, ff + 4); nn = i32(d, ff + 8)
            fields.append((m.cstr(fo + 8 + nn) if nn else '', mangled(m, fo + 4 + tn) if tn else ''))
        yield (mangled(m, p + tref) if tref else ''), fields
        p += 16 + nf * rsz


if __name__ == '__main__':
    from twitchapp import TwitchApp
    m = MachO(TwitchApp(sys.argv[1]).binary(sys.argv[2]))
    query, least = sys.argv[3], int(sys.argv[4]) if len(sys.argv) > 4 else 1
    want = set(query.split(',')) - {''} if ',' in query else None
    for name, fields in typed_records(m):
        if want is not None and len(want & {n for n, _ in fields}) < least: continue
        if want is None and query not in name: continue
        print('---', name)
        for n, t in fields: print('  ', n, ':', t)
