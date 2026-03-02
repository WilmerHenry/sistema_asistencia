#include <WiFi.h>
#include <time.h>
#include <map>
#include "Config.h"
#include "Hardware_Service.h"
#include "Supabase_Service.h"

HardwareService hw;
SupabaseService db;

// Cache: slot AS608 → {id_credencial biométrico, fk_trabajador}
std::map<int, VinculoInfo> vinculos;

// Cooldown para evitar doble marcaje sin retirar el dedo
unsigned long ultimoMarcajeMs = 0;

// Prototipos funciones principales
void registrarNuevaDedo(String fk_trabajador);
void marcarAsistencia(String id_credencial, String fk_trabajador);
int  buscarSlotDisponible();
bool esperarNTPValido();

// Prototipos UI
void ui_pantallaBienvenida();
void ui_pantallaEspera();
void ui_pantallaExito(String hora);
void ui_pantallaError(String linea1, String linea2 = "");
void ui_pantallaInfo(String titulo, String linea1, String linea2 = "", String linea3 = "");
void ui_pantallaRegistro(String paso);
void ui_barraProgreso(int paso, int total);

// ================================================================
//  SETUP
// ================================================================
void setup() {
    Serial.begin(115200);

    // WiFi primero — antes de inicializar periféricos
    WiFi.setSleep(false);
    WiFi.begin(WIFI_SSID, WIFI_PASS);
    int t = 0;
    while (WiFi.status() != WL_CONNECTED && t < 25) {
        delay(500); t++; Serial.print(".");
    }
    Serial.println();

    // Inicializar hardware (pantalla, huella, NFC)
    // La config TFT está en hw.init() — no se toca
    hw.init();

    if (WiFi.status() != WL_CONNECTED) {
        ui_pantallaError("Sin conexion WiFi", "Reiniciando...");
        delay(3000);
        ESP.restart();
    }

    // Mostrar pantalla de arranque con progreso
    hw.limpiar();
    hw.tft.setTextColor(ST77XX_CYAN);
    hw.tft.setTextSize(1);
    hw.tft.setCursor(0, 0);
    hw.tft.println("  SISTEMA ASISTENCIA");
    hw.tft.println("  ==================");
    hw.tft.setTextColor(ST77XX_WHITE);
    hw.tft.println("");

    hw.tft.setTextColor(ST77XX_GREEN);
    hw.tft.print("[OK] ");
    hw.tft.setTextColor(ST77XX_WHITE);
    hw.tft.println("WiFi conectado");

    // NTP
    configTime(GMT_OFFSET_SEC, 0, NTP_SERVER);
    hw.tft.setTextColor(ST77XX_YELLOW);
    hw.tft.print("[ ] ");
    hw.tft.setTextColor(ST77XX_WHITE);
    hw.tft.println("Sincronizando hora...");

    if (!esperarNTPValido()) {
        ui_pantallaError("Error NTP", "Reiniciando...");
        delay(3000);
        ESP.restart();
    }

    // Actualizar línea NTP a OK
    hw.tft.setTextColor(ST77XX_GREEN);
    hw.tft.print("[OK] ");
    hw.tft.setTextColor(ST77XX_WHITE);
    hw.tft.println("Hora sincronizada");

    // Validar equipo por MAC
    hw.tft.setTextColor(ST77XX_YELLOW);
    hw.tft.print("[ ] ");
    hw.tft.setTextColor(ST77XX_WHITE);
    hw.tft.println("Validando equipo...");

    if (!db.validarEquipo(WiFi.macAddress())) {
        ui_pantallaError("MAC no registrada", "Contacte al admin");
        while (true) delay(5000);
    }

    hw.tft.setTextColor(ST77XX_GREEN);
    hw.tft.print("[OK] ");
    hw.tft.setTextColor(ST77XX_WHITE);
    hw.tft.println("Equipo autorizado");

    // Cargar huellas desde Supabase
    hw.tft.setTextColor(ST77XX_YELLOW);
    hw.tft.print("[ ] ");
    hw.tft.setTextColor(ST77XX_WHITE);
    hw.tft.println("Cargando huellas...");

    hw.finger.emptyDatabase();
    db.cargarHuellasEnSensor(hw, vinculos);

    hw.tft.setTextColor(ST77XX_GREEN);
    hw.tft.print("[OK] ");
    hw.tft.setTextColor(ST77XX_WHITE);
    hw.tft.println("Listo!");

    delay(1500);

    // Pantalla principal de espera
    ui_pantallaBienvenida();
}

// ================================================================
//  LOOP
// ================================================================
void loop() {

    // ── NFC → Protocolo de registro de huella ───────────────────
    uint8_t uid[7] = {0};
    uint8_t uidLen  = 0;
    if (hw.nfc && hw.nfc->readPassiveTargetID(PN532_MIFARE_ISO14443A, uid, &uidLen, 40)) {

        String nfcUID = "";
        for (uint8_t i = 0; i < uidLen; i++) {
            nfcUID += (uid[i] < 0x10 ? "0" : "") + String(uid[i], HEX);
            if (i < uidLen - 1) nfcUID += ":";
        }
        nfcUID.toUpperCase();

        // Mostrar que se detectó la tarjeta
        ui_pantallaInfo("TARJETA DETECTADA",
                        "Verificando...", "", "");

        String datos = db.obtenerDatosPorNFC(nfcUID);
        if (datos == "") {
            ui_pantallaError("Tarjeta no", "registrada en sistema");
            delay(2500);
            ui_pantallaBienvenida();
            return;
        }

        int    sep     = datos.indexOf('|');
        String fk_trab = datos.substring(sep + 1);

        registrarNuevaDedo(fk_trab);

        ui_pantallaBienvenida();
        delay(500);
        return;
    }

    // ── Huella → Marcar asistencia ───────────────────────────────
    if (hw.finger.getImage() == FINGERPRINT_OK) {

        // Cooldown activo
        if (millis() - ultimoMarcajeMs < COOLDOWN_MS) {
            while (hw.finger.getImage() != FINGERPRINT_NOFINGER) delay(50);
            return;
        }

        if (hw.finger.image2Tz() == FINGERPRINT_OK) {
            if (hw.finger.fingerFastSearch() == FINGERPRINT_OK) {
                int slot      = hw.finger.fingerID;
                int confianza = hw.finger.confidence;

                Serial.println("[HUELLA] Slot:" + String(slot) + " C:" + String(confianza));

                // Obtener credencial biométrica vinculada
                String id_cred_bio = "";
                String fk_trab     = "";
                if (vinculos.count(slot)) {
                    id_cred_bio = vinculos[slot].id_credencial;
                    fk_trab     = vinculos[slot].fk_trabajador;
                } else {
                    ui_pantallaInfo("IDENTIFICANDO...",
                                   "Consultando base", "de datos...", "");
                    hw.finger.loadModel(slot);
                    String templateHex = hw.obtenerTemplateHex();
                    if (templateHex.length() > 0) {
                        String datos = db.obtenerCredBioPorHuella(templateHex);
                        if (datos != "") {
                            int sep = datos.indexOf('|');
                            id_cred_bio = datos.substring(0, sep);
                            fk_trab     = datos.substring(sep + 1);
                            VinculoInfo vi;
                            vi.id_credencial = id_cred_bio;
                            vi.fk_trabajador = fk_trab;
                            vinculos[slot] = vi;
                        }
                    }
                }

                if (id_cred_bio != "") {
                    marcarAsistencia(id_cred_bio, fk_trab);
                } else {
                    ui_pantallaError("Huella sin", "credencial asociada");
                    delay(2500);
                }

            } else {
                ui_pantallaError("Huella no", "reconocida");
                delay(2000);
            }
        }

        // Esperar retiro del dedo
        unsigned long t0 = millis();
        while (hw.finger.getImage() != FINGERPRINT_NOFINGER) {
            delay(50);
            if (millis() - t0 > 5000) break;
        }
        delay(300);
        ui_pantallaBienvenida();
    }
}

// ================================================================
//  REGISTRO DE NUEVA HUELLA
// ================================================================
void registrarNuevaDedo(String fk_trabajador) {

    // ── Captura 1 ─────────────────────────────────────────────
    ui_pantallaRegistro("PASO 1 de 2");
    ui_barraProgreso(1, 2);

    unsigned long t0 = millis();
    while (hw.finger.getImage() != FINGERPRINT_OK) {
        delay(50);
        if (millis() - t0 > ENROLL_TIMEOUT_MS) {
            ui_pantallaError("Tiempo agotado", "Intente de nuevo");
            delay(2000); return;
        }
    }
    if (hw.finger.image2Tz(1) != FINGERPRINT_OK) {
        ui_pantallaError("Imagen no clara", "Intente de nuevo");
        delay(2000); return;
    }

    ui_pantallaInfo("PASO 1 OK",
                    "Retire el dedo", "y vuelva a", "colocarlo");
    t0 = millis();
    while (hw.finger.getImage() != FINGERPRINT_NOFINGER) {
        delay(50);
        if (millis() - t0 > ENROLL_REMOVE_MS) break;
    }
    delay(400);

    // ── Captura 2 ─────────────────────────────────────────────
    ui_pantallaRegistro("PASO 2 de 2");
    ui_barraProgreso(2, 2);

    t0 = millis();
    while (hw.finger.getImage() != FINGERPRINT_OK) {
        delay(50);
        if (millis() - t0 > ENROLL_TIMEOUT_MS) {
            ui_pantallaError("Tiempo agotado", "Intente de nuevo");
            delay(2000); return;
        }
    }
    if (hw.finger.image2Tz(2) != FINGERPRINT_OK) {
        ui_pantallaError("Imagen no clara", "Intente de nuevo");
        delay(2000); return;
    }

    // ── Crear modelo ──────────────────────────────────────────
    if (hw.finger.createModel() != FINGERPRINT_OK) {
        ui_pantallaError("Huellas no", "coinciden. Reintente");
        delay(2500); return;
    }

    // ── Verificar duplicado ───────────────────────────────────
    if (hw.finger.fingerFastSearch() == FINGERPRINT_OK) {
        ui_pantallaError("Huella duplicada", "Ya esta registrada");
        delay(2500); return;
    }

    // ── Leer template ─────────────────────────────────────────
    ui_pantallaInfo("PROCESANDO...",
                    "Leyendo huella...", "", "");

    String templateHex = hw.obtenerTemplateHex();

    // ── Guardar en sensor ─────────────────────────────────────
    int slot = buscarSlotDisponible();
    if (hw.finger.storeModel(slot) != FINGERPRINT_OK) {
        ui_pantallaError("Error en sensor", "Contacte al admin");
        delay(2000); return;
    }

    if (templateHex.length() == 0) {
        ui_pantallaError("Error leyendo", "huella. Reintente");
        delay(2000); return;
    }

    // ── Subir a Supabase ──────────────────────────────────────
    ui_pantallaInfo("GUARDANDO...",
                    "Conectando con", "servidor...", "");

    String id_cred_bio = db.crearCredencialBiometrico(fk_trabajador, templateHex);

    if (id_cred_bio != "") {
        VinculoInfo vi;
        vi.id_credencial = id_cred_bio;
        vi.fk_trabajador = fk_trabajador;
        vinculos[slot] = vi;

        // Pantalla de éxito de registro
        hw.limpiar();
        hw.tft.setTextColor(ST77XX_GREEN);
        hw.tft.setTextSize(1);
        hw.tft.setCursor(0, 10);
        hw.tft.println("  ==================");
        hw.tft.println("   HUELLA GUARDADA  ");
        hw.tft.println("  ==================");
        hw.tft.println("");
        hw.tft.setTextColor(ST77XX_WHITE);
        hw.tft.println("  Registro exitoso");
        hw.tft.println("");
        hw.tft.setTextColor(ST77XX_CYAN);
        hw.tft.println("  Ya puede marcar");
        hw.tft.println("  asistencia con");
        hw.tft.println("  su huella dactilar");
        hw.tft.println("");
        hw.tft.setTextColor(ST77XX_YELLOW);
        hw.tft.println("  Slot: " + String(slot));
        delay(3000);
    } else {
        ui_pantallaError("Error al guardar", "en servidor");
        delay(2500);
    }
}

// ================================================================
//  MARCAR ASISTENCIA
// ================================================================
void marcarAsistencia(String id_credencial, String fk_trabajador) {
    struct tm ti;
    if (!getLocalTime(&ti) || ti.tm_year + 1900 < 2024) {
        ui_pantallaError("Sin hora NTP", "Reconectando...");
        configTime(GMT_OFFSET_SEC, 0, NTP_SERVER);
        delay(2000); return;
    }

    char fechaHora[25];
    strftime(fechaHora, sizeof(fechaHora), "%Y-%m-%dT%H:%M:%S", &ti);

    ui_pantallaInfo("VERIFICANDO...",
                    "Registrando", "asistencia...", "");

    int resultado = db.enviarMarcaje(id_credencial, fk_trabajador, String(fechaHora));

    if (resultado == 1) {
        // Obtener hora formateada
        char hora[10], fecha[12];
        strftime(hora,  sizeof(hora),  "%H:%M:%S",   &ti);
        strftime(fecha, sizeof(fecha), "%d/%m/%Y",   &ti);
        ui_pantallaExito(String(hora));
        ultimoMarcajeMs = millis();

    } else if (resultado == -1) {
        hw.limpiar();
        hw.tft.setTextColor(ST77XX_YELLOW);
        hw.tft.setTextSize(1);
        hw.tft.setCursor(0, 15);
        hw.tft.println("  ==================");
        hw.tft.println("   AVISO           ");
        hw.tft.println("  ==================");
        hw.tft.println("");
        hw.tft.setTextColor(ST77XX_WHITE);
        hw.tft.println("  Ya registro su");
        hw.tft.println("  asistencia hoy.");
        hw.tft.println("");
        hw.tft.setTextColor(ST77XX_CYAN);
        hw.tft.println("  Hasta manana!");
        delay(3000);
        ultimoMarcajeMs = millis();

    } else {
        ui_pantallaError("Error de conexion", "Intente de nuevo");
        delay(2500);
    }
}

// ================================================================
//  UI — PANTALLAS
// ================================================================

// Pantalla principal de espera con hora en tiempo real
void ui_pantallaBienvenida() {
    hw.limpiar();
    struct tm ti;
    char hora[10] = "--:--:--";
    char fecha[15] = "-- / -- / ----";
    if (getLocalTime(&ti)) {
        strftime(hora,  sizeof(hora),  "%H:%M:%S",       &ti);
        strftime(fecha, sizeof(fecha), "%d / %m / %Y",   &ti);
    }

    hw.tft.setTextSize(1);

    // Encabezado
    hw.tft.setTextColor(ST77XX_CYAN);
    hw.tft.setCursor(0, 0);
    hw.tft.println(" CONTROL ASISTENCIA");
    hw.tft.setTextColor(ST77XX_WHITE);
    hw.tft.println(" -------------------");

    // Fecha y hora
    hw.tft.println("");
    hw.tft.setTextColor(ST77XX_YELLOW);
    hw.tft.println("  " + String(fecha));
    hw.tft.setTextSize(2);
    hw.tft.setTextColor(ST77XX_WHITE);
    hw.tft.println("  " + String(hora));
    hw.tft.setTextSize(1);

    // Instrucciones
    hw.tft.println("");
    hw.tft.setTextColor(ST77XX_WHITE);
    hw.tft.println(" -------------------");
    hw.tft.setTextColor(ST77XX_GREEN);
    hw.tft.println("  Coloque su dedo");
    hw.tft.setTextColor(ST77XX_WHITE);
    hw.tft.println("  para marcar asist.");
    hw.tft.println("");
    hw.tft.setTextColor(ST77XX_CYAN);
    hw.tft.println("  Tarjeta NFC para");
    hw.tft.setTextColor(ST77XX_WHITE);
    hw.tft.println("  registro de huella");
}

// Pantalla de asistencia registrada correctamente
void ui_pantallaExito(String hora) {
    hw.limpiar();
    hw.tft.setTextSize(1);
    hw.tft.setCursor(0, 5);

    hw.tft.setTextColor(ST77XX_GREEN);
    hw.tft.println("  ==================");
    hw.tft.println("    BIENVENIDO!");
    hw.tft.println("  ==================");
    hw.tft.println("");

    hw.tft.setTextColor(ST77XX_WHITE);
    hw.tft.println("  Asistencia");
    hw.tft.println("  registrada con");
    hw.tft.println("  exito.");
    hw.tft.println("");

    hw.tft.setTextColor(ST77XX_YELLOW);
    hw.tft.setTextSize(2);
    hw.tft.println("  " + hora);
    hw.tft.setTextSize(1);
    hw.tft.println("");

    hw.tft.setTextColor(ST77XX_CYAN);
    hw.tft.println("  Buen dia de");
    hw.tft.println("  trabajo!");

    delay(3500);
}

// Pantalla de error
void ui_pantallaError(String linea1, String linea2) {
    hw.limpiar();
    hw.tft.setTextSize(1);
    hw.tft.setCursor(0, 15);

    hw.tft.setTextColor(ST77XX_RED);
    hw.tft.println("  ==================");
    hw.tft.println("       ERROR        ");
    hw.tft.println("  ==================");
    hw.tft.println("");

    hw.tft.setTextColor(ST77XX_WHITE);
    hw.tft.println("  " + linea1);
    if (linea2 != "") hw.tft.println("  " + linea2);
}

// Pantalla informativa con título y hasta 3 líneas
void ui_pantallaInfo(String titulo, String linea1, String linea2, String linea3) {
    hw.limpiar();
    hw.tft.setTextSize(1);
    hw.tft.setCursor(0, 5);

    hw.tft.setTextColor(ST77XX_CYAN);
    hw.tft.println("  " + titulo);
    hw.tft.setTextColor(ST77XX_WHITE);
    hw.tft.println("  ------------------");
    hw.tft.println("");
    hw.tft.println("  " + linea1);
    if (linea2 != "") hw.tft.println("  " + linea2);
    if (linea3 != "") hw.tft.println("  " + linea3);
}

// Pantalla de registro de huella con instrucción
void ui_pantallaRegistro(String paso) {
    hw.limpiar();
    hw.tft.setTextSize(1);
    hw.tft.setCursor(0, 5);

    hw.tft.setTextColor(ST77XX_YELLOW);
    hw.tft.println("  REGISTRO BIOMETRICO");
    hw.tft.setTextColor(ST77XX_WHITE);
    hw.tft.println("  ------------------");
    hw.tft.println("");
    hw.tft.println("  " + paso);
    hw.tft.println("");
    hw.tft.setTextColor(ST77XX_GREEN);
    hw.tft.println("  Coloque su dedo");
    hw.tft.println("  sobre el sensor...");
}

// Barra de progreso simple con bloques
void ui_barraProgreso(int paso, int total) {
    // Se dibuja debajo del texto actual
    int x = 5;
    int y = hw.tft.getCursorY() + 4;
    int ancho = 150;
    int alto  = 8;
    int relleno = (ancho * paso) / total;

    // Fondo gris
    hw.tft.fillRect(x, y, ancho, alto, 0x4228);
    // Progreso verde
    hw.tft.fillRect(x, y, relleno, alto, ST77XX_GREEN);
    // Borde blanco
    hw.tft.drawRect(x, y, ancho, alto, ST77XX_WHITE);

    hw.tft.setCursor(0, y + alto + 4);
}

// ================================================================
//  AUXILIARES
// ================================================================
int buscarSlotDisponible() {
    for (int i = 1; i <= 127; i++) {
        if (hw.finger.loadModel(i) != FINGERPRINT_OK) return i;
    }
    return 1;
}

bool esperarNTPValido() {
    struct tm ti;
    for (int i = 0; i < 20; i++) {
        if (getLocalTime(&ti) && ti.tm_year + 1900 >= 2024) return true;
        delay(500);
    }
    return false;
}