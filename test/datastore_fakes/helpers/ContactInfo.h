// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <helpers/IdentityStore.h>
struct ContactInfo {
  mesh::Identity id;
  char name[32];
  uint8_t type, flags, out_path_len;
  uint8_t out_path[64];
  uint32_t last_advert_timestamp, lastmod;
  int32_t gps_lat, gps_lon;
  uint32_t sync_since;
};
