// SPDX-License-Identifier: GPL-3.0-or-later
// One WADAMESH at a time on a data folder (#980).
//
// The LCD program (wadamesh-zero: the boot service's copy, the launcher icon's copy or
// one started by hand) and the desktop app (wadamesh-gtk, or the SDL2 wadamesh-desktop
// through wadamesh-hdmi) share one settings folder and one radio link. Whoever runs
// holds an flock on $WADA_DATA_DIR/instance.lock, which also names it ("<kind> <pid>").
// The kernel lets go of an flock when its holder exits or crashes, so a crash never
// leaves it stuck. The shell scripts (web/zero/dist) read and take the same lock.
//
// Kinds: "service" (the boot service's LCD copy, which steps aside for the desktop
// app), "launcher" (the APPLaunch icon's copy), "lcd" (wadamesh-zero started by hand)
// and "desktop" (the HDMI desktop app).
#pragma once

#include <stdint.h>

struct WadaInstanceHolder {
  char kind[16];   // "" when it could not be read
  long pid;        // 0 when unknown
};

// Takes the lock for `kind`: an fd that keeps it until exit (closed on exec), -1 when
// another program holds it (*holder, if given, says which), or -2 when the lock file
// cannot be made (a read-only folder: run unguarded rather than not at all). A lock
// handed over an exec (wadaInstanceLockKeepOnExec) is picked up again here.
int  wadaInstanceLock(const char* data_dir, const char* kind, WadaInstanceHolder* holder);
// The same, retrying for up to timeout_ms (0: forever) while another program lets go.
int  wadaInstanceLockWait(const char* data_dir, const char* kind, uint32_t timeout_ms,
                          WadaInstanceHolder* holder);
// Who holds it now; false when nobody does.
bool wadaInstanceHeld(const char* data_dir, WadaInstanceHolder* holder);
// Before an execv of the program itself (a restart): the lock stays held across it.
void wadaInstanceLockKeepOnExec(int fd);
