// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <stdint.h>
struct ChannelDetails { struct { uint8_t hash[1]; uint8_t secret[32]; } channel; char name[32]; };
