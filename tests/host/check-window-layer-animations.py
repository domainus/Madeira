#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 Madeira contributors
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""A Wine window's new picture, place or visibility shows at once, never as a
0.25 s CoreAnimation cross-fade or slide.

Compiles the whole of Winios.m for Mac Catalyst at the shipped -O0, puts its
compositor view into an offscreen CARenderer and drives the calls Wine makes:
picture updates (opaque, layered, another surface size), move, resize, show,
hide, display-mode relayout, cursor, swapchain layer, a second window, destroy.
After each one no layer may hold an animation. A plain CALayer in the same view
must animate, or the check itself is blind. No window, simulator, account or
Wine process is used.
"""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
if sys.platform != 'darwin' or not shutil.which('xcrun'):
    print('SKIP: needs macOS with Xcode')
    raise SystemExit(0)

harness = r'''
#include "Winios.m"
#import <QuartzCore/CARenderer.h>
/* what the rest of the app and win32u provide */
void winios_screen_size(int *w, int *h) { *w = 640; *h = 360; }
NSString * const MadeiraDisplayModeChangedNotification = @"mode";
int winios_mouse_routing_enabled(void) { return 0; }
CAMetalLayer *madeira_display_layer(void) { return nil; }
uint64_t madeira_frame_count(void) { return 0; }

static CARenderer *renderer;
static int failures;
static void turn(void) {   /* run what the calls queued, then commit and composite one frame */
    __block BOOL done = NO;
    dispatch_async(dispatch_get_main_queue(), ^{ done = YES; });
    while (!done) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 1, true);
    [CATransaction flush];
    [renderer beginFrameAtTime:CACurrentMediaTime() timeStamp:NULL];
    [renderer addUpdateRect:renderer.bounds];
    [renderer render];
    [renderer endFrame];
}
static void collect(CALayer *layer, NSMutableArray *found) {
    for (NSString *key in layer.animationKeys) [found addObject:[NSString stringWithFormat:@"%@.%@", layer.class, key]];
    for (CALayer *sub in layer.sublayers) collect(sub, found);
}
static void check(const char *what) {
    turn();
    NSMutableArray *found = [NSMutableArray new];
    collect(g_compositor_view.layer, found);
    printf("%s: %s%s%s\n", found.count ? "FAIL" : "PASS", what, found.count ? " animates " : "",
           [[found componentsJoinedByString:@", "] UTF8String]);
    failures += found.count != 0;
}

int main(void) { @autoreleasepool {
    dup2(open("/dev/null", O_WRONLY), 2);
    setenv("MADEIRA_DESKTOP", "1", 1);
    g_layers = [NSMutableDictionary new]; g_px_rects = [NSMutableDictionary new]; g_surf_sizes = [NSMutableDictionary new];
    g_compositor_view = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 640, 360)];
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    if (!device) { puts("SKIP: no Metal device"); return 0; }
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                 width:640 height:360 mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    renderer = [CARenderer rendererWithMTLTexture:[device newTextureWithDescriptor:d] options:nil];
    renderer.layer = g_compositor_view.layer;
    renderer.bounds = CGRectMake(0, 0, 640, 360);

    HWND a = (HWND)0x10050, b = (HWND)0x20060;
    uint32_t *bits = calloc(640 * 360, 4);
#define PRESENT(w, W, H, mask) (memset(bits, ++shade, 640 * 360 * 4), winios_surface_present(w, 0, 0, 8, 8, W, H, (W) * 4, bits, mask))
    int shade = 0;
    CALayer *plain = [CALayer layer];
    [g_compositor_view.layer addSublayer:plain];
    winios_window_frame(a, 0, 0, 640, 360, 1, 0, 0, 640, 360);
    PRESENT(a, 640, 360, 0);
    turn();
    plain.position = CGPointMake(50, 50);
    turn();
    NSMutableArray *control = [NSMutableArray new];
    collect(plain, control);
    [plain removeFromSuperlayer];
    if (!control.count) { puts("FAIL: a plain CALayer does not animate here, so this check cannot see the fault"); return 1; }

    PRESENT(a, 640, 360, 0); check("new picture");
    for (int i = 0; i < 20; i++) PRESENT(a, 640, 360, 0);
    check("20 pictures at once");
    PRESENT(a, 640, 360, 0xff000000u); check("opaque to layered");
    PRESENT(a, 320, 180, 0); check("another surface size");
    winios_window_frame(a, 10, 10, 300, 170, 1, 10, 10, 300, 170); check("move and resize");
    winios_window_geometry(a, 20, 20, 300, 170, 20, 20, 300, 170); check("moved with its parent");
    winios_window_visibility(a, 0); check("hide");
    winios_window_visibility(a, 1); check("show");
    winios_cursor_move(100, 100); check("cursor appears");
    winios_cursor_show(0); check("cursor hidden");
    winios_cursor_show(1); check("cursor shown");
    PRESENT(b, 200, 100, 0); check("second window, picture before place");
    winios_window_frame(b, 5, 5, 200, 100, 1, 5, 5, 200, 100); check("second window placed");
    winios_metal_layer_for_hwnd(b); check("swapchain layer added to a shown window");
    winios_set_desktop_rect(100, 50, 320, 180, 1); check("display-mode relayout");
    winios_remove_layer(b); check("window destroyed");
    return failures != 0;
} }
'''

with tempfile.TemporaryDirectory() as t:
    source, program = Path(t) / 'test.m', Path(t) / 'test'
    source.write_text(harness)
    sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()
    arch = subprocess.check_output(['uname', '-m'], text=True).strip()
    frameworks = [x for f in ('Foundation', 'UIKit', 'QuartzCore', 'Metal', 'CoreGraphics', 'ImageIO') for x in ('-framework', f)]
    subprocess.run(['xcrun', 'clang', '-O0', '-DDEBUG=1', '-fobjc-arc', '-w', '-target', f'{arch}-apple-ios18.0-macabi',
                    '-isysroot', sdk, '-iframework', sdk + '/System/iOSSupport/System/Library/Frameworks',
                    '-I', str(root / 'app/Madeira/Winios'), '-I', str(root / 'app/Madeira'), str(source), '-o', str(program),
                    *frameworks, '-Wl,-undefined,dynamic_lookup'], check=True)
    raise SystemExit(subprocess.run([str(program)], timeout=60).returncode)
