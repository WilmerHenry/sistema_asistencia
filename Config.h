#ifndef CONFIG_H
#define CONFIG_H

#include <Arduino.h>

// ----------------------------------------------------------------
// Las constantes de texto se declaran extern aquí y se definen
// en Config.cpp — esto evita el error "multiple definition"
// cuando este header es incluido por varios archivos.
// ----------------------------------------------------------------

// --- RED ---
extern const char* WIFI_SSID;
extern const char* WIFI_PASS;

// --- SUPABASE ---
extern const char* SB_URL;
extern const char* SB_KEY;

// --- PINES ---
#define PN532_SDA  21
#define PN532_SCL  22
#define FINGER_RX  16
#define FINGER_TX  17

// --- TIEMPO ---
#define NTP_SERVER            "pool.ntp.org"
#define GMT_OFFSET_SEC        -18000L   // UTC-5 (Perú)

// --- ENROLAMIENTO ---
#define ENROLL_TIMEOUT_MS      10000UL  // 10s para colocar el dedo
#define ENROLL_REMOVE_MS        8000UL  // 8s para retirar el dedo

// --- COOLDOWN ENTRE MARCAJES ---
#define COOLDOWN_MS           300000UL  // 5 minutos

// --- VINCULO HUELLA → CREDENCIAL ---
struct VinculoInfo {
    String id_credencial;   // id_credencial biométrico
    String fk_trabajador;
};

#endif