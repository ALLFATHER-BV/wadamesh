#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""PlatformIO pre-build hook: keep the baked-in tables in step with deploy/apps/.

gen-lang-builtin.py's whole point is that the baked-in table and the .lang files
the store serves can never drift. That only holds if something runs it. Nothing
did: its docstring promised a pre-build step that was never wired up, so editing
a .lang and building produced an image with the OLD translations and no warning
(caught 2026-08-22 adding the Hungarian map credits, #257).

The same hazard applies to lua_builtin.h, which seeds the Lua apps into boards
that cannot reach the Store: it read a mirror directory nothing writes, so two
apps added in beta_68 were never baked in at all.

Regenerates only when a source file is newer than its generated output, so a
normal rebuild pays a handful of stat() calls.
"""
import glob, os, subprocess, sys

# PlatformIO runs pre: scripts through SConscript, where __file__ is undefined;
# there the project dir is the cwd. Standalone (the IDF build.sh) has __file__.
try:
    ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
except NameError:
    ROOT = os.getcwd()
HERE = os.path.join(ROOT, "scripts", "build")
HDR  = os.path.join(ROOT, "src", "ui-touch", "i18n_builtin.h")
GEN  = os.path.join(HERE, "gen-lang-builtin.py")
LUAH = os.path.join(ROOT, "src", "ui-touch", "lua_builtin.h")
LUAG = os.path.join(HERE, "gen-lua-builtin.py")

def _stale(out, sources):
    if not sources:
        return False
    return not os.path.exists(out) or os.path.getmtime(out) < max(os.path.getmtime(f) for f in sources)


# Since beta_94 the table holds only the keys some source can look up (lang_reach.py),
# so a source change can add a key too: a new TR("...") would otherwise show English on
# the V4 until the next .lang edit. The generator only rewrites the header when its
# content changes, so i18n.cpp does not recompile for every source edit.
i18n_src = glob.glob(os.path.join(ROOT, "deploy", "apps", "lang", "*.lang"))
for pat in ("src/**/*.cpp", "src/**/*.h", "src/**/*.c", "web/gtk/**/*.cpp", "web/gtk/**/*.h"):
    i18n_src += [f for f in glob.glob(os.path.join(ROOT, pat), recursive=True)
                 if not f.endswith("i18n_builtin.h")]
i18n_src += glob.glob(os.path.join(ROOT, "deploy", "apps", "*", "*", "*.lua"))
i18n_src += [os.path.join(HERE, "lang_reach.py"), GEN]
if _stale(HDR, i18n_src):
    print("i18n: sources changed, checking i18n_builtin.h")
    subprocess.run([sys.executable, GEN], cwd=ROOT, check=True)

# The Heltec V4 compiles the table in: after linking, fail the build if any translated
# key the compiler emitted was trimmed from it (the scan's guard; see lang_reach.py).
try:
    Import("env")   # noqa: F821 (PlatformIO SConscript only; the IDF build runs this standalone)
    if env.subst("$PIOENV") == "heltec_v4_tft_companion_radio_usb_tcp_touch":   # noqa: F821
        def _i18n_guard(target, source, env):
            r = subprocess.run([sys.executable, GEN, "--check-objects", env.subst("$BUILD_DIR")], cwd=ROOT)
            return r.returncode
        env.AddPostAction("$BUILD_DIR/${PROGNAME}.elf", _i18n_guard)   # noqa: F821
except NameError:
    pass

# The e-paper boards compile emoji_data_mono.c, a black-and-white copy of
# emoji_data.c's glyph set and lookup tables (#902). add-emoji.py changes the
# colour file; fail these builds rather than ship a mono set that lacks the new emoji.
try:
    Import("env")   # noqa: F821
    if any("WADA_EMOJI_MONO" in f for f in env.GetProjectOption("build_flags", [])):   # noqa: F821
        if subprocess.run([sys.executable, os.path.join(HERE, "gen-emoji-mono.py"), "--check"], cwd=ROOT).returncode:
            env.Exit(1)   # noqa: F821
except NameError:
    pass

lua_src = glob.glob(os.path.join(ROOT, "deploy", "apps", "*", "*", "*.lua"))
lua_src += [os.path.join(ROOT, "deploy", "apps", "apps.json")]
if _stale(LUAH, [f for f in lua_src if os.path.exists(f)]):
    print("lua: an app changed, regenerating lua_builtin.h")
    subprocess.run([sys.executable, LUAG], cwd=ROOT, check=True)

# The browser console pages (web/console/) are embedded gzipped in WebConsoleAssets.h.
WCH = os.path.join(ROOT, "src", "helpers", "esp32", "WebConsoleAssets.h")
WCG = os.path.join(HERE, "gen-web-console.py")
wc_src = glob.glob(os.path.join(ROOT, "web", "console", "*")) + [WCG]
if _stale(WCH, wc_src):
    print("web console: a page changed, regenerating WebConsoleAssets.h")
    subprocess.run([sys.executable, WCG], cwd=ROOT, check=True)

SPELLH = os.path.join(ROOT, "src", "ui-touch", "spell_dict_en.h")
SPELLG = os.path.join(HERE, "gen_spell_dict.py")
if _stale(SPELLH, [os.path.join(ROOT, "dict", "en.txt"), SPELLG]):
    print("spell: dict/en.txt or its generator changed, regenerating spell_dict_en.h")
    subprocess.run([sys.executable, SPELLG], cwd=ROOT, check=True)
