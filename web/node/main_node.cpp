// SPDX-License-Identifier: GPL-3.0-or-later
// wadamesh-node: wadamesh's companion node (src/MyMesh.cpp) as a Linux / macOS daemon.
// It runs the mesh on a LoRa radio (an SX1262 on spidev, or a simulated channel) and
// serves the companion protocol over TCP, where the wadamesh front ends (and MeshCore
// companion apps) connect as they do to MeshCoreRPI.
#include <Arduino.h>
#include <SPIFFS.h>
#include <wada_host.h>
#include <helpers/SimpleMeshTables.h>
#include "target.h"
#include "../../src/DataStore.h"
#include "../../src/MyMesh.h"
#include "LinuxTcpSerialInterface.h"
#include "SimRadio.h"
#if NODE_HAS_SX1262
#include "SX1262LinuxRadio.h"
#endif

#include <atomic>
#include <cerrno>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <exception>
#include <string>
#include <unistd.h>

// Construction order matters (the mesh holds references to the rest): one translation unit.
NodeBoard board;
NodeRadio radio_driver;
static NodeRTCClock s_node_clock;
ClockFloorRTC rtc_clock(s_node_clock);
SensorManager sensors;
static NodeRNG fast_rng;
static SimpleMeshTables tables;
static DataStore store(SPIFFS, rtc_clock);
MyMesh the_mesh(radio_driver, fast_rng, rtc_clock, tables, store);

// The lazily coalesced writes (contacts, the companion sync history) go to disk before an exit.
void nodeFlushState() {
  the_mesh.flushContactsIfDirty();
  the_mesh.persistSyncHistoryNow();
}

static std::atomic<bool> g_stop{false};
static void onSignal(int) { g_stop = true; }

namespace {

struct Options {
  std::string data_dir = "wadamesh-node-data";
  std::string listen_host = "127.0.0.1";
  int listen_port = 5000;
  std::string radio = "sim";
  // Radio settings: applied (and saved, so companion apps see them) only when given.
  bool radio_override = false;
  float freq_mhz = 0, bw_khz = 0;
  int sf = 0, cr = 0, tx_dbm = 0;
  bool has_freq = false, has_bw = false, has_sf = false, has_cr = false, has_tx = false;
  SimRadio::Config sim;
#if NODE_HAS_SX1262
  LinuxRadioConfig sx;
#endif
};

const char* USAGE =
  "usage: wadamesh-node [options]\n"
  "  --data DIR            node state (identity, contacts, channels, prefs); default ./wadamesh-node-data\n"
  "  --listen [HOST:]PORT  companion protocol TCP address; default 127.0.0.1:5000\n"
  "  --radio sim|sx1262    the LoRa radio; default sim (sx1262: Linux only)\n"
  "  --freq MHZ --bw KHZ --sf N --cr N --tx DBM\n"
  "                        override the saved radio settings (also saved; Hz values accepted)\n"
  "sim radio:\n"
  "  --sim-port N          first UDP port of the simulated channel; default 47100\n"
  "  --sim-slots N         nodes the channel holds (ports N .. N+slots-1); default 16\n"
  "  --sim-debug           log every packet sent and heard\n"
  "sx1262 radio (defaults: the M5Stack Cap LoRa-1262 on a Cardputer Zero):\n"
  "  --spi-dev-prefix P    default /dev/spidev\n"
  "  --spi-bus N --spi-cs N --spi-speed HZ   default 0, 1, 8000000\n"
  "  --gpio-chip PATH      the GPIO character device the pins are on; default /dev/gpiochip0\n"
  "  --cs-pin N --reset-pin N --busy-pin N --irq-pin N --txen-pin N --rxen-pin N\n"
  "                        line offsets on it (-1 = none); default -1, 26, 22, 23, -1, -1\n"
  "  --tcxo-mv MV          DIO3 TCXO voltage, 0 = crystal; default 3000\n"
  "  --dio2-rf / --no-dio2-rf  DIO2 drives the RF switch; default on\n"
  "The RPI_* settings of MeshCoreRPI's environment file (RPI_SPI_BUS, RPI_RESET_PIN,\n"
  "RPI_USE_TCXO, RPI_TCXO_MV, RPI_FREQ_HZ, RPI_COMPANION_TCP_PORT, ...) are read as defaults.\n";

bool parseInt(const char* s, int& out) {
  if (!s || !*s) return false;
  char* end = nullptr;
  errno = 0;
  long v = strtol(s, &end, 0);
  if (errno || *end) return false;
  out = (int)v;
  return true;
}

bool parseFloat(const char* s, float& out) {
  if (!s || !*s) return false;
  char* end = nullptr;
  errno = 0;
  double v = strtod(s, &end);
  if (errno || *end) return false;
  out = (float)v;
  return true;
}

bool parseListen(const std::string& s, std::string& host, int& port) {
  std::string h = host, p = s;
  size_t colon = s.rfind(':');
  if (colon != std::string::npos) {
    h = s.substr(0, colon);
    p = s.substr(colon + 1);
    if (h.size() >= 2 && h.front() == '[' && h.back() == ']') h = h.substr(1, h.size() - 2);
  }
  int v = 0;
  if (!parseInt(p.c_str(), v) || v <= 0 || v > 65535) return false;
  host = h;
  port = v;
  return true;
}

// SetDio3AsTcxoCtrl voltage codes: the highest one not above the board's.
uint8_t tcxoCode(int mv) {
  static const int kTcxoMv[] = {1600, 1700, 1800, 2200, 2400, 2700, 3000, 3300};
  uint8_t code = 0;
  for (uint8_t i = 0; i < 8; ++i) {
    if (kTcxoMv[i] <= mv) code = i;
  }
  return code;
}

int envInt(const char* name, int def) {
  int v = 0;
  return parseInt(getenv(name), v) ? v : def;
}

void setFreq(Options& o, float v) { o.freq_mhz = v > 100000.0f ? v / 1e6f : v; o.has_freq = o.radio_override = true; }
void setBw(Options& o, float v) { o.bw_khz = v > 1000.0f ? v / 1e3f : v; o.has_bw = o.radio_override = true; }

void readEnvDefaults(Options& o) {
  o.listen_port = envInt("RPI_COMPANION_TCP_PORT", o.listen_port);
  int v = 0;
  if (parseInt(getenv("RPI_FREQ_HZ"), v)) setFreq(o, (float)v);
  if (parseInt(getenv("RPI_BW_HZ"), v)) setBw(o, (float)v);
  if (parseInt(getenv("RPI_SF"), v)) { o.sf = v; o.has_sf = o.radio_override = true; }
  if (parseInt(getenv("RPI_CR"), v)) { o.cr = v; o.has_cr = o.radio_override = true; }
  if (parseInt(getenv("RPI_TX_DBM"), v)) { o.tx_dbm = v; o.has_tx = o.radio_override = true; }
#if NODE_HAS_SX1262
  LinuxRadioConfig& c = o.sx;
  if (const char* p = getenv("RPI_SPI_DEV_PREFIX")) c.spi_dev_prefix = p;
  if (const char* p = getenv("RPI_GPIO_CHIP")) c.gpio_chip = p;
  c.spi_bus = envInt("RPI_SPI_BUS", c.spi_bus);
  c.spi_cs = envInt("RPI_SPI_CS", c.spi_cs);
  c.spi_speed_hz = envInt("RPI_SPI_SPEED_HZ", c.spi_speed_hz);
  c.cs_pin = envInt("RPI_CS_PIN", c.cs_pin);
  c.reset_pin = envInt("RPI_RESET_PIN", c.reset_pin);
  c.busy_pin = envInt("RPI_BUSY_PIN", c.busy_pin);
  c.irq_pin = envInt("RPI_IRQ_PIN", c.irq_pin);
  c.txen_pin = envInt("RPI_TXEN_PIN", c.txen_pin);
  c.rxen_pin = envInt("RPI_RXEN_PIN", c.rxen_pin);
  c.use_dio2_rf_switch = envInt("RPI_USE_DIO2_RF", c.use_dio2_rf_switch ? 1 : 0) != 0;
  c.use_dio3_tcxo = envInt("RPI_USE_TCXO", c.use_dio3_tcxo ? 1 : 0) != 0;
  if (parseInt(getenv("RPI_TCXO_MV"), v) && v > 0) c.tcxo_voltage = tcxoCode(v);
#endif
}

// 0: run, 1: exit 0 (help), -1: exit 2 (bad usage)
int parseArgs(int argc, char** argv, Options& o) {
#if NODE_HAS_SX1262
  // The Cap LoRa-1262 (CARDPUTER_ZERO.md): SPI0 CE1, RESET 26, BUSY 22, IRQ 23,
  // DIO2 RF switch, 3.0 V TCXO on DIO3.
  o.sx.spi_bus = 0;
  o.sx.spi_cs = 1;
  o.sx.cs_pin = -1;
  o.sx.reset_pin = 26;
  o.sx.busy_pin = 22;
  o.sx.irq_pin = 23;
  o.sx.use_dio2_rf_switch = true;
  o.sx.use_dio3_tcxo = true;
  o.sx.tcxo_voltage = tcxoCode(3000);
#endif
  readEnvDefaults(o);
  for (int i = 1; i < argc; i++) {
    const std::string a = argv[i];
    const char* val = (i + 1 < argc) ? argv[i + 1] : nullptr;
    auto needInt = [&](int& out) {
      if (!parseInt(val, out)) { fprintf(stderr, "wadamesh-node: %s needs a number\n", a.c_str()); return false; }
      i++;
      return true;
    };
    auto needFloat = [&](float& out) {
      if (!parseFloat(val, out)) { fprintf(stderr, "wadamesh-node: %s needs a number\n", a.c_str()); return false; }
      i++;
      return true;
    };
    float f = 0;
    if (a == "-h" || a == "--help") { fputs(USAGE, stdout); return 1; }
    else if (a == "--data" && val) { o.data_dir = val; i++; }
    else if (a == "--listen" && val) {
      if (!parseListen(val, o.listen_host, o.listen_port)) { fprintf(stderr, "wadamesh-node: bad --listen %s\n", val); return -1; }
      i++;
    }
    else if (a == "--radio" && val) { o.radio = val; i++; }
    else if (a == "--freq") { if (!needFloat(f)) return -1; setFreq(o, f); }
    else if (a == "--bw") { if (!needFloat(f)) return -1; setBw(o, f); }
    else if (a == "--sf") { if (!needInt(o.sf)) return -1; o.has_sf = o.radio_override = true; }
    else if (a == "--cr") { if (!needInt(o.cr)) return -1; o.has_cr = o.radio_override = true; }
    else if (a == "--tx") { if (!needInt(o.tx_dbm)) return -1; o.has_tx = o.radio_override = true; }
    else if (a == "--sim-port") { if (!needInt(o.sim.base_port)) return -1; }
    else if (a == "--sim-slots") { if (!needInt(o.sim.slots)) return -1; }
    else if (a == "--sim-debug") o.sim.debug = true;
#if NODE_HAS_SX1262
    else if (a == "--spi-dev-prefix" && val) { o.sx.spi_dev_prefix = val; i++; }
    else if (a == "--gpio-chip" && val) { o.sx.gpio_chip = val; i++; }
    else if (a == "--spi-bus") { if (!needInt(o.sx.spi_bus)) return -1; }
    else if (a == "--spi-cs") { if (!needInt(o.sx.spi_cs)) return -1; }
    else if (a == "--spi-speed") { if (!needInt(o.sx.spi_speed_hz)) return -1; }
    else if (a == "--cs-pin") { if (!needInt(o.sx.cs_pin)) return -1; }
    else if (a == "--reset-pin") { if (!needInt(o.sx.reset_pin)) return -1; }
    else if (a == "--busy-pin") { if (!needInt(o.sx.busy_pin)) return -1; }
    else if (a == "--irq-pin") { if (!needInt(o.sx.irq_pin)) return -1; }
    else if (a == "--txen-pin") { if (!needInt(o.sx.txen_pin)) return -1; }
    else if (a == "--rxen-pin") { if (!needInt(o.sx.rxen_pin)) return -1; }
    else if (a == "--tcxo-mv") {
      int mv = 0;
      if (!needInt(mv)) return -1;
      o.sx.use_dio3_tcxo = mv > 0;
      if (mv > 0) o.sx.tcxo_voltage = tcxoCode(mv);
    }
    else if (a == "--dio2-rf") o.sx.use_dio2_rf_switch = true;
    else if (a == "--no-dio2-rf") o.sx.use_dio2_rf_switch = false;
#endif
    else {
      fprintf(stderr, "wadamesh-node: unknown option %s\n%s", a.c_str(), USAGE);
      return -1;
    }
  }
  if (o.radio != "sim" && o.radio != "sx1262") {
    fprintf(stderr, "wadamesh-node: unknown radio %s (sim, sx1262)\n", o.radio.c_str());
    return -1;
  }
#if !NODE_HAS_SX1262
  if (o.radio == "sx1262") {
    fprintf(stderr, "wadamesh-node: the sx1262 radio needs Linux (spidev)\n");
    return -1;
  }
#endif
  return 0;
}

}  // namespace

int main(int argc, char** argv) {
  Options opt;
  int rc = parseArgs(argc, argv, opt);
  if (rc > 0) return 0;
  if (rc < 0) return 2;

  if (!wadaHostMkdirs(opt.data_dir)) {
    fprintf(stderr, "wadamesh-node: cannot create data dir %s: %s\n", opt.data_dir.c_str(), strerror(errno));
    return 1;
  }
  // Before the first file system use: compat's SPIFFS / NVS live under it.
  setenv("WADA_DATA_DIR", opt.data_dir.c_str(), 1);
  setvbuf(stdout, nullptr, _IOLBF, 0);

  signal(SIGPIPE, SIG_IGN);
  signal(SIGINT, onSignal);
  signal(SIGTERM, onSignal);

  SimRadio* sim = nullptr;
  NodeRadioBackend* backend = nullptr;
  if (opt.radio == "sim") {
    sim = new SimRadio(opt.sim);
    if (!sim->open()) {
      fprintf(stderr, "wadamesh-node: no free sim radio port in %d..%d\n", opt.sim.base_port,
              opt.sim.base_port + opt.sim.slots - 1);
      return 1;
    }
    backend = sim;
  }
#if NODE_HAS_SX1262
  else {
    backend = new SX1262LinuxRadio(opt.sx);
  }
#endif
  radio_driver.setBackend(backend);
  try {
    radio_driver.begin();
  } catch (const std::exception& e) {
    fprintf(stderr, "wadamesh-node: radio %s failed to start: %s\n", backend->driverName(), e.what());
    return 1;
  }

  SPIFFS.begin(true);
  rtc_clock.seedSystemClock();
  store.begin();
  the_mesh.begin(false);

  if (opt.radio_override) {
    NodePrefs* p = the_mesh.getNodePrefs();
    if (opt.has_freq) p->freq = opt.freq_mhz;
    if (opt.has_bw) p->bw = opt.bw_khz;
    if (opt.has_sf) p->sf = (uint8_t)opt.sf;
    if (opt.has_cr) p->cr = (uint8_t)opt.cr;
    if (opt.has_tx) p->tx_power_dbm = (int8_t)opt.tx_dbm;
    the_mesh.savePrefs();
    the_mesh.applyRadioFromPrefs();
  }

  LinuxTcpSerialInterface serial_interface(opt.listen_host, opt.listen_port);
  if (!serial_interface.open()) return 1;
  the_mesh.startInterface(serial_interface);

  const NodePrefs* p = the_mesh.getNodePrefs();
  char pub[9] = {0};
  for (int i = 0; i < 4; i++) snprintf(&pub[i * 2], 3, "%02x", the_mesh.self_id.pub_key[i]);
  printf("wadamesh-node: \"%s\" (%s) radio=%s", p->node_name, pub, backend->driverName());
  if (sim) printf(" slot=%d", sim->slot());
  printf(" %.3f MHz bw %.1f sf %u cr %u %d dBm, companion on %s:%d, data %s\n", p->freq, p->bw, p->sf, p->cr,
         p->tx_power_dbm, opt.listen_host.c_str(), opt.listen_port, opt.data_dir.c_str());

  while (!g_stop) {
    the_mesh.loop();
    sensors.loop();
    rtc_clock.tick();
    usleep(2000);
  }
  printf("wadamesh-node: stopping\n");
  nodeFlushState();
  fflush(nullptr);
  _exit(0);
}
