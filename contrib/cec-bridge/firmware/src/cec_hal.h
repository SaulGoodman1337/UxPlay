// Hardware-Abstraktion für den CEC-Bustreiber: zwei One-Shot-Timer, deren
// Callbacks im Interrupt laufen (ESP32-S2: Timergruppe 0, Level-3-ISR im IRAM).
// Damit hängt das Bit-Timing nicht an Tasks wie WLAN (Prio 23) oder esp_timer.
#pragma once
#include <stdint.h>

namespace cec_hal {

// Callback im ISR-Kontext; Rückgabe true = höher priorisierter Task wurde geweckt
typedef bool (*oneshot_cb_t)();

bool oneshot_init(int id, oneshot_cb_t cb);       // id 0 oder 1
void oneshot_start(int id, int64_t delay_us);     // ISR-fest, ersetzt laufenden Alarm
void oneshot_stop(int id);                        // ISR-fest

}  // namespace cec_hal
