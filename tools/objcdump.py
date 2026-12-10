# Dumps ObjC classes, ivars and methods (Swift classes included) to JSON, for diffing two versions.
#   python -I tools/objcdump.py <Mach-O> <out.json>
#   python -I tools/objcdump.py <Twitch.app or .ipa> <out.json> [image: Twitch (default), TwitchKit, React, ...]
# Only @objc-visible methods appear. No method type encodings, protocols or properties.
import json, os, struct, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

def u32(b, o): return struct.unpack_from('<I', b, o)[0]
def i32(b, o): return struct.unpack_from('<i', b, o)[0]
def u64(b, o): return struct.unpack_from('<Q', b, o)[0]

# What's read from each load command decoded: segment (with its sections checked too), LC_ENCRYPTION_INFO_64,
# LC_DYLD_CHAINED_FIXUPS, LC_DYLD_EXPORTS_TRIE, LC_DYLD_INFO(_ONLY)
MIN_SIZE = {0x19: 72, 0x2C: 24, 0x80000034: 16, 0x80000033: 16, 0x22: 48, 0x80000022: 48}


class MachO:
    def __init__(self, path):
        """path: a file path, or the binary's bytes."""
        if isinstance(path, (bytes, bytearray)): d = path
        else:
            with open(path, 'rb') as f: d = f.read()
        if len(d) < 32: raise ValueError('not a Mach-O (%d bytes)' % len(d))
        magic = struct.unpack_from('>I', d, 0)[0]
        if magic == 0xCAFEBABE:
            n = struct.unpack_from('>I', d, 4)[0]
            for i in range(n):
                cpu, sub, off, size, al = struct.unpack_from('>IIIII', d, 8 + i * 20)
                if cpu == 0x0100000C and sub & 0xFF != 2:  # arm64, not arm64e
                    d = d[off:off + size]
                    break
        self.d = d
        if len(d) < 32 or u32(d, 0) != 0xFEEDFACF: raise ValueError('not a 64-bit Mach-O (or no arm64 slice)')
        if u32(d, 4) != 0x0100000C: raise ValueError('not an arm64 Mach-O (cputype %#x)' % u32(d, 4))
        if u32(d, 8) & 0xFF == 2: raise ValueError('arm64e Mach-O: its authenticated pointers aren\'t decoded')
        ncmds = u32(d, 16)
        o = 32
        self.segs = []
        self.sects = {}
        self.base = None
        self.imports = []
        self.cryptid = None
        self.export_trie = None  # (file offset, size)
        end = 32 + u32(d, 20)  # sizeofcmds
        if end > len(d): raise ValueError('load commands past the end of the file')
        for _ in range(ncmds):
            cmd, size = u32(d, o), u32(d, o + 4)
            if size < max(8, MIN_SIZE.get(cmd, 0)) or o + size > end or cmd == 0x19 and size < 72 + u32(d, o + 64) * 80:
                raise ValueError('load command %#x at %#x has a bad size (%d)' % (cmd, o, size))
            if cmd == 0x19:
                name = d[o + 8:o + 24].rstrip(b'\0').decode()
                vmaddr, vmsize, fileoff, filesize = struct.unpack_from('<QQQQ', d, o + 24)
                # off() maps addresses through these, so a segment past the end of the file would let every reader
                # walk off it (and a section past its segment's file data, likewise)
                if fileoff + filesize > len(d): raise ValueError('segment %s runs past the end of the file' % name)
                self.segs.append((vmaddr, vmsize, fileoff, filesize))
                if name == '__TEXT': self.base = vmaddr
                nsects = u32(d, o + 64)
                for s in range(nsects):
                    so = o + 72 + s * 80
                    sn = d[so:so + 16].rstrip(b'\0').decode()
                    sg = d[so + 16:so + 32].rstrip(b'\0').decode()
                    addr, ssize = struct.unpack_from('<QQ', d, so + 32)
                    zerofill = u32(d, so + 64) & 0xFF in (0x1, 0xC, 0x12)  # S_ZEROFILL, S_GB_ZEROFILL, S_THREAD_LOCAL_ZEROFILL
                    if ssize and not zerofill and not vmaddr <= addr <= addr + ssize <= vmaddr + filesize:
                        raise ValueError('section %s,%s runs past its segment\'s data in the file' % (sg, sn))
                    self.sects[(sg, sn)] = (addr, ssize)
            elif cmd == 0x80000034:
                self.parse_fixups(u32(d, o + 8))
            elif cmd == 0x2C:
                self.cryptid = u32(d, o + 16)
            elif cmd == 0x80000033:  # LC_DYLD_EXPORTS_TRIE
                self.export_trie = (u32(d, o + 8), u32(d, o + 12))
            elif cmd in (0x22, 0x80000022) and u32(d, o + 44):  # LC_DYLD_INFO(_ONLY)
                self.export_trie = (u32(d, o + 40), u32(d, o + 44))
            o += size

    def exports(self, name):
        """Whether the symbol (e.g. '_RCTGetLogFunction') is in the export trie. Reads stay inside the trie (IndexError past
        it), and a terminal has to fit in it too."""
        if not self.export_trie: return False
        start, size = self.export_trie
        d, start = self.d[start:start + size], 0
        def uleb(o):
            v = shift = 0
            while True:
                b = d[o]; o += 1
                v |= (b & 0x7F) << shift; shift += 7
                if b < 0x80: return v, o
        want, i, node = name.encode(), 0, start
        for _ in range(len(want) + 1):  # each edge takes at least one character
            info, o = uleb(node)
            if o + info > len(d): raise IndexError('export trie terminal past its end')
            if i == len(want): return info > 0
            o += info
            count, o = d[o], o + 1
            for _ in range(count):
                e = d.index(b'\0', o)
                edge = d[o:e]
                child, o = uleb(e + 1)
                if edge and want.startswith(edge, i):
                    i, node = i + len(edge), start + child
                    break
            else: return False
            if node >= start + size: return False
        return False

    def parse_fixups(self, off):
        d = self.d
        imports_off, symbols_off, count, fmt = u32(d, off + 8), u32(d, off + 12), u32(d, off + 16), u32(d, off + 20)
        for i in range(count):
            if fmt == 1:
                v = u32(d, off + imports_off + i * 4); name_off = v >> 9
            elif fmt == 2:  # DYLD_CHAINED_IMPORT_ADDEND: name offset in the first word, then a 32-bit addend
                v = u32(d, off + imports_off + i * 8); name_off = v >> 9
            else:
                v = u64(d, off + imports_off + i * 16); name_off = u32(d, off + imports_off + i * 16 + 4)
            s = off + symbols_off + name_off
            self.imports.append(d[s:d.index(b'\0', s)].decode())

    def off(self, addr):
        for vm, vs, fo, fs in self.segs:
            if vm <= addr < vm + fs: return fo + addr - vm
        return None

    def ptr(self, addr):
        o = self.off(addr)
        if o is None: return None
        v = u64(self.d, o)
        if v >> 63:
            return ('bind', self.imports[v & 0xFFFFFF] if (v & 0xFFFFFF) < len(self.imports) else '?')
        t = v & 0xFFFFFFFFF
        if t and t < self.base: t += self.base
        return t

    def cstr(self, addr):
        if not isinstance(addr, int): return None
        o = self.off(addr)
        if o is None: return None
        return self.d[o:self.d.index(b'\0', o)].decode('utf-8', 'replace')

    def list_header(self, addr, es_min, es_mask=0xFFFFFFFF):
        """(flags, count) of a method or ivar list, after checking its entries are all in the file."""
        o = self.off(addr)
        if o is None: raise ValueError('list at %#x isn\'t in the file' % addr)
        ef, n = u32(self.d, o), u32(self.d, o + 4)
        relative = es_min == 24 and ef & 0x80000000  # a relative method list: 12-byte entries of offsets
        es = ef & es_mask
        last = self.off(addr + 8 + n * es - 1) if n else 0
        if es < (12 if relative else es_min) or relative and es != 12 or n > 0x10000 or last is None or last >= len(self.d):
            raise ValueError('damaged list at %#x (entry size %d, %d entries)' % (addr, es, n))
        return ef, n

    def methods(self, addr):
        if not isinstance(addr, int) or not addr: return []
        ef, n = self.list_header(addr, 24, 0xFFFC)
        out = []
        if ef & 0x80000000:
            for i in range(n):
                e = addr + 8 + i * 12
                ref = e + i32(self.d, self.off(e))
                if ef & 0x40000000:  # selectors are direct
                    out.append(self.cstr(ref))
                else:
                    out.append(self.cstr(self.ptr(ref)))
        else:
            es = ef & 0xFFFC
            for i in range(n):
                out.append(self.cstr(self.ptr(addr + 8 + i * es)))
        return out

    def ivars(self, addr):
        if not isinstance(addr, int) or not addr: return []
        es, n = self.list_header(addr, 32)
        return [self.cstr(self.ptr(addr + 8 + i * es + 8)) for i in range(n)]

    def ivar_layout(self, addr):
        """{name: [offset, size]} from the ivar list. The offset is None when the runtime computes it (its variable is
        zero-filled, e.g. after a resilient type such as Foundation's Date), and so is a size of 0."""
        if not isinstance(addr, int) or not addr: return {}
        es, n = self.list_header(addr, 32)
        out = {}
        for i in range(n):
            e = addr + 8 + i * es
            var, eo = self.ptr(e), self.off(e)
            vo = self.off(var) if isinstance(var, int) else None
            out[self.cstr(self.ptr(e + 8))] = [(u32(self.d, vo) or None) if vo is not None else None, u32(self.d, eo + 28) or None]  # isa is at 0
        return out

    def cls(self, addr):
        name_of = lambda a: a[1].replace('_OBJC_CLASS_$_', '') if isinstance(a, tuple) else (self.ro(a) or {}).get('name')
        isa = self.ptr(addr)
        sup = self.ptr(addr + 8)
        ro = self.ro(addr) or {}
        meta = self.ro(isa) if isinstance(isa, int) else {}
        return {'name': ro.get('name'), 'super': name_of(sup) if sup else None,
                'ivars': ro.get('ivars', []), 'ivarLayout': ro.get('ivarLayout', {}),
                'methods': ro.get('methods', []), 'classMethods': (meta or {}).get('methods', [])}

    def ro(self, addr):
        if not isinstance(addr, int): return None
        data = self.ptr(addr + 32)
        if not isinstance(data, int): return None
        data &= ~7
        o = self.off(data)
        if o is None: return None
        return {'name': self.cstr(self.ptr(data + 24)), 'methods': self.methods(self.ptr(data + 32)),
                'ivars': self.ivars(self.ptr(data + 48)), 'ivarLayout': self.ivar_layout(self.ptr(data + 48))}

    def section(self, key):
        """(address, size) of a section that's in the file in full."""
        a, s = self.sects[key]
        last = self.off(a + s - 1) if s else 0
        if last is None or last >= len(self.d): raise ValueError('%s,%s runs past the end of the file' % key)
        return a, s

    def classes(self):
        out = []
        for key in (('__DATA', '__objc_classlist'), ('__DATA_CONST', '__objc_classlist')):
            if key in self.sects:
                a, s = self.section(key)
                for i in range(s // 8):
                    try: c = self.ptr(a + i * 8)
                    except Exception as e:  # a truncated list: reported like a damaged class
                        out.append({'name': None, 'error': 'class list entry at %#x: %s' % (a + i * 8, e or type(e).__name__),
                                    'super': None, 'ivars': [], 'methods': [], 'classMethods': []})
                        continue
                    if not isinstance(c, int) or self.off(c) is None:
                        out.append({'name': None, 'error': 'class list entry at %#x points outside the file' % (a + i * 8),
                                    'super': None, 'ivars': [], 'methods': [], 'classMethods': []})
                        continue
                    if isinstance(c, int):
                        try: out.append(self.cls(c))
                        except Exception as e:  # read only the name: ro() would hit the same damaged list again
                            try: name = self.cstr(self.ptr((self.ptr(c + 32) & ~7) + 24))
                            except Exception: name = None
                            out.append({'name': name, 'error': str(e) or type(e).__name__, 'super': None,
                                        'ivars': [], 'methods': [], 'classMethods': []})
        cats = []
        for key in (('__DATA', '__objc_catlist'), ('__DATA_CONST', '__objc_catlist')):
            if key in self.sects:
                a, s = self.section(key)
                for i in range(s // 8):
                    cat = {'category': None, 'class': None, 'methods': [], 'classMethods': []}
                    try:
                        c = self.ptr(a + i * 8)
                        cat['category'] = self.cstr(self.ptr(c))
                        cl = self.ptr(c + 8)
                        if cl == ('bind', '?'): raise ValueError('its class is an import that doesn\'t exist')
                        cat['class'] = cl[1] if isinstance(cl, tuple) else (self.ro(cl) or {}).get('name')
                        if not cat['class'] and cl:  # a null class (weak-linked, missing) is skipped by the runtime too
                            raise ValueError('its class at %s can\'t be resolved' % (hex(cl) if isinstance(cl, int) else cl))
                        cat['methods'] = self.methods(self.ptr(c + 16))
                        cat['classMethods'] = self.methods(self.ptr(c + 24))
                    except Exception as e:  # kept with what was read, so the dump and check.py show it
                        cat.update(methods=[], classMethods=[], error='category at %#x: %s' % (a + i * 8, e or type(e).__name__))
                    cats.append(cat)
        return out, cats

if __name__ == '__main__':
    if len(sys.argv) not in (3, 4): sys.exit('usage: python -I tools/objcdump.py <binary, .app or .ipa> <output.json> [image]')
    from twitchapp import TwitchApp, is_app
    src = sys.argv[1]
    try:
        m = MachO(TwitchApp(src).binary(sys.argv[3] if len(sys.argv) > 3 else 'Twitch') if is_app(src) else src)
        cl, cats = m.classes()
    except (OSError, ValueError, IndexError, KeyError, TypeError, struct.error) as e: sys.exit('%s: %s' % (src, e or type(e).__name__))
    with open(sys.argv[2], 'w') as f:
        json.dump({'cryptid': m.cryptid, 'classes': cl, 'categories': cats}, f, indent=0)
    print(sys.argv[1], 'cryptid', m.cryptid, 'classes', len(cl), 'cats', len(cats))
