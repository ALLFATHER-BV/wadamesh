// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
// The Cardputer Zero's update check (CAP_FW_UPDATE_CHECK on wadamesh-zero and the Zero's
// wadamesh-gtk): the CardputerZero app store's newest `wadamesh` against the installed
// package. The store's APT index (Pages) is what its registry, and so the on-device
// AppStore, is built from; it keeps one version per app, the highest by Debian rules.
#include <stddef.h>

#define ZERO_STORE_PACKAGES_URL "https://cardputerzero.github.io/packages/dists/stable/main/binary-arm64/Packages"

// Debian version ordering (dpkg --compare-versions): < 0, 0 or > 0 as a is older,
// the same as or newer than b.
int zeroDebVersionCompare(const char* a, const char* b);
// The highest Version of `pkg` (arm64 or all) in an APT Packages index; false when absent.
bool zeroPackagesLatest(const char* text, size_t len, const char* pkg, char* out, size_t cap);
// The installed package's version (dpkg-query); false when it is not installed.
// Blocking: call off the UI thread.
bool zeroInstalledVersion(const char* pkg, char* out, size_t cap);
// The store's newest version of `pkg`: 1 found, 0 not in the store, -1 the fetch failed.
// Blocking (network): call off the UI thread.
int zeroStoreLatest(const char* pkg, char* out, size_t cap);
