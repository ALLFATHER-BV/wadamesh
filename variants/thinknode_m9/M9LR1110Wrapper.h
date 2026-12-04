// SPDX-License-Identifier: GPL-3.0-or-later
//
// ThinkNode M9 LR1110 wrapper and AGC reset helper.
// Lives in variants/thinknode_m9/ (mirroring variants/lilygo_tlora_pager/'s
// CustomLR1121Wrapper.h) and includes the core library's headers via angle
// brackets so nothing under src/helpers/radiolib/ shadows core headers on
// SX1262 builds.
#pragma once

#include <helpers/radiolib/CustomLR1110.h>
#include <helpers/radiolib/RadioLibWrappers.h>
#include "M9RxDutyCycle.h"
#if defined(ESP32)
#include <esp_system.h>
#endif

#ifndef USE_LR1110
#define USE_LR1110 1
#endif

// Full receiver reset for the M9's LR1110.
// Per Semtech's lr11xx_driver reference (SWDR001 lr11xx_system.h):
// - Wake from warm sleep into STDBY_RC (0x00).
// - Re-apply SetTcxoMode in STDBY_RC because warm sleep powers down DIO3 VTCXO.
// - SetRegMode (DC-DC) MUST be called in STDBY_RC.
// - Calibrate(0x3F) runs directly from STDBY_RC (the chip powers TCXO/XOSC
//   internally as needed and returns to STDBY_RC on exit).
inline void m9Lr11x0ResetAGC(LR11x0* radio, float freqMHz, bool rx_boost_gain) {
  radio->sleep(true, 0);
  radio->standby(RADIOLIB_LR11X0_STANDBY_RC, true);
#if defined(LR11X0_DIO3_TCXO_VOLTAGE)
  if ((LR11X0_DIO3_TCXO_VOLTAGE) > 0.0f) {
    radio->setTCXO(LR11X0_DIO3_TCXO_VOLTAGE);
  }
#endif
  radio->setRegulatorDCDC();
  radio->calibrate(RADIOLIB_LR11X0_CALIBRATE_ALL);
  radio->calibrateImageRejection(freqMHz - 4.0f, freqMHz + 4.0f);
  radio->setRxBoostedGainMode(rx_boost_gain);
}

class M9LR1110Radio : public CustomLR1110 {
public:
  M9LR1110Radio(Module* module) : CustomLR1110(module) { }

  RadioLibTime_t getTimeOnAir(size_t len) override {
    // getTimeOnAir() would query the modem over SPI while it may be asleep.
    return getToA(len, RADIOLIB_MODEM_LORA);
  }

  int16_t startReceive() override {
    const int16_t err = stopRxDutyCycle();
    return err == RADIOLIB_ERR_NONE ? CustomLR1110::startReceive() : err;
  }

  bool rxDutyIrqPending() const {
    return mod->hal->digitalRead(mod->getIrq()) != 0;
  }

  int16_t startRxDutyCycle() {
    // Old transceiver firmware cannot hold DIO1 low while sleeping.
    if (versionCombined < 0x0308) return RADIOLIB_ERR_UNSUPPORTED;

    M9RxDutyCycle window{};
    if (!m9RxDutyCycle(spreadingFactor, bandwidthKhz, preambleLengthLoRa,
                       tcxoDelay + 1000, window)) return RADIOLIB_ERR_INVALID_SLEEP_PERIOD;

    int16_t err = standby(RADIOLIB_LR11X0_STANDBY_RC, true);
    RADIOLIB_ASSERT(err);
    _rx_duty_clock_changed = true;
    err = configLfClock(RADIOLIB_LR11X0_LF_CLK_RC | RADIOLIB_LR11X0_LF_BUSY_RELEASE_ENABLED);
    RADIOLIB_ASSERT(err);

    RadioModeConfig_t config{};
    config.receive.timeout = RADIOLIB_LR11X0_RX_TIMEOUT_INF;
    config.receive.irqFlags = RADIOLIB_IRQ_RX_DEFAULT_FLAGS | (1UL << RADIOLIB_IRQ_PREAMBLE_DETECTED);
    config.receive.irqMask = (1UL << RADIOLIB_IRQ_RX_DONE) | (1UL << RADIOLIB_IRQ_TIMEOUT) |
                             (1UL << RADIOLIB_IRQ_CRC_ERR) | (1UL << RADIOLIB_IRQ_HEADER_ERR);
    err = stageMode(RADIOLIB_RADIO_MODE_RX, &config);
    RADIOLIB_ASSERT(err);
    return setRxDutyCycle(window.rx_ticks, window.sleep_ticks, RADIOLIB_LR11X0_RX_DUTY_CYCLE_MODE_RX);
  }

  int16_t stopRxDutyCycle() {
    if (!_rx_duty_clock_changed) return RADIOLIB_ERR_NONE;
    const int16_t standby_err = standby(RADIOLIB_LR11X0_STANDBY_RC, true);
    RADIOLIB_ASSERT(standby_err);
    const int16_t clock_err = configLfClock(RADIOLIB_LR11X0_LF_CLK_RC |
                                           RADIOLIB_LR11X0_LF_BUSY_RELEASE_DISABLED);
    if (clock_err == RADIOLIB_ERR_NONE) _rx_duty_clock_changed = false;
    return clock_err;
  }

private:
  bool _rx_duty_clock_changed = false;
};

class M9LR1110Wrapper : public RadioLibWrapper {
public:
  M9LR1110Wrapper(M9LR1110Radio& radio, mesh::MainBoard& board) : RadioLibWrapper(radio, board) { }

  void setParams(float freq, float bw, uint8_t sf, uint8_t cr) override {
    radioAcquire();
    if (rxDutyCycleActive()) idle();
    _rx_duty_failures = 0;
    ((CustomLR1110 *)_radio)->setFrequency(freq);
    ((CustomLR1110 *)_radio)->setSpreadingFactor(sf);
    ((CustomLR1110 *)_radio)->setBandwidth(bw);
    ((CustomLR1110 *)_radio)->setCodingRate(cr);
    updatePreamble(sf);
    PacketMillis pm = calcMaxPacketMillis(sf, bw, cr, preambleLengthForSF(sf));
    ((CustomLR1110 *)_radio)->setPreambleMillis(pm.preambleMillis);
    ((CustomLR1110 *)_radio)->setMaxPayloadMillis(pm.payloadMillis);
    radioRelease();
  }

  bool isReceivingPacket() override {
    auto* radio = static_cast<M9LR1110Radio*>(_radio);
    return rxDutyCycleActive() ? radio->rxDutyIrqPending() : radio->isReceiving();
  }

  float getCurrentRSSI() override {
    radioAcquire();
    float rssi = -120;
    if (!rxDutyCycleActive()) {
      rssi = -110;
      ((CustomLR1110 *)_radio)->getRssiInst(&rssi);
    }
    radioRelease();
    return rssi;
  }

  uint32_t getEstAirtimeFor(int len_bytes) override {
    auto airtime = RadioLibWrapper::getEstAirtimeFor(len_bytes);
    return airtime < 200 ? 200 : airtime;
  }

  void onSendFinished() override {
    radioAcquire();
    RadioLibWrapper::onSendFinished();
    _radio->setPreambleLength(preambleLengthForSF(getSpreadingFactor()));
    radioRelease();
  }

  float packetScore(float snr, int packet_len) override {
    int sf = getSpreadingFactor();
    return packetScoreInt(snr, sf, packet_len);
  }

  uint8_t getSpreadingFactor() const override {
    return ((CustomLR1110 *)_radio)->getSpreadingFactor();
  }

  void powerOff() override {
    rxQueueEnable(false);
    radioAcquire();
    if (rxDutyCycleActive()) idle();
    ((CustomLR1110 *)_radio)->sleep(false, 0);
    radioRelease();
  }

  bool pollRxDone() override {
    auto* radio = static_cast<M9LR1110Radio*>(_radio);
    if (rxDutyCycleActive()) return radio->rxDutyIrqPending();
    return (radio->getIrqStatus() & RADIOLIB_LR11X0_IRQ_RX_DONE) != 0;
  }

#if defined(ESP32)
  // Avoid 248 SPI RSSI mode-switching transactions at boot; use ESP32-S3 hardware TRNG.
  uint32_t getRngSeed() {
    return esp_random() & 0x7FFFFFFFu;
  }
#endif

  bool setRxBoostedGainMode(bool en) override {
    radioAcquire();
    if (rxDutyCycleActive()) idle();
    const bool ok = ((CustomLR1110 *)_radio)->setRxBoostedGainMode(en) == RADIOLIB_ERR_NONE;
    radioRelease();
    return ok;
  }

  bool getRxBoostedGainMode() const override {
    return ((CustomLR1110 *)_radio)->getRxBoostedGainMode();
  }

  void doResetAGC() override {
    m9Lr11x0ResetAGC((LR11x0 *)_radio, ((CustomLR1110 *)_radio)->getFreqMHz(), getRxBoostedGainMode());
  }

protected:
  int16_t armRxDutyCycle() override {
    return static_cast<M9LR1110Radio*>(_radio)->startRxDutyCycle();
  }

  int16_t stopRxDutyCycleHardware() override {
    return static_cast<M9LR1110Radio*>(_radio)->stopRxDutyCycle();
  }
};
