#!/usr/bin/env python3
"""The DLL farm links WineProcessBridge.m makes at every start (system32, sysx64, sysaa64, syswow64).

madeira_farm_link leaves a link alone when it already names the right file: the bundle path
changes only when the app is installed or updated, so a normal start writes none of the farms'
(more than 1,000) links. A missing or wrong link means a game does not start, so this test
compiles the shipped link code twice, as it is and with that shortcut taken out (every link
removed and made again, the code before it), runs both through the same starts and changes, and
compares the whole prefix after every start: names, types, link targets and file contents.

  python3 tests/host/check-farm-links.py [--old FILE]
     --old FILE: compare with the link code of another WineProcessBridge.m (an earlier commit's).

Needs macOS with clang; skipped elsewhere.
"""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import hashlib
import os
import shutil
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
bridge = (root / 'app/Madeira/WineProcessBridge.m').read_text()
SHORTCUT = 'if (n > 0 && (size_t)n == strlen(want) && !memcmp(have, want, (size_t)n)) return YES;'
assert bridge.count(SHORTCUT) == 1, 'madeira_farm_link no longer leaves a right link alone'
if sys.platform != 'darwin' or not shutil.which('clang'):
    print('SKIP: needs macOS with clang')
    sys.exit(0)


def program(source):
    """The link code of one WineProcessBridge.m as a host program: <bundle> <prefix> <ec|aa>."""
    def cut(start, end):
        i = source.index(start)
        return source[i:source.index(end, i)]
    links = cut('        // Ensure Wine prefix has system32 directory with DLLs from bundle',
                '        // Build the launch path for Wine').replace('[[NSBundle mainBundle] bundlePath]', '@(g_bundle)')
    return r'''
#import <Foundation/Foundation.h>
#include <dirent.h>
#include <errno.h>
#include <limits.h>
#include <pwd.h>
#include <sys/stat.h>
#include <unistd.h>
#define LOG(...) do {} while (0)
#define MADEIRA_IMAGE_FILE_MACHINE_I386  0x014c
#define MADEIRA_IMAGE_FILE_MACHINE_AMD64 0x8664
static const char *g_bundle, *g_prefix_path;
int madeira_vulkan_static_available(void) { return 0; }
static int madeira_cfg_off_word(const char *v) {
    return v && (v[0] == '0' || !strcasecmp(v, "off") || !strcasecmp(v, "no") || !strcasecmp(v, "false"));
}
static void ws_log(const char *fmt, ...) { (void)fmt; }
/* a madeira.cfg key: CFG_<key> in the environment */
static BOOL madeira_cfg_get(const char *key, char *out, size_t size)
{
    char name[64];
    snprintf(name, sizeof name, "CFG_%s", key);
    const char *v = getenv(name);
    if (!v) return NO;
    snprintf(out, size, "%s", v);
    return YES;
}
''' + cut('static BOOL madeira_bundle_has_i386', "/* Microsoft's x86 Visual C++") \
        + cut("/* Microsoft's x86 Visual C++ runtime, taken out", "/* FEX's WOW64 module cannot call sysctl") + r'''
int main(int argc, char **argv)
{
    @autoreleasepool {
        g_bundle = argv[1]; g_prefix_path = argv[2];
        const BOOL use_arm64ec = argv[3][0] == 'e', has_i386_set = madeira_bundle_has_i386(@(g_bundle));
        const BOOL is_i386_target = NO;
        const char *bundle_subdir = use_arm64ec ? "arm64ec-windows" : "aarch64-windows";
''' + links + '\n    }\n    return 0;\n}\n'


FARMS = ('system32', 'sysx64', 'sysaa64', 'syswow64')
BOTH = ['ntdll.dll', 'kernel32.dll', 'ucrtbase.dll', 'wbemprox.dll', 'wmic.exe', 'explorer.exe']
FILES = {
    'aarch64-windows': BOTH + ['cube.exe', 'rpcss.exe'],
    'arm64ec-windows': BOTH + ['d3d9.dll', 'd3d9-wined3d.dll', 'd3d11.dll', 'd3d10core.dll', 'dxgi.dll', 'd3d12.dll',
                               'd3d12core.dll', 'opengl32.dll', 'concrt140.dll', 'msvcp140.dll', 'vcruntime140.dll', 'hello-x64.exe'],
    'i386-windows': BOTH + ['d3d9.dll', 'd3d9-wined3d.dll', 'concrt140.dll', 'comctl32_v6.dll', 'msvcr80.dll', 'hello-x86.exe', '.gitkeep'],
    'x86_64-vcruntime': ['concrt140.dll', 'msvcp140.dll', 'vcruntime140.dll', 'mfc140.dll', 'README.txt'],
    'x86_64-opengl': ['opengl32.dll', 'libgallium_wgl.dll', 'dxil.dll'],
    'vulkan/arm64ec-windows': ['winevulkan.dll', 'vulkan-1.dll', 'd3d12.dll', 'd3d12core.dll',
                               'dxvk-d3d11.dll', 'dxvk-d3d10core.dll', 'dxvk-dxgi.dll'],
    'gl': ['libMoltenVK.dylib'],
}


class World:
    """One app install and its prefix, under <base>; `run` is one game start."""
    def __init__(self, base, binary):
        self.base, self.binary = base, binary
        self.bundle, self.prefix, self.home = base / 'A/Madeira é 1.app', base / 'home/Documents/wine', base / 'home'
        (self.home / 'Documents').mkdir(parents=True)
        self.make_bundle()

    def make_bundle(self):
        for folder, names in FILES.items():
            (self.bundle / folder).mkdir(parents=True)
            for name in names:
                (self.bundle / folder / name).write_text(folder + '/' + name)

    def farm(self, name='system32'):
        return self.prefix / 'drive_c/windows' / name

    def start(self, arch='ec', **env):
        return subprocess.Popen([self.binary, self.bundle, self.prefix, arch], stderr=subprocess.PIPE, text=True,
                                env=dict(PATH=os.environ['PATH'], CFFIXED_USER_HOME=str(self.home), USER='mobile', **env))

    def run(self, arch='ec', **env):
        p = self.start(arch, **env)
        err = p.communicate()[1]
        assert p.returncode == 0, err
        return err

    def tree(self):
        """Every path below home, with its type and its target or contents."""
        out = []
        for folder, dirs, files in os.walk(self.home):
            for name in dirs + files:
                p = Path(folder) / name
                what = 'link ' + os.readlink(p) if p.is_symlink() else 'dir' if p.is_dir() else \
                    'file ' + hashlib.sha256(p.read_bytes()).hexdigest()
                out.append(f'{p} {what}'.replace(str(self.base), '').replace(str(self.base).removeprefix('/private'), ''))
        return sorted(out)

    def links(self):
        """Every farm link with its inode, which changes when a link is made again."""
        return {p: p.lstat().st_ino for f in FARMS if self.farm(f).is_dir() for p in self.farm(f).iterdir() if p.is_symlink()}


def swap(path, make):
    if path.is_dir() and not path.is_symlink():
        shutil.rmtree(path)
    else:
        path.unlink()
    make(path)


def folder(path):
    (path / 'sub').mkdir(parents=True)
    (path / 'sub/file').write_text('x')


def update(w):
    w.bundle = w.base / 'B/Madeira é 1.app'     # same length as before: only the name differs
    w.make_bundle()
    (w.bundle / 'arm64ec-windows/new.dll').write_text('new')
    (w.bundle / 'arm64ec-windows/d3d11.dll').unlink()
    shutil.rmtree(w.base / 'A')


def copy_prefix(w):
    new = w.home / 'Documents/moved/wine'
    new.parent.mkdir()
    shutil.copytree(w.prefix, new, symlinks=True)
    w.prefix = new


def follow_links(w):                             # a backup tool that stores files instead of links
    new = w.home / 'Documents/restored'
    shutil.copytree(w.prefix, new, ignore_dangling_symlinks=True)
    w.prefix = new


def writable(w, mode):
    for f in FARMS:
        w.farm(f).chmod(mode)


def each(change):
    """The change made to two links of every farm: one both 64-bit sets have, one that is also an overlay."""
    def apply(w):
        for f in FARMS:
            for name in ('kernel32.dll', 'concrt140.dll'):
                if (w.farm(f) / name).is_symlink():
                    change(w.farm(f) / name)
    return apply


def halfway(w):
    for f in FARMS:
        for p in sorted(w.farm(f).iterdir())[::2]:
            if p.is_symlink():
                p.unlink()


def no_i386(w):
    shutil.rmtree(w.bundle / 'i386-windows')


def own_runtimes(w):
    for name in ('vcruntime', 'vcruntime32'):
        (w.home / 'Documents' / name).mkdir()
        (w.home / 'Documents' / name / 'concrt140.dll').write_text('own')


def system32_elsewhere(w):
    real = w.home / 'Documents/elsewhere'
    w.farm().rename(real)
    w.farm().symlink_to(real)


def target_is(edit):
    return each(lambda p: swap(p, lambda q, t=os.readlink(p): q.symlink_to(edit(t))))


# name: steps. A dict is a start (arch, and the environment), a function a change between two starts.
EC, AA = {}, {'arch': 'aa'}
CASES = {
    'first start, then twice more': [EC, EC, EC],
    'ARM64 program': [AA, AA],
    'the program\'s architecture changes': [EC, AA, EC, AA],
    'app updated': [EC, update, EC, EC],
    'app updated, ARM64 program next': [EC, update, AA, EC],
    'prefix copied to another folder': [EC, copy_prefix, EC],
    'prefix copied, then the app updated': [EC, copy_prefix, update, EC],
    'restored from a backup without links': [EC, follow_links, EC],
    'links missing': [EC, each(Path.unlink), EC],
    'links to another existing file': [EC, target_is(lambda t: t.replace('kernel32', 'ntdll')), EC],
    'dangling links': [EC, target_is(lambda t: '/gone/' + os.path.basename(t)), EC],
    'targets one character short': [EC, target_is(lambda t: t[:-1]), EC],
    'targets one character long': [EC, target_is(lambda t: t + 'x'), EC],
    'the same file spelled another way': [EC, target_is(lambda t: '/' + t), EC],
    'a very long target': [EC, target_is(lambda t: '/' + 'long/' * 200), EC],
    'real files (a mod or user override)': [EC, each(lambda p: swap(p, lambda q: q.write_text('mod'))), EC],
    'empty files': [EC, each(lambda p: swap(p, lambda q: q.touch())), EC],
    'folders with files in them': [EC, each(lambda p: swap(p, folder)), EC],
    'a farm folder missing': [EC, lambda w: shutil.rmtree(w.farm('sysx64')), EC],
    'system32 is itself a link': [EC, system32_elsewhere, EC, update, EC],
    'own files and links of an older version': [EC, lambda w: [(w.farm(f) / 'mod.dll').write_text('mod') for f in FARMS]
                                                and [(w.farm(f) / 'older.dll').symlink_to('/gone/older.dll') for f in FARMS], EC, AA],
    'a start interrupted half way': [EC, halfway, EC],
    'an update interrupted half way': [EC, update, halfway, EC],
    'farms read-only, links right': [EC, lambda w: writable(w, 0o555), EC, lambda w: writable(w, 0o755), EC],
    'farms read-only, app updated': [EC, update, lambda w: writable(w, 0o555), EC, lambda w: writable(w, 0o755), EC],
    'no 32-bit set': [no_i386, EC, EC, AA],
    'the update has no 32-bit set': [EC, update, no_i386, EC],
    'MADEIRA_WINE_VCRT': [EC, {'MADEIRA_WINE_VCRT': '1'}, EC],
    'MADEIRA_MFC': [EC, {'MADEIRA_MFC': '0'}, EC],
    'MADEIRA_OPENGL': [EC, {'MADEIRA_OPENGL': '1'}, {'MADEIRA_OPENGL': '1'}, EC],
    'MADEIRA_D3D9 = wined3d': [EC, {'MADEIRA_D3D9': 'wined3d'}, {'MADEIRA_D3D9': 'wined3d'}, EC, {'arch': 'aa', 'MADEIRA_D3D9': 'wined3d'}, AA],
    'd3d12 = vkd3d': [EC, {'CFG_d3d12': 'vkd3d'}, {'CFG_d3d12': 'vkd3d'}, EC, {'arch': 'aa', 'CFG_d3d12': 'vkd3d'}, AA],
    'd3d11 = dxvk': [EC, {'CFG_d3d11': 'dxvk'}, {'CFG_d3d11': 'dxvk'}, EC],
    'vulkan = moltenvk': [EC, {'CFG_vulkan': 'moltenvk'}, {'CFG_vulkan': 'off', 'CFG_d3d11': 'dxvk'}, EC],
    'MADEIRA_VCREDIST_X86': [own_runtimes, EC, {'MADEIRA_VCREDIST_X86': '0'}, EC],
    'every option, then the app updated': [own_runtimes, dict(MADEIRA_OPENGL='1', MADEIRA_D3D9='wined3d', CFG_d3d11='dxvk'), update, EC],
}


def play(steps, base, binary):
    w, trees = World(base, binary), []
    for step in steps:
        if isinstance(step, dict):
            w.run(**step)
            trees.append(w.tree())
        else:
            step(w)
    return trees


def compare(item):
    n, (name, steps) = item
    a, b = (play(steps, work / kind / str(n), binaries[kind]) for kind in ('old', 'new'))
    for i, (x, y) in enumerate(zip(a, b)):
        if x != y:
            return f'FAIL: {name}, start {i + 1}: ' + '; '.join(sorted(set(x) ^ set(y))[:4])
    return None


with tempfile.TemporaryDirectory(prefix='madeira-farm-links-') as tmp:
    work = Path(tmp).resolve()
    old = Path(sys.argv[2]).read_text() if sys.argv[1:2] == ['--old'] else bridge.replace(SHORTCUT, '')
    binaries = {'old': work / 'old.bin', 'new': work / 'new.bin'}

    def build(kind):
        source = work / (kind + '.m')
        source.write_text(program(old if kind == 'old' else bridge))
        subprocess.run(['clang', '-O0', '-fobjc-arc', '-Wno-everything', *os.environ.get('FARM_CFLAGS', '').split(),
                        '-framework', 'Foundation', source, '-o', binaries[kind]], check=True)

    with ThreadPoolExecutor(2) as pool:
        list(pool.map(build, binaries))
        failures = [f for f in pool.map(compare, enumerate(CASES.items())) if f]
    for failure in failures:
        print(failure)
    assert not failures
    print(f'PASS: the prefix is the same as with every link made again, after every start of {len(CASES)} cases')

    # The point of it: a second start makes no farm link again, an update makes them all again.
    w = World(work / 'count', binaries['new'])
    w.run('aa')
    before = w.links()
    log = w.run('aa')
    assert w.links() == before, 'a second start made links again'
    assert log.count('(0 renewed)') == 4, log
    update(w)
    w.run('aa')
    after = {p: inode for p, inode in w.links().items() if p.name != 'd3d11.dll'}   # the update has none: its old link stays
    assert not set(before.items()) & set(after.items()) and all('/count/B/' in os.readlink(p) for p in after)
    print(f'PASS: a second start makes none of the {len(before)} farm links again; an update makes them all again')

    # Two starts at once, after an update: the tree one start leaves.
    w = World(work / 'twice', binaries['new'])
    w.run()
    update(w)
    for p in [w.start() for _ in range(2)]:
        err = p.communicate()[1]
        assert p.returncode == 0, err
    tree = w.tree()
    w.run()
    assert tree == w.tree()
    print('PASS: two starts at once leave the tree of one')
