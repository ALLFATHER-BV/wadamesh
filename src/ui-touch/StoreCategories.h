// SPDX-License-Identifier: GPL-3.0-or-later
// Store > Apps categories (#1006): seven main categories, each split into
// subcategories. apps.json names them per app with short ids ("cat": "mesh",
// "sub": "routing"); the display names live here so they can be translated.
// Plain C, no LVGL: test/test_store_filter.cpp covers it with the catalog.
//
// An id this firmware does not know (a newer catalog, a typo) lands in "Other" at
// the end instead of hiding the app. Subcategory ids only have to be unique within
// their category ("traffic" is under both mesh and diag). The website reads the
// same ids from deploy/site/apps-info.json: keep the two lists in step.
#pragma once
#include <stdint.h>
#include <string.h>

namespace storecat {

struct Sub { const char* id; const char* name; };
struct Cat { const char* id; const char* name; const char* short_name; const Sub* subs; uint8_t n_subs; };

static const Sub kMeshSubs[] = {
  { "routing",   "Routing Analysis" },
  { "topology",  "Network Topology" },
  { "nodes",     "Node Monitoring" },
  { "protocol",  "Protocol Analysis" },
  { "traffic",   "Traffic Analysis" },
};
static const Sub kDiagSubs[] = {
  { "connectivity", "Connectivity Testing" },
  { "traffic",      "Traffic Analysis" },
  { "channel",      "Channel Monitoring" },
  { "logging",      "Logging" },
  { "errors",       "Error Monitoring" },
};
static const Sub kRfSubs[] = {
  { "signal",       "Signal Monitoring" },
  { "planning",     "RF Planning" },
  { "interference", "Interference Monitoring" },
  { "coverage",     "Coverage Mapping" },
};
static const Sub kOutdoorSubs[] = {
  { "trips",       "Trip Tracking" },
  { "gps",         "GPS Diagnostics" },
  { "instruments", "Outdoor Instruments" },
  { "mapping",     "Mapping & Geocaching" },
  { "weather",     "Weather Forecasting" },
};
static const Sub kCommsSubs[] = {
  { "emergency",   "Emergency Messaging" },
  { "communities", "Online Communities" },
  { "safety",      "Safety & Coordination" },
};
static const Sub kUtilsSubs[] = {
  { "calc",     "Calculators" },
  { "text",     "Text Processing" },
  { "reading",  "Reading & Reference" },
  { "media",    "Media Players" },
  { "tasks",    "Task Management" },
  { "security", "Security & Maintenance" },
  { "dev",      "Development Tools" },
};
static const Sub kGamesSubs[] = {
  { "arcade",   "Arcade" },
  { "puzzle",   "Puzzle" },
  { "strategy", "Strategy" },
  { "cards",    "Casino & Cards" },
};

#define STORECAT_N(a) (uint8_t)(sizeof(a) / sizeof((a)[0]))
// The short name labels the toolbar button, where a 240 px panel has room for a word.
static const Cat kCats[] = {
  { "mesh",    "Mesh Networking",      "Mesh",    kMeshSubs,    STORECAT_N(kMeshSubs) },
  { "diag",    "Network Diagnostics",  "Network", kDiagSubs,    STORECAT_N(kDiagSubs) },
  { "rf",      "Radio & RF Tools",     "Radio",   kRfSubs,      STORECAT_N(kRfSubs) },
  { "outdoor", "Outdoor & Navigation", "Outdoor", kOutdoorSubs, STORECAT_N(kOutdoorSubs) },
  { "comms",   "Communication",        "Comms",   kCommsSubs,   STORECAT_N(kCommsSubs) },
  { "utils",   "Utilities",            "Utilities", kUtilsSubs, STORECAT_N(kUtilsSubs) },
  { "games",   "Games",                "Games",   kGamesSubs,   STORECAT_N(kGamesSubs) },
};
#undef STORECAT_N

static const uint8_t kCatCount = (uint8_t)(sizeof(kCats) / sizeof(kCats[0]));
static const uint8_t kOther = kCatCount;    // the category (or subcategory) index of an unknown id
static const uint8_t kAll = 0xFF;           // the toolbar's "every category" filter
static const char* const kOtherName = "Other";

inline uint8_t catIndex(const char* id) {
  if (id && id[0])
    for (uint8_t i = 0; i < kCatCount; ++i)
      if (strcmp(kCats[i].id, id) == 0) return i;
  return kOther;
}

// kCats[cat].n_subs for an unknown id (and for any sub of an unknown category).
inline uint8_t subIndex(uint8_t cat, const char* id) {
  if (cat >= kCatCount) return 0;
  const Cat& c = kCats[cat];
  if (id && id[0])
    for (uint8_t i = 0; i < c.n_subs; ++i)
      if (strcmp(c.subs[i].id, id) == 0) return i;
  return c.n_subs;
}

inline const char* catName(uint8_t cat) { return cat < kCatCount ? kCats[cat].name : kOtherName; }
inline const char* catShortName(uint8_t cat) { return cat < kCatCount ? kCats[cat].short_name : kOtherName; }
inline const char* subName(uint8_t cat, uint8_t sub) {
  return cat < kCatCount && sub < kCats[cat].n_subs ? kCats[cat].subs[sub].name : kOtherName;
}

// The Apps list is grouped by this: by category when every category is shown, by
// subcategory inside one. Table order is list order, and "Other" (the highest
// index) is always last.
inline uint16_t groupOf(uint8_t cat, uint8_t sub, uint8_t filter) {
  return filter == kAll ? cat : sub;
}

}  // namespace storecat
