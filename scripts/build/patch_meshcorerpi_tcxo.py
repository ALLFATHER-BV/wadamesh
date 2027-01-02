#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Let MeshCoreRPI's companion set the SX1262's TCXO voltage (RPI_TCXO_MV, in mV).

The pinned source always uses 1.8 V; the Cap LoRa-1262's TCXO is a 3.0 V part. Applied by
web/fetch-deps.sh. Drop it once the pin has the setting.

  patch_meshcorerpi_tcxo.py --patch-file .../host/rpi_native_cli/src/target_linux.cpp

Exits non-zero if the source isn't what it expects.
"""
import sys

OLD = "  g_cfg.use_dio3_tcxo = use_dio3_tcxo;\n"
NEW = OLD + """  // DIO3 TCXO supply in mV (e.g. 3000 for M5Stack's Cap LoRa-1262); unset: 1.8 V, as before.
  if (const char* mv_env = std::getenv("RPI_TCXO_MV")) {
    static const int kTcxoMv[] = {1600, 1700, 1800, 2200, 2400, 2700, 3000, 3300};
    const int mv = std::atoi(mv_env);
    for (uint8_t i = 0; mv > 0 && i < 8; ++i) {
      if (kTcxoMv[i] <= mv) g_cfg.tcxo_voltage = i;
    }
  }
"""


def main():
    if len(sys.argv) != 3 or sys.argv[1] != "--patch-file":
        sys.exit(__doc__)
    path = sys.argv[2]
    with open(path, encoding="utf-8") as f:
        src = f.read()
    if "RPI_TCXO_MV" in src:
        print("  ok  MeshCoreRPI has RPI_TCXO_MV")
        return
    if src.count(OLD) != 1:
        sys.exit("patch_meshcorerpi_tcxo: %s isn't the source expected; check the pin" % path)
    with open(path, "w", encoding="utf-8") as f:
        f.write(src.replace(OLD, NEW))
    print("  patched MeshCoreRPI: RPI_TCXO_MV")


if __name__ == "__main__":
    main()
