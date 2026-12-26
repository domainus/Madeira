#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""[wow-rwx]: a 32-bit Mono runtime, Wine's or a Unity game's own, makes its window's RWX memory plain.

Through the JIT pool every store Mono's JIT makes is a Mach fault. Compiles the production name match,
window lookup, switch and range classifier of virtual_ios.c with the alias table's lookups against a fake
view list, and checks:
  - which image names match (whole last component, any case, any folder) and that the log names the runtime;
  - nothing changes before the runtime is mapped, in another window, outside a window, or for 64-bit memory;
  - images, file mappings, system and EC views, EC_CODE requests and the pool never become plain;
  - a view with one page already aliased keeps the pool path whole, its neighbours do not;
  - MADEIRA_WOW_RWX_PLAIN=0 never turns it on, 1 always does;
  - a reused window starts without it, and the image is noted before its sections are mapped.
Needs python3 and a C compiler.
"""
from pathlib import Path
import os
import re
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
src = (root / 'build/ntdll-unix/virtual_ios.c').read_text()


def function(signature):
    start = src.index(signature + '\n{')
    return src[start:src.index('\n}', start) + 2] + '\n'


reserve = src[src.index('    slot->peb           = NULL;'):]
reserve = reserve[:reserve.index('slot->base          = base;')]
assert re.search(r'slot->rwx_plain\s+= 0;', reserve), 'a reused window forgets the previous process'
mapper = src[src.index('static NTSTATUS map_image_into_view('):]
assert mapper.index('ios_wow_note_image( view->base, nt_name );') < mapper.index('set_vprot('), 'noted before it can run'

defines = '\n'.join(re.findall(r'^#define VPROT_(?:READ|WRITE|EXEC|ARM64EC|SYSTEM) .*$', src, re.M))
alias = src[src.index('#define IOS_JIT_MAX_ANON_ALIASES'):]
alias = alias[:alias.index('static struct ios_jit_anon_alias ios_jit_anon_aliases[')]
code = r'''
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#define WINE_IOS 1
#define ARRAY_SIZE(a) (sizeof(a) / sizeof((a)[0]))
#define SEC_FILE 0x800000
#define SEC_IMAGE 0x1000000
#define SEC_RESERVE 0x4000000
#define SEC_COMMIT 0x8000000
typedef uint16_t WCHAR;
typedef uintptr_t ULONG_PTR;
typedef struct { unsigned short Length, MaximumLength; WCHAR *Buffer; } UNICODE_STRING;
struct file_view { void *base; size_t size; unsigned int protect; };
#define IOS_WOW_WINDOW_SIZE ((ULONG_PTR)1 << 32)
#define IOS_WOW_MAX_WINDOWS 8
struct ios_wow_window { ULONG_PTR base; unsigned leaked, dead, rwx_plain; };
static struct ios_wow_window ios_wow_windows[IOS_WOW_MAX_WINDOWS];
static unsigned ios_wow_window_count;
void *ios_jit_rx_base_global; size_t ios_jit_pool_size_global;
static struct file_view *arm64ec_view;
static int ios_alloc_ec_code, ios_jit_anon_alias_count;
static char log_text[4096];
#define dprintf( fd, ... ) snprintf( log_text + strlen( log_text ), sizeof(log_text) - strlen( log_text ), __VA_ARGS__ )
static struct file_view views[16];
static int view_count;
static struct file_view *find_view( const void *addr, size_t size )
{
    for (int i = 0; i < view_count; i++)
        if ((uintptr_t)addr >= (uintptr_t)views[i].base &&
            (uintptr_t)addr + size <= (uintptr_t)views[i].base + views[i].size) return &views[i];
    return NULL;
}
''' + defines + '\n' + alias + r'''
static struct ios_jit_anon_alias ios_jit_anon_aliases[IOS_JIT_MAX_ANON_ALIASES];
''' + ''.join(function(s) for s in (
    'static inline int is_view_valloc( const struct file_view *view )',
    'int ios_jit_anon_alias_overlaps(void *user_va, size_t size, uintptr_t *base_out, uintptr_t *end_out)',
    'int ios_jit_anon_alias_find_cover(void *user_va, size_t size, void **rw_out, void **rx_out)',
    'static struct ios_wow_window *ios_wow_live_slot_for_addr( const void *addr )',
    'static int ios_guest_rwx_data_enabled(void)',
    'static int ios_guest_anon_rwx_view_ok( const struct file_view *view )',
    'static int ios_wow_rwx_plain_mode(void)',
    'static struct ios_wow_window *ios_wow_rwx_plain_window( const void *addr )',
    'static const char *ios_mono_runtime_name( const UNICODE_STRING *nt_name )',
    'static void ios_wow_note_image( const void *base, const UNICODE_STRING *nt_name )',
    'static int ios_wow_rwx_view_ok( const struct file_view *view )',
    'static int ios_guest_anon_rwx_is_host_data( const void *base, size_t size )')) + r'''
#define W1 0x7100000000ull
#define W2 0x7200000000ull
#define RWX (VPROT_READ | VPROT_WRITE | VPROT_EXEC)
static WCHAR buf[256];
static UNICODE_STRING *path( const char *s )
{
    static UNICODE_STRING u;
    size_t n = strlen( s );
    for (size_t i = 0; i < n; i++) buf[i] = (unsigned char)s[i];
    u.Buffer = buf; u.Length = n * 2;
    return &u;
}
static uintptr_t view( uintptr_t base, size_t size, unsigned protect )
{
    views[view_count++] = (struct file_view){ (void *)base, size, protect };
    return base;
}
static int plain( uintptr_t base, size_t size ) { return ios_guest_anon_rwx_is_host_data( (void *)base, size ); }

int main( int argc, char **argv )
{
    static const struct { const char *path, *label; } names[] =
    {
        { "\\??\\C:\\windows\\mono\\mono-2.0\\bin\\libmono-2.0-x86.dll", "Wine Mono" },
        { "\\??\\C:\\G\\Game_Data\\Mono\\EmbedRuntime\\mono.dll", "mono.dll" },
        { "\\??\\C:\\G\\MonoBleedingEdge\\EmbedRuntime\\mono-2.0-bdwgc.dll", "mono-2.0-bdwgc.dll" },
        { "C:/G/MONO-2.0-BDWGC.DLL", "mono-2.0-bdwgc.dll" }, { "Mono.dll", "mono.dll" },
        { "C:\\G\\xmono.dll", NULL }, { "C:\\G\\mono.dll.bak", NULL }, { "C:\\mono.dll\\a.dll", NULL },
        { "C:\\G\\libmono-2.0-x86_64.dll", NULL }, { "C:\\G\\MonoPosixHelper.dll", NULL },
        { "C:\\G\\mono-2.0-bdwgc.dl", NULL }, { "ono.dll", NULL }, { "", NULL },
    };
    int mode = argc > 1 ? atoi( argv[1] ) : -1;
    uintptr_t chunk, heap, half, w2, high;
    static struct file_view ec;

    for (size_t i = 0; i < ARRAY_SIZE( names ); i++)
    {
        const char *got = ios_mono_runtime_name( path( names[i].path ) );
        assert( !got == !names[i].label && (!got || strstr( got, names[i].label )) );
    }
    assert( !ios_mono_runtime_name( NULL ) );
    path( "mono.dll" )->Buffer[1] = 0x6f6f;   /* a non-ASCII letter whose low byte matches */
    assert( !ios_mono_runtime_name( &(UNICODE_STRING){ 16, 16, buf } ) );

    ios_wow_windows[0].base = W1; ios_wow_windows[1].base = W2; ios_wow_window_count = 2;
    chunk = view( W1 + 0x10000000, 0x10000, RWX );
    heap  = view( W1 + 0x10010000, 0x41000, RWX );
    half  = view( W1 + 0x20000000, 0x40000, RWX );
    w2    = view( W2 + 0x10000000, 0x10000, RWX );
    high  = view( 0x7300000000ull, 0x10000, RWX );
    ios_jit_anon_aliases[0] = (struct ios_jit_anon_alias){ .user_va = half + 0x4000, .user_va_end = half + 0x8000,
                                                          .jit_rw_alias = 0x1000, .jit_rx_alias = 0x2000 };
    ios_jit_anon_alias_count = 1;

    assert( plain( chunk, 0x10000 ) == (mode == 1) );
    ios_wow_note_image( (void *)(W1 + 0x400000), path( "C:\\G\\UnityPlayer.dll" ) );
    ios_wow_note_image( (void *)high, path( "C:\\G\\mono.dll" ) );      /* a 64-bit process's */
    assert( plain( chunk, 0x10000 ) == (mode == 1) && !strstr( log_text, "mapped at" ) );

    ios_wow_note_image( (void *)(W1 + 0x500000), path( "C:\\G\\Mono\\mono.dll" ) );
    assert( strstr( log_text, "Unity/embedded Mono (mono.dll) mapped at" ) );
    assert( !strstr( log_text, "still pool-aliased" ) == (mode != 0) );
    log_text[0] = 0;
    ios_wow_note_image( (void *)(W1 + 0x600000), path( "C:\\G\\Mono\\mono.dll" ) );
    assert( !log_text[0] );                                         /* mapped twice, said once */

    assert( plain( chunk, 0x10000 ) == (mode != 0) );
    assert( plain( chunk + 0x4000, 0x4000 ) == (mode != 0) );       /* FEX arms one host page */
    assert( plain( heap, 0x44000 ) == (mode != 0) );                /* rounded past the view's end */
    assert( plain( w2, 0x10000 ) == (mode == 1) );
    assert( !plain( high, 0x10000 ) );
    /* one page aliased earlier: no page of that view may leave the pool path */
    assert( !plain( half + 0x4000, 0x4000 ) && !plain( half, 0x10000 ) && !plain( half + 0x20000, 0x4000 ) );
    ios_jit_anon_aliases[0].user_va = 0;                            /* freed: alias retired, address reused */
    assert( plain( half, 0x10000 ) == (mode != 0) );

    ios_alloc_ec_code = 1; assert( !plain( chunk, 0x10000 ) ); ios_alloc_ec_code = 0;
    ios_jit_rx_base_global = (void *)(chunk + 0x8000); ios_jit_pool_size_global = 0x4000;
    assert( !plain( chunk, 0x10000 ) );
    ios_jit_rx_base_global = NULL;
    for (unsigned bad[] = { SEC_IMAGE | SEC_FILE, SEC_IMAGE, SEC_FILE, SEC_COMMIT, VPROT_ARM64EC, VPROT_SYSTEM }, i = 0;
         i < ARRAY_SIZE( bad ); i++)
    {
        views[0].protect = RWX | bad[i];
        assert( !plain( chunk, 0x10000 ) );
    }
    views[0].protect = RWX;

    /* 64-bit memory keeps its own rule: heaps plain, code chunks aliased */
    arm64ec_view = &ec;
    assert( !plain( high, 0x10000 ) );
    ios_wow_windows[0].dead = 1;
    assert( !plain( chunk, 0x10000 ) );
    return 0;
}
'''
code = re.sub(r'for \(unsigned bad\[\] = (\{.*?\}), i = 0;\n\s*', r'static const unsigned bad[] = \1;\n    for (unsigned i = 0; ', code)

with tempfile.TemporaryDirectory() as tmp:
    c, exe = Path(tmp) / 't.c', Path(tmp) / 't'
    c.write_text(code)
    cc = os.environ.get('CC', 'cc')
    base = [cc, '-std=gnu11', '-g', '-w', str(c), '-o', str(exe)]
    if subprocess.run(base + ['-fsanitize=address,undefined', '-fno-sanitize-recover=all'], capture_output=True).returncode:
        subprocess.run(base, check=True)
    env = {k: v for k, v in os.environ.items() if not k.startswith('MADEIRA_')}
    for value in (None, '', '0', '1'):
        e = dict(env) if value is None else dict(env, MADEIRA_WOW_RWX_PLAIN=value)
        subprocess.run([str(exe), {'0': '0', '1': '1'}.get(value, '-1')], check=True, env=e)
        print('PASS: MADEIRA_WOW_RWX_PLAIN=%s' % ('(unset)' if value is None else repr(value)))
