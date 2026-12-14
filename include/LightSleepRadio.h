// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#if defined(WADA_EXPERIMENTAL_PM_SLEEP)
#include <Arduino.h>
#include <driver/gpio.h>

template <typename Wrapper, int IrqPin>
class LightSleepRadio : public Wrapper {
  static_assert(GPIO_IS_VALID_GPIO(IrqPin), "Light-sleep recovery needs a direct radio GPIO");

public:
  using Wrapper::Wrapper;

  void recoverRxAfterPark() {
    this->radioAcquire();
    _recovering_rx = true;
    this->pollRxIfNoIrq();
    _recovering_rx = false;
    this->radioRelease();
  }

  bool pollRxDone() override {
#if defined(WADA_RX_POWER_SAVING)
    if (this->rxDutyCycleActive()) return Wrapper::pollRxDone();
#endif
    // Keep native IRQs during normal RX and query the radio only after a park.
    return _recovering_rx && digitalRead(IrqPin) == HIGH && Wrapper::pollRxDone();
  }

private:
  bool _recovering_rx = false;
};
#else
template <typename Wrapper, int IrqPin>
using LightSleepRadio = Wrapper;
#endif
