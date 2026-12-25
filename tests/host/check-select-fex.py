#!/usr/bin/env python3
"""tools/select-fex.sh switches the FEX submodule between the two forks.

Runs the production script in a throwaway repository. Git's insteadOf maps the
two GitHub URLs to local ones, so the test needs no network.
"""
from pathlib import Path
import os
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
BRANCH = 'ios-port-2607'

with tempfile.TemporaryDirectory() as tmp:
    tmp = Path(tmp)
    (tmp / 'gitconfig').write_text(
        '[user]\n name = t\n email = t@example.invalid\n[protocol "file"]\n allow = always\n'
        + ''.join(f'[url "file://{tmp}/{o}/"]\n insteadOf = https://github.com/{o}/\n'
                  for o in ('domainus', 'willfaust')))
    env = {**{k: v for k, v in os.environ.items() if not k.startswith('GIT_')},
           'GIT_CONFIG_GLOBAL': str(tmp / 'gitconfig'), 'GIT_CONFIG_NOSYSTEM': '1'}

    def run(*cmd, cwd, ok=True):
        r = subprocess.run(cmd, cwd=cwd, env=env, text=True, capture_output=True)
        assert (r.returncode == 0) == ok, f'{cmd}: {r.returncode}\n{r.stdout}{r.stderr}'
        return (r.stdout + r.stderr).strip()

    # FEX pins a library that has moved on since; switching must keep the pin.
    lib = tmp / 'domainus' / 'lib.git'
    lib.mkdir(parents=True)
    run('git', 'init', '-q', '-b', 'main', cwd=lib)
    run('git', 'commit', '-q', '--allow-empty', '-m', 'pinned', cwd=lib)
    lib_pin = run('git', 'rev-parse', 'HEAD', cwd=lib)

    tips = {}
    for owner in ('willfaust', 'domainus'):
        repo = tmp / owner / 'FEX.git'
        repo.mkdir(parents=True)
        run('git', 'init', '-q', '-b', BRANCH, cwd=repo)
        (repo / 'code').write_text('one\ntwo\n')
        (repo / 'owner').write_text(owner + '\n')
        run('git', 'submodule', 'add', '-q', 'https://github.com/domainus/lib.git', 'lib', cwd=repo)
        run('git', 'add', '.', cwd=repo)
        run('git', 'commit', '-qm', owner, cwd=repo)
        tips[owner] = run('git', 'rev-parse', 'HEAD', cwd=repo)

    run('git', 'commit', '-q', '--allow-empty', '-m', 'newer', cwd=lib)

    top = tmp / 'madeira'
    (top / 'tools').mkdir(parents=True)
    (top / 'build/fex-patches').mkdir(parents=True)
    shutil.copy(ROOT / 'tools/select-fex.sh', top / 'tools')
    shutil.copy(ROOT / 'build/fex-patches/apply.sh', top / 'build/fex-patches')
    (top / 'build/fex-patches/0001-t.patch').write_text(
        '--- a/code\n+++ b/code\n@@ -1,2 +1,2 @@\n one\n-two\n+patched\n')
    run('git', 'init', '-q', cwd=top)
    run('git', 'submodule', 'add', '-q', '-b', BRANCH, 'https://github.com/domainus/FEX.git', 'FEX', cwd=top)
    run('git', 'add', '.', cwd=top)
    run('git', 'commit', '-qm', 'top', cwd=top)

    def select(*args, ok=True):
        return run('bash', 'tools/select-fex.sh', *args, cwd=top, ok=ok)

    def state():
        return (run('git', 'config', '-f', '.gitmodules', 'submodule.FEX.url', cwd=top),
                run('git', 'rev-parse', ':FEX', cwd=top), run('git', 'rev-parse', 'HEAD', cwd=top / 'FEX'))

    def expect(owner):
        assert state() == (f'https://github.com/{owner}/FEX.git', tips[owner], tips[owner]), (owner, state())
        assert (top / 'FEX/owner').read_text() == owner + '\n'
        assert run('git', 'rev-parse', 'HEAD', cwd=top / 'FEX/lib') == lib_pin, 'nested pin moved'
        assert not run('git', 'status', '--porcelain', cwd=top / 'FEX')

    run('git', 'submodule', 'update', '--init', '--recursive', cwd=top)
    expect('domainus')
    assert 'domainus' in select()
    # A build leaves the patches applied; switching must still work, both ways.
    run('bash', 'build/fex-patches/apply.sh', cwd=top)
    select('willfaust')
    expect('willfaust')
    # A normal submodule update, as tools/build-ipa.sh does, keeps the staged choice.
    run('git', 'submodule', 'update', '--init', '--recursive', cwd=top)
    expect('willfaust')
    select('domainus')
    expect('domainus')
    assert not run('git', 'status', '--porcelain', cwd=top), 'switching back must leave no change'
    # Local FEX work is never overwritten, and a wrong name changes nothing.
    (top / 'FEX/code').write_text('my work\n')
    assert 'local changes' in select('willfaust', ok=False)
    assert (top / 'FEX/code').read_text() == 'my work\n' and state()[1] == tips['domainus']
    assert 'usage' in select('FEX-Emu', ok=False)
print('PASS: FEX source selection switches both ways, keeps local work and survives a submodule update')
