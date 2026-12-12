// SPDX-License-Identifier: GPL-3.0-or-later
// The host's clock belongs to the OS (NTP, an RTC), even when the node runs as root:
// ClockFloorRTC's mirror of an accepted mesh / app time into the system clock
// (settimeofday, renamed to this for the node's sources in CMakeLists.txt) is refused,
// as it is for an unprivileged process. The node keeps the time in its own clock offset.
#include <errno.h>

struct timeval;
int wada_node_settimeofday(const struct timeval* tv, const void* tz) {
  (void)tv;
  (void)tz;
  errno = EPERM;
  return -1;
}
