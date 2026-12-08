// SPDX-License-Identifier: GPL-3.0-or-later
// One WADAMESH at a time on a data folder (#980).
//
// The LCD program (wadamesh-zero: the boot service's copy, the launcher icon's copy or
// one started by hand) and the desktop app (wadamesh-gtk) share one settings folder and
// one radio link. Whoever runs holds an flock on $WADA_DATA_DIR/instance.lock, which
// also names it ("<kind> <pid>"). The kernel lets go of an flock when its holder exits
// or crashes, so a crash never leaves it stuck. The file stays behind with the last
// holder's name in it: the programs ask the lock itself (wadaInstanceHeld), and a script
// that only reads the file (wadamesh-hdmi --status) checks that the pid still runs the
// program it names.
//
// Kinds: "service" (the boot service's LCD copy, which steps aside for the desktop
// app), "launcher" (the APPLaunch icon's copy), "lcd" (wadamesh-zero started by hand)
// and "desktop" (the HDMI desktop app).
#pragma once

#include <stdint.h>
#include <string>
#include <vector>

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

// Copies that don't hold the lock (the SDL2 wadamesh-desktop, a copy with a data folder
// of its own on the same radio) show up in the process table. Linux only: elsewhere
// these find nothing.
// A process's command line; empty once it's gone (a zombie has none).
std::vector<std::string> wadaProcArgv(long pid);
// What a command line runs: its program, or the script a shell runs
// ("/bin/sh /usr/bin/wadamesh-launch" runs "wadamesh-launch").
std::string wadaProcProg(const std::vector<std::string>& argv);
std::string wadaProcProg(long pid);
// A process's parent; 0 when unknown.
long wadaProcParent(long pid);
// The data folder a running desktop copy uses (canonical), from its environment, as it
// picks it: WADA_DATA_DIR, else wadamesh-gtk's $XDG_DATA_HOME/wadamesh (default
// ~/.local/share/wadamesh), or the SDL2 wadamesh-desktop's wadamesh-data where it runs.
// "" when its environment can't be read.
std::string wadaProcDataDir(long pid);
// Whether a running wadamesh-gtk has WADAMESH: it holds the lock on its data folder.
// One that is starting, showing why it doesn't open or asking to take over holds none.
// True when its data folder can't be told: as if it did.
bool wadaProcHoldsLock(long pid);

// realpath(), or the path as given when it can't be resolved.
std::string wadaRealPath(const std::string& path);
// A node, to compare: "tcp HOST:PORT" or "serial PATH"; "" for the demo mesh. kind and
// arg as after --tcp / --serial ("tcp", "127.0.0.1:5000").
std::string wadaLinkKey(const std::string& kind, const std::string& arg);
// The node a WADAMESH command line names (the last --tcp / --serial), as wadaLinkKey().
std::string wadaLinkOf(const std::vector<std::string>& argv);
