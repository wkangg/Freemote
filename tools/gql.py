# Compares every GQL operation/fragment (cut at its matching brace) between two Twitch versions.
#   python -I tools/gql.py <old> <new> [name1,name2,...]
# old/new: Twitch.app folders or .ipa files (compares the native TwitchGraphQLAPI documents and main.jsbundle's
# separately), or two single files (binaries or main.jsbundles). Prints CHANGED / ONLY old / ONLY new; with names, only
# those, plus "same" and the old and new text. Many changed hits without names are error-message prose, not GQL.
import os, re, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

# Any whitespace between the keyword and the name; the name is followed by ( or { (operations) or "on" (fragments)
OPERATION = re.compile(rb'(query|mutation|subscription|fragment)\s+([A-Za-z_][A-Za-z0-9_]*)(?=\s*[({]|\s+on\s)')


def names(data):
    """'query Name' keys of every GQL operation/fragment in the bytes."""
    return {m.group(1).decode() + ' ' + m.group(2).decode() for m in OPERATION.finditer(data)}


def read(path):
    with open(path, 'rb') as f: return f.read()


def docs(data):
    out = {}
    for m in OPERATION.finditer(data):
        i = data.find(b'{', m.start())
        if i < 0: continue
        depth = 0
        for j in range(i, min(len(data), i + 200000)):
            c = data[j]
            if c == 123: depth += 1
            elif c == 125:
                depth -= 1
                if depth == 0: break
        out.setdefault(m.group(1).decode() + ' ' + m.group(2).decode(), set()).add(data[m.start():j + 1])
    return out


def compare(label, a, b, want):
    a, b = docs(a), docs(b)
    print('== %s: %d docs in old, %d in new' % (label, len(a), len(b)))
    for k in sorted(set(a) | set(b)):
        if want and not any(w in k for w in want): continue
        if a.get(k) != b.get(k):
            print('CHANGED' if k in a and k in b else 'ONLY ' + ('old' if k in a else 'new'), k)
            if want:
                print('  old:', [t.decode('utf-8', 'replace') for t in a.get(k, ())])
                print('  new:', [t.decode('utf-8', 'replace') for t in b.get(k, ())])
        elif want:
            print('same', k)


if __name__ == '__main__':
    from twitchapp import TwitchApp, is_app
    old, new = sys.argv[1], sys.argv[2]
    want = sys.argv[3].split(',') if len(sys.argv) > 3 else None
    if is_app(old) and is_app(new):
        old, new = TwitchApp(old), TwitchApp(new)
        compare('native (TwitchGraphQLAPI)', old.binary('TwitchGraphQLAPI'), new.binary('TwitchGraphQLAPI'), want)
        compare('React Native (main.jsbundle)', old.read('main.jsbundle'), new.read('main.jsbundle'), want)
    else:
        compare(os.path.basename(new), read(old), read(new), want)
