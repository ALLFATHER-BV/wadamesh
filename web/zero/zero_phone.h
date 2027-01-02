// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
// The Cardputer Zero's phone app link (#984), for wadamesh-zero's and wadamesh-gtk's Remote
// pages (zero_phone.cpp). The companion serves one client at a time; on, its TCP port
// (localhost-only otherwise) opens to the LAN and WADAMESH drops its own connection, so the
// MeshCore phone app can take the radio. Off closes the port, restarts the companion (a
// phone still connected would keep it) and WADAMESH connects again. Not saved: it starts
// off. The switching runs `wadamesh-radio phone on PORT|off` off the UI thread.
// The port (saved, 5000 by default) is the companion's only while the link is on;
// WADAMESH's own connection stays on 5000.
#include <stdint.h>
#include <string>

// wadamesh-radio is installed and WADAMESH reaches its node over TCP (the companion).
bool wadaZeroPhoneLinkAvailable();
bool wadaZeroPhoneLinkOn();     // on (the phone app may have the radio), or switching on
bool wadaZeroPhoneLinkBusy();   // a switch is still running
// Starts switching it; false, with `err`, when it can't (another switch is running, or no
// wadamesh-radio). wadaZeroPhoneLinkPoll finishes it.
bool wadaZeroPhoneLinkSet(bool on, std::string& err);
// The phone app link's TCP port, kPhoneLinkPortMin..Max, saved in the data folder.
enum : int { kPhoneLinkPortDefault = 5000, kPhoneLinkPortMin = 1024, kPhoneLinkPortMax = 65535 };
int wadaZeroPhoneLinkPort();
// Saves it; false, with `err`, when it's out of range or the link is on (switch it off first).
bool wadaZeroPhoneLinkSetPort(int port, std::string& err);
// From the front end's main loop: a finished switch parks or resumes the mesh link, and
// what went wrong shows as an alert.
void wadaZeroPhoneLinkPoll();
// Changes with every state change, for the pages that show it.
uint32_t wadaZeroPhoneLinkGen();
// This device's IPv4 addresses, for the phone app: "192.168.1.20", "a, b"; "" when none.
std::string wadaZeroPhoneLinkAddress();
