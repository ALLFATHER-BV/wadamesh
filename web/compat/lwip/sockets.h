// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
// lwIP's BSD socket API is the host's own (native builds: the MQTT bridge's socket probe).
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <sys/ioctl.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <unistd.h>
