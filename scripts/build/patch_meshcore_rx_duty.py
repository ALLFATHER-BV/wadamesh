# SPDX-License-Identifier: GPL-3.0-or-later

import os
from pathlib import Path
import subprocess


Import("env")  # noqa: F821 - provided by PlatformIO

core = Path(env.subst("$PROJECT_LIBDEPS_DIR"), env.subst("$PIOENV"), "MeshCore")
patch = Path(env.subst("$PROJECT_DIR"), "scripts", "build", "meshcore_rx_duty.patch")
git_env = dict(os.environ, GIT_CEILING_DIRECTORIES=str(core.parent.resolve()))
git_apply = ["git", "-C", str(core), "apply", "--no-index", "--whitespace=nowarn"]

# Run after patch_meshcore_rx_rearm.py so the TX hunk matches its context.
# PlatformIO installs lib_deps before running this hook. The reverse check also
# verifies a cached patch whose context may have changed with a core update.
if not core.is_dir():
    raise RuntimeError(f"MeshCore dependency is missing at {core}")
if subprocess.run(git_apply + ["--reverse", "--check", str(patch)], env=git_env,
                  capture_output=True).returncode != 0:
    subprocess.run(git_apply + [str(patch)], env=git_env, check=True)
    print(f'Applied EasySkyMesh RX duty cycling to {env.subst("$PIOENV")}')
