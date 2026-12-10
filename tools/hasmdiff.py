# Compares named Hermes functions (and the closures they create, recursively) between two Twitch versions' main.jsbundle.
#   python -I tools/hasmdiff.py <old> <new> name1,name2,... [diff lines]
# old/new: Twitch.app folders, .ipa files, main.jsbundle files or .hasm disassemblies. Anything but a .hasm is
# disassembled with hbc-disassembler (`pip install hermes-dec`; on PATH, or set HBC_DISASSEMBLER), which takes about 5
# minutes per bundle; the result is cached in the temp folder by the bundle's hash.
# "strict" keeps operands (almost always differs: register and cache indices). "loose" is opcode names (Short/Long folded)
# and strings; it doesn't see object literal keys. Give a line count to print the loose diffs.
import difflib, hashlib, itertools, os, re, shutil, subprocess, sys, tempfile
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

# hermes-dec's function headers: plain, async and generator functions; a name can hold quotes
HDR = re.compile(r'^=> \[(?:Async |Generator )?[Ff]unction #(\d+) "(.*)" of (\d+) bytes\]')
# A string operand's comment, which hermes-dec writes with Python's repr (single or double quotes)
STRING = re.compile(r"""# String: ('(?:[^'\\]|\\.)*'|"(?:[^"\\]|\\.)*") \(""")


def hasm(path):
    """A .hasm path for path: itself, or a cached disassembly of its main.jsbundle."""
    if path.endswith('.hasm'): return path
    from twitchapp import TwitchApp, is_app
    if is_app(path):
        bundle = TwitchApp(path).read('main.jsbundle')
    else:
        with open(path, 'rb') as f: bundle = f.read()
    cache = os.path.join(tempfile.gettempdir(), 'freemote-hasm')
    os.makedirs(cache, exist_ok=True)
    digest = hashlib.sha256(bundle).hexdigest()[:16]
    out = os.path.join(cache, digest + '.hasm')
    if os.path.exists(out): return out
    tool = os.environ.get('HBC_DISASSEMBLER') or shutil.which('hbc-disassembler')
    if not tool: raise SystemExit('hbc-disassembler not found: pip install hermes-dec, or set HBC_DISASSEMBLER')
    if os.path.exists(tool): tool = os.path.abspath(tool)
    # Per-run names, so concurrent runs on the same bundle don't share files; the finished output is renamed in place
    made = []
    try:
        fd, src = tempfile.mkstemp(suffix='.jsbundle', dir=cache); made.append(src)
        with os.fdopen(fd, 'wb') as f: f.write(bundle)
        fd, part = tempfile.mkstemp(suffix='.hasm.part', dir=cache); made.append(part)
        os.close(fd)
        print('Disassembling %s (about 5 minutes) into %s' % (path, out), file=sys.stderr)
        subprocess.run([tool, src, part], check=True, stdout=subprocess.DEVNULL)
        os.replace(part, out)
    finally:
        for f in made:
            if os.path.exists(f): os.remove(f)
    return out


def load(path):
    funcs, names = {}, {}
    cur = None
    with open(path, encoding='utf-8', errors='replace') as f:
        for line in f:
            if line.startswith('=> ['):
                m = HDR.match(line)
                if not m: cur = None; continue  # not a function header: its lines aren't attributed to the one before
                cur = int(m.group(1)); funcs[cur] = []
                names.setdefault(m.group(2), []).append(cur)
            elif cur is not None and line.startswith('==> '):
                funcs[cur].append(line[14:].rstrip('\n'))
    return funcs, names


def norm(line, loose):
    fid = re.search(r'function_id: (\d+)', re.split(r'\s+# ', line, 1)[0])  # an operand, not text in a string comment
    s = STRING.search(line)
    op = re.sub(r'(Short|Long)>', '>', line.split(':', 1)[0])
    if loose:
        out = op + (' ' + s.group(1) if s else '')
    else:
        out = re.sub(r'\s+# .*$', '', line)
        out = re.sub(r'(string_id|function_id|bigint_id): \d+', r'\1', out)
        out = re.sub(r'Addr(8|32): -?\d+', 'Addr', out)
        if s: out += ' ' + s.group(1)
    return out, int(fid.group(1)) if fid else None


INLINE_LIMIT = 200000  # lines; a closure made twice per level would otherwise double the output at every level
DEPTH_LIMIT = 200  # nested closures; deeper would overflow Python's stack
NOT_INLINED = '{<not inlined: '


def body(funcs, fid, loose, seen=None, left=None, depth=0):
    """fid's normalized lines with every closure it creates inlined (seen holds the active stack and stops recursion).
    Past INLINE_LIMIT lines in all or DEPTH_LIMIT levels, closures are no longer inlined, so a comparison of such bodies
    is incomplete."""
    seen = seen if seen is not None else set()
    left = left if left is not None else [INLINE_LIMIT]
    if fid in seen: return ['<rec>']
    seen.add(fid)
    out = []
    for line in funcs.get(fid, []):
        n, child = norm(line, loose)
        out.append(n); left[0] -= 1
        if child is not None:
            if left[0] <= 0: out.append(NOT_INLINED + 'over %d lines>}' % INLINE_LIMIT)
            elif depth >= DEPTH_LIMIT: out.append(NOT_INLINED + 'over %d deep>}' % DEPTH_LIMIT)
            else: out.append('{'); out += body(funcs, child, loose, seen, left, depth + 1); out.append('}')
    seen.discard(fid)  # only the active stack counts, so a closure made twice isn't marked <rec>
    return out


if __name__ == '__main__':
    old, new = load(hasm(sys.argv[1])), load(hasm(sys.argv[2]))
    wanted = sys.argv[3].split(',')
    for name in wanted:
        a, b = old[1].get(name, []), new[1].get(name, [])
        res = []
        for loose in (False, True):
            sa = sorted('\n'.join(body(old[0], f, loose)) for f in a)
            sb = sorted('\n'.join(body(new[0], f, loose)) for f in b)
            cut = any(NOT_INLINED in t for t in sa + sb)  # equal up to where inlining stopped, which proves nothing
            res.append('DIFF' if sa != sb else 'truncated' if cut else 'same')
        print('%-28s old %d new %d  strict %s  loose %s' % (name, len(a), len(b), res[0], res[1]))
    if len(sys.argv) > 4:
        for name in wanted:
            # Equal bodies are paired off first, so a reordering doesn't show as changes. What's left is paired in order; a
            # function only in one version is compared against an empty body, so it shows as added or removed.
            fas, fbs = list(old[1].get(name, [])), list(new[1].get(name, []))
            for fa in list(fas):
                same = next((fb for fb in fbs if body(old[0], fa, True) == body(new[0], fb, True)), None)
                if same is not None: fas.remove(fa); fbs.remove(same)
            for fa, fb in itertools.zip_longest(fas, fbs):
                diff = list(difflib.unified_diff(body(old[0], fa, True) if fa is not None else [],
                                                 body(new[0], fb, True) if fb is not None else [], lineterm='', n=2))
                if diff:
                    print('=====', name, fa, fb); print('\n'.join(diff[:int(sys.argv[4])]))
