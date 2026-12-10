# Reads files from a Twitch build: an unzipped Payload/Twitch.app (or the folder holding Payload), or the .ipa itself.
import glob, lzma, os, plistlib, zipfile, zlib


class TwitchApp:
    def __init__(self, path):
        path = path.rstrip('/\\') or path
        self.path = path
        self.zip = None
        if os.path.isfile(path) and zipfile.is_zipfile(path):
            try: self.zip = zipfile.ZipFile(path)
            except (zipfile.BadZipFile, OSError, ValueError) as e: raise SystemExit('%s: the .ipa is damaged: %s' % (path, e))
            apps = {n.split('/')[1] for n in self.zip.namelist() if n.startswith('Payload/') and n.count('/') > 1}
            apps = [a for a in apps if a.endswith('.app')]
            if len(apps) != 1: raise SystemExit('%s: expected one Payload/*.app, found %s' % (path, apps or 'none'))
            self.root = 'Payload/%s/' % apps[0]
            self.names = {n[len(self.root):] for n in self.zip.namelist() if n.startswith(self.root)}
        else:
            if not path.endswith('.app'):
                found = glob.glob(os.path.join(glob.escape(path), 'Payload', '*.app')) or glob.glob(os.path.join(glob.escape(path), '*.app'))
                if len(found) != 1: raise SystemExit('%s: not an .ipa, a .app folder, Payload/ or a folder holding it' % path)
                path = found[0]
            if not os.path.isdir(path): raise SystemExit('%s: not found' % path)
            self.root = path

    def exists(self, rel):
        return rel in self.names if self.zip else os.path.exists(os.path.join(self.root, rel))

    def read(self, rel):
        try:
            if self.zip: return self.zip.read(self.root + rel)
            with open(os.path.join(self.root, rel), 'rb') as f: return f.read()
        # NotImplementedError: an unsupported compression method; RuntimeError: an encrypted member; ValueError: a
        # member name that isn't valid UTF-8
        except (KeyError, OSError, EOFError, ValueError, NotImplementedError, RuntimeError, zipfile.BadZipFile,
                zlib.error, lzma.LZMAError):
            raise SystemExit('%s: %s is missing or damaged in the app (did Twitch move it?)' % (self.path, rel))

    def list(self):
        """Every file's path relative to the .app, with / separators."""
        if self.zip: return sorted(self.names)
        return sorted(os.path.relpath(os.path.join(d, f), self.root).replace(os.sep, '/')
                      for d, _, fs in os.walk(self.root) for f in fs)

    def frameworks(self):
        if self.zip:
            return sorted({n.split('/')[1][:-len('.framework')] for n in self.names
                           if n.startswith('Frameworks/') and n.split('/')[1].endswith('.framework')})
        return sorted(os.path.basename(p)[:-len('.framework')] for p in glob.glob(os.path.join(glob.escape(self.root), 'Frameworks', '*.framework')))

    def binary_path(self, image):
        """'Twitch' is the main binary; anything else is a framework. A name ending in '_' matches the first framework
        starting with it (Apollo_<hash>_PackageProduct changes with the build)."""
        if image == 'Twitch': return 'Twitch'
        if image.endswith('_'):
            image = next((f for f in self.frameworks() if f.startswith(image)), image)
        return 'Frameworks/%s.framework/%s' % (image, image)

    def binary(self, image):
        return self.read(self.binary_path(image))

    def plist(self, rel='Info.plist'):
        try: p = plistlib.loads(self.read(rel))
        except Exception as e: raise SystemExit('%s: %s is damaged in the app: %s' % (self.path, rel, e))
        if not isinstance(p, dict): raise SystemExit('%s: %s is damaged in the app: not a dictionary' % (self.path, rel))
        return p

    def version(self, rel='Info.plist'):
        return self.plist(rel).get('CFBundleShortVersionString')


def is_app(path):
    path = path.rstrip('/\\') or path
    return path.endswith(('.app', '.ipa')) or (os.path.isdir(path) and bool(
        glob.glob(os.path.join(glob.escape(path), 'Payload', '*.app')) or glob.glob(os.path.join(glob.escape(path), '*.app'))))
