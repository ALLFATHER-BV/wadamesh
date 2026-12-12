// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
// The part of Adafruit RTClib that src/MyMesh.h's include chain reaches: DateTime from
// a UNIX time, in UTC. No RTC chips on a host.
#include <stdint.h>
#include <time.h>

class DateTime {
  struct tm _tm = {};
public:
  explicit DateTime(uint32_t t = 0) {
    time_t tt = (time_t)t;
    gmtime_r(&tt, &_tm);
  }
  uint16_t year() const { return (uint16_t)(_tm.tm_year + 1900); }
  uint8_t month() const { return (uint8_t)(_tm.tm_mon + 1); }
  uint8_t day() const { return (uint8_t)_tm.tm_mday; }
  uint8_t hour() const { return (uint8_t)_tm.tm_hour; }
  uint8_t minute() const { return (uint8_t)_tm.tm_min; }
  uint8_t second() const { return (uint8_t)_tm.tm_sec; }
  uint8_t dayOfTheWeek() const { return (uint8_t)_tm.tm_wday; }
  uint32_t unixtime() const { return (uint32_t)timegm(const_cast<struct tm*>(&_tm)); }
};
