#!/usr/bin/env python3
"""Regenerate scripts/build/v4_absent_keys.txt from a finished Heltec V4 build:
the translated keys the source scan keeps for the V4's baked table but that its
objects never contain (board-only code behind #if). Run after
`pio run -e heltec_v4_tft_companion_radio_usb_tcp_touch`, from the repo root.
Keys any V4 Lua app looks up are never listed."""
import sys, glob, os, importlib.util
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import lang_reach as lr
spec = importlib.util.spec_from_file_location('g', os.path.join(HERE, 'gen-lang-builtin.py'))
g = importlib.util.module_from_spec(spec); spec.loader.exec_module(g)
OUT = os.path.join(HERE, 'v4_absent_keys.txt')
open(OUT, 'w').close()                      # judge against the full scan, not the old list
lr.V4_FIRMWARE_ABSENT.clear()
langs = g.load_langs()
allkeys = set().union(*[set(r) for r in langs.values()])
keep = lr.reachable_keys(g.ROOT, allkeys)
lua = set()
for s in lr.lua_sources_for_table(g.ROOT, True):
    lua |= lr.lua_strings(s)[0]
bd = os.path.join(g.ROOT, '.pio/build/heltec_v4_tft_companion_radio_usb_tcp_touch')
runs = set()
for p in glob.glob(bd + '/**/*.o', recursive=True) + glob.glob(bd + '/**/*.a', recursive=True):
    if p.endswith('i18n.cpp.o'):
        continue
    for sec in lr.obj_data_sections(open(p, 'rb').read()):
        for r in sec.split(b'\0'):
            if r:
                runs.add(r); runs.add(lr.tr_strip(r))
tails = list(runs)
def present(k):
    b = k.encode()
    return b in runs or any(r.endswith(b) for r in tails)
waste = sorted(k for k in keep if k not in lua and not present(k))
# The browser build bakes the same table: keep every key its objects carry (the host
# simulator's objects are the same code with WADA_WEB, the emscripten ones too).
blob = b''
for d in ('web/build-host', 'web/build-web'):
    for p in glob.glob(os.path.join(g.ROOT, d) + '/**/*.o', recursive=True):
        blob += open(p, 'rb').read() + b'\0'
waste = [k for k in waste if k.encode() + b'\0' not in blob]
with open(OUT, 'w', encoding='utf-8') as f:
    f.write("# Translated firmware texts the 2 MB Heltec V4 never shows (Pager, M9, P4, browser and\n"
            "# other board-only code the source scan cannot see past #if). lang_reach drops them from\n"
            "# the V4's baked table; the post-link oracle fails the V4 build if one of them is in its\n"
            "# objects after all (also as the tail of a longer string), so a stale entry cannot cost a\n"
            "# translation silently: remove it from here. Regenerate: scripts/build/v4-absent-keys.py.\n"
            "# One key per line, \\n for a newline.\n")
    for k in waste:
        f.write(k.replace('\\', '\\\\').replace('\n', '\\n') + '\n')
print('v4-absent-keys: %d keys, %d chars' % (len(waste), sum(len(k) for k in waste)))
