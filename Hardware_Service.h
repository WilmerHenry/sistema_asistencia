#ifndef HARDWARE_SERVICE_H
#define HARDWARE_SERVICE_H

#include <Adafruit_Fingerprint.h>
#include <Adafruit_PN532.h>
#include <Adafruit_GFX.h>
#include <Adafruit_ST7735.h>
#include <Wire.h>
#include <SPI.h>
#include <map>
#include "Config.h"

#define TFT_CS   5
#define TFT_DC   4
#define TFT_RST  2
#define TFT_SCLK 18
#define TFT_MOSI 23

class HardwareService {
public:
    Adafruit_Fingerprint finger = Adafruit_Fingerprint(&Serial2);
    Adafruit_PN532*      nfc    = nullptr;
    Adafruit_ST7735      tft    = Adafruit_ST7735(TFT_CS, TFT_DC, TFT_MOSI, TFT_SCLK, TFT_RST);

    void init() {
        tft.initR(INITR_BLACKTAB);
        tft.setRotation(1);
        tft.fillScreen(ST77XX_BLACK);
        tft.setTextColor(ST77XX_WHITE);
        tft.setCursor(0, 0);
        tft.setTextSize(1);
        mostrar("INICIANDO...");

        // Sensor huella AS608
        Serial2.begin(57600, SERIAL_8N1, FINGER_RX, FINGER_TX);
        delay(100);
        if (finger.verifyPassword()) {
            mostrar("[OK] Sensor huella");
        } else {
            mostrar("[ERR] Sensor huella");
        }

        // NFC PN532 via I2C
        Wire.begin(PN532_SDA, PN532_SCL);
        Wire.setClock(100000);
        delay(100);

        nfc = new Adafruit_PN532(-1, -1, &Wire);
        nfc->begin();
        delay(200);

        uint32_t fw = 0;
        for (int i = 0; i < 3 && fw == 0; i++) {
            fw = nfc->getFirmwareVersion();
            if (fw == 0) delay(500);
        }
        if (fw) {
            nfc->SAMConfig();
            mostrar("[OK] Lector NFC");
        } else {
            mostrar("[ERR] NFC sin resp.");
        }
    }

    // ----------------------------------------------------------------
    // Lee el template del CharBuffer1 del AS608.
    // Llamar DESPUÉS de image2Tz() + createModel(), ANTES de storeModel().
    // Retorna template como string hex en mayúsculas.
    // ----------------------------------------------------------------
    String obtenerTemplateHex() {
        while (Serial2.available()) Serial2.read();

        // Comando UpChar (0x08) CharBuffer1 (0x01)
        uint8_t cmdUp[] = {0xEF,0x01,0xFF,0xFF,0xFF,0xFF,
                           0x01,0x00,0x04,0x08,0x01,0x00,0x0E};
        Serial2.write(cmdUp, sizeof(cmdUp));
        Serial2.flush();
        delay(200);

        const int MAX_RAW = 600;
        uint8_t   raw[MAX_RAW];
        int       idx = 0;
        uint32_t  t0  = millis();

        while (idx < MAX_RAW && (millis() - t0) < 3000) {
            if (Serial2.available()) {
                raw[idx++] = Serial2.read();
                t0 = millis();
            }
        }

        Serial.println("[HW] Raw bytes: " + String(idx));
        if (idx == 0) return "";

        String hexStr       = "";
        int    pos          = 0;
        bool   primerPaquete = true;

        while (pos < idx) {
            if (pos + 9 > idx) break;
            if (raw[pos] != 0xEF || raw[pos+1] != 0x01) { pos++; continue; }

            uint8_t  tipo     = raw[pos + 6];
            uint16_t dataLen  = ((uint16_t)raw[pos+7] << 8) | raw[pos+8];
            if (dataLen < 2) { pos += 9; continue; }
            uint16_t pureLen  = dataLen - 2;
            int      dataStart = pos + 9;
            if (dataStart + (int)pureLen > idx) break;

            if (primerPaquete) {
                // ACK del comando
                if (pureLen > 0 && raw[dataStart] != 0x00) {
                    Serial.println("[HW] UpChar rechazado: " + String(raw[dataStart]));
                    return "";
                }
                primerPaquete = false;
            } else {
                for (uint16_t i = 0; i < pureLen; i++) {
                    uint8_t b = raw[dataStart + i];
                    if (b < 0x10) hexStr += "0";
                    hexStr += String(b, HEX);
                }
            }
            pos = dataStart + dataLen;
            if (tipo == 0x02) break;
        }

        hexStr.toUpperCase();
        Serial.println("[HW] Template hex: " + String(hexStr.length()) + " chars");
        return hexStr;
    }

    // ----------------------------------------------------------------
    // Carga un templateHex en el AS608 en el slot indicado.
    // Comando DownChar (0x09) + storeModel.
    // ----------------------------------------------------------------
    bool cargarTemplateHex(String hexStr, int slot) {
        int hexLen = hexStr.length();
        if (hexLen == 0 || hexLen % 2 != 0) return false;

        int      bytesLen = hexLen / 2;
        uint8_t* data     = new uint8_t[bytesLen];
        for (int i = 0; i < bytesLen; i++) {
            data[i] = (uint8_t)strtol(hexStr.substring(i*2, i*2+2).c_str(), nullptr, 16);
        }

        while (Serial2.available()) Serial2.read();

        // Comando DownChar
        uint8_t cmdDown[] = {0xEF,0x01,0xFF,0xFF,0xFF,0xFF,
                             0x01,0x00,0x04,0x09,0x01,0x00,0x0F};
        Serial2.write(cmdDown, sizeof(cmdDown));
        Serial2.flush();
        delay(100);

        uint8_t ack[12] = {0};
        int n = 0;
        uint32_t t = millis();
        while (millis()-t < 1000 && n < 12)
            if (Serial2.available()) ack[n++] = Serial2.read();

        if (n < 10 || ack[9] != 0x00) {
            Serial.println("[HW] DownChar ACK fallo");
            delete[] data; return false;
        }

        // Enviar en paquetes de 128 bytes
        uint16_t tamPaq  = 128;
        uint16_t numPaqs = (bytesLen + tamPaq - 1) / tamPaq;
        for (uint16_t p = 0; p < numPaqs; p++) {
            uint16_t offset = p * tamPaq;
            uint16_t chunk  = min((int)tamPaq, bytesLen - (int)offset);
            _enviarPaquete((p == numPaqs-1) ? 0x02 : 0x01, data + offset, chunk);
            delay(20);
        }
        Serial2.flush();
        delay(200);

        uint8_t conf[12] = {0};
        n = 0; t = millis();
        while (millis()-t < 1000 && n < 12)
            if (Serial2.available()) conf[n++] = Serial2.read();

        delete[] data;

        if (n < 10 || conf[9] != 0x00) {
            Serial.println("[HW] Transferencia fallo");
            return false;
        }

        uint8_t r = finger.storeModel(slot);
        if (r != FINGERPRINT_OK) {
            Serial.println("[HW] storeModel fallo: " + String(r));
            return false;
        }
        return true;
    }

    void mostrar(String txt) {
        Serial.println(txt);
        if (tft.getCursorY() > 115) limpiar();
        tft.println(txt);
    }

    void limpiar() {
        tft.fillScreen(ST77XX_BLACK);
        tft.setCursor(0, 0);
    }

private:
    void _enviarPaquete(uint8_t tipo, uint8_t* datos, uint16_t len) {
        uint16_t largo = len + 2;
        uint8_t header[] = {
            0xEF,0x01,0xFF,0xFF,0xFF,0xFF,
            tipo,
            (uint8_t)(largo >> 8),
            (uint8_t)(largo & 0xFF)
        };
        Serial2.write(header, sizeof(header));
        uint16_t chk = tipo + (largo >> 8) + (largo & 0xFF);
        for (uint16_t i = 0; i < len; i++) { Serial2.write(datos[i]); chk += datos[i]; }
        Serial2.write((uint8_t)(chk >> 8));
        Serial2.write((uint8_t)(chk & 0xFF));
    }
};

// ----------------------------------------------------------------
// cargarHuellasEnSensor — implementado aquí para evitar include circular.
// Descarga credenciales Biometrico, para cada una busca el NFC
// del mismo fk_trabajador y vincula slot → id_credencial_nfc.
// ----------------------------------------------------------------
#include "Supabase_Service.h"

inline void SupabaseService::cargarHuellasEnSensor(HardwareService& hw, std::map<int, String>& vinculos) {
    String url = String(SB_URL) + "/rest/v1/credenciales_acceso"
               + "?activo=eq.true"
               + "&tecnolog%C3%ADa=eq.Biometrico"
               + "&select=id_credencial,fk_trabajador,valor";

    String resp = _get(url);
    if (resp == "" || resp == "[]") {
        hw.mostrar("Sin huellas en BD.");
        Serial.println("[DB] Sin huellas Biometrico.");
        return;
    }

    DynamicJsonDocument doc(65536);
    if (deserializeJson(doc, resp) != DeserializationError::Ok) {
        hw.mostrar("ERR: JSON huellas");
        return;
    }

    int total    = doc.as<JsonArray>().size();
    int cargados = 0;
    Serial.println("[DB] Huellas Biometrico: " + String(total));

    for (int i = 0; i < total; i++) {
        String fk_trab     = doc[i]["fk_trabajador"].as<String>();
        String templateHex = doc[i]["valor"].as<String>();

        if (templateHex == "" || templateHex == "null") {
            Serial.println("[DB] Sin template: " + fk_trab.substring(0,8));
            continue;
        }

        // Buscar id_credencial del NFC de este trabajador
        String id_cred_nfc = obtenerCredNFCPorTrabajador(fk_trab);
        if (id_cred_nfc == "") {
            Serial.println("[DB] Sin NFC para trabajador: " + fk_trab.substring(0,8));
            continue;
        }

        // Buscar slot libre
        int slot = -1;
        for (int s = 1; s <= 127; s++) {
            if (hw.finger.loadModel(s) != FINGERPRINT_OK) { slot = s; break; }
        }
        if (slot == -1) {
            hw.mostrar("Sensor lleno!");
            break;
        }

        if (hw.cargarTemplateHex(templateHex, slot)) {
            vinculos[slot] = id_cred_nfc;
            cargados++;
            Serial.println("[DB] Slot " + String(slot) + " → NFC " + id_cred_nfc.substring(0,8) + "...");
        } else {
            Serial.println("[DB] Fallo slot " + String(slot));
        }
    }

    hw.mostrar("Huellas: " + String(cargados) + "/" + String(total));
}

#endif