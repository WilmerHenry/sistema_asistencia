#ifndef SUPABASE_SERVICE_H
#define SUPABASE_SERVICE_H

#include <HTTPClient.h>
#include <ArduinoJson.h>
#include <map>
#include "Config.h"

class HardwareService;

class SupabaseService {
public:
    String id_equipo_control = "";
    String fk_sede_equipo    = "";

    // ----------------------------------------------------------------
    // GET genérico con headers Supabase.
    // ----------------------------------------------------------------
    String _get(String url) {
        HTTPClient http;
        http.begin(url);
        http.addHeader("apikey",        SB_KEY);
        http.addHeader("Authorization", "Bearer " + String(SB_KEY));
        http.setTimeout(8000);
        int    code = http.GET();
        String resp = http.getString();
        http.end();
        Serial.println("[HTTP] GET " + String(code));
        if (code == 200) return resp;
        Serial.println("[HTTP] ERR: " + resp.substring(0, 100));
        return "";
    }

    // ----------------------------------------------------------------
    // Valida equipo por MAC del ESP32.
    // ----------------------------------------------------------------
    bool validarEquipo(String mac) {
        String url = String(SB_URL) + "/rest/v1/equipos_control"
                   + "?direccion_mac=eq." + mac
                   + "&activo=eq.true"
                   + "&select=id_equipo_control,fk_sede";
        String resp = _get(url);
        if (resp == "" || resp == "[]") return false;

        StaticJsonDocument<256> doc;
        if (deserializeJson(doc, resp) != DeserializationError::Ok) return false;
        if (doc.size() == 0) return false;

        id_equipo_control = doc[0]["id_equipo_control"].as<String>();
        fk_sede_equipo    = doc[0]["fk_sede"].as<String>();
        Serial.println("[DB] Equipo: " + id_equipo_control.substring(0,8));
        Serial.println("[DB] Sede  : " + fk_sede_equipo.substring(0,8));
        return true;
    }

    // ----------------------------------------------------------------
    // Busca credencial NFC por UID de tarjeta.
    // Retorna "id_credencial|fk_trabajador" o "".
    // ----------------------------------------------------------------
    String obtenerDatosPorNFC(String nfc_uid) {
        String url = String(SB_URL) + "/rest/v1/credenciales_acceso"
                   + "?valor=eq."    + nfc_uid
                   + "&activo=eq.true"
                   + "&select=id_credencial,fk_trabajador,tecnolog%C3%ADa";
        String resp = _get(url);
        Serial.println("[DB] NFC resp: " + resp);
        if (resp == "" || resp == "[]") return "";

        StaticJsonDocument<512> doc;
        if (deserializeJson(doc, resp) != DeserializationError::Ok) return "";
        if (doc.size() == 0) return "";

        // Verificar tecnología = NFC
        String tec = doc[0]["tecnolog\u00EDa"].as<String>();
        tec.toUpperCase();
        if (tec != "NFC") {
            Serial.println("[DB] Credencial no es NFC: " + tec);
            return "";
        }

        return doc[0]["id_credencial"].as<String>() + "|" +
               doc[0]["fk_trabajador"].as<String>();
    }

    // ----------------------------------------------------------------
    // Dado un templateHex, busca la credencial Biometrico en Supabase,
    // obtiene fk_trabajador, y desde ahí busca el id_credencial del NFC.
    // Retorna id_credencial del NFC o "".
    // ----------------------------------------------------------------
    String obtenerCredNFCPorHuella(String templateHex) {
        // Paso 1: buscar credencial Biometrico por valor=templateHex
        String url = String(SB_URL) + "/rest/v1/credenciales_acceso"
                   + "?valor=eq."    + templateHex
                   + "&activo=eq.true"
                   + "&select=fk_trabajador,tecnolog%C3%ADa";
        String resp = _get(url);
        if (resp == "" || resp == "[]") return "";

        StaticJsonDocument<256> doc;
        if (deserializeJson(doc, resp) != DeserializationError::Ok) return "";
        if (doc.size() == 0) return "";

        String tec = doc[0]["tecnolog\u00EDa"].as<String>();
        tec.toUpperCase();
        if (tec != "BIOMETRICO") return "";

        String fk_trab = doc[0]["fk_trabajador"].as<String>();

        // Paso 2: buscar credencial NFC de ese trabajador
        return obtenerCredNFCPorTrabajador(fk_trab);
    }

    // ----------------------------------------------------------------
    // Busca el id_credencial del NFC activo de un trabajador.
    // ----------------------------------------------------------------
    String obtenerCredNFCPorTrabajador(String fk_trabajador) {
        String url = String(SB_URL) + "/rest/v1/credenciales_acceso"
                   + "?fk_trabajador=eq." + fk_trabajador
                   + "&activo=eq.true"
                   + "&tecnolog%C3%ADa=eq.NFC"
                   + "&select=id_credencial";
        String resp = _get(url);
        if (resp == "" || resp == "[]") return "";

        StaticJsonDocument<256> doc;
        if (deserializeJson(doc, resp) != DeserializationError::Ok) return "";
        if (doc.size() == 0) return "";

        return doc[0]["id_credencial"].as<String>();
    }

    // ----------------------------------------------------------------
    // Crea nueva credencial Biometrico.
    // tecnología = Biometrico
    // valor      = templateHex del AS608
    // Sin modificar estructura de tabla.
    // ----------------------------------------------------------------
    bool crearCredencialBiometrico(String fk_trabajador, String templateHex) {
        HTTPClient http;
        http.begin(String(SB_URL) + "/rest/v1/credenciales_acceso");
        http.addHeader("apikey",        SB_KEY);
        http.addHeader("Authorization", "Bearer " + String(SB_KEY));
        http.addHeader("Content-Type",  "application/json");
        http.addHeader("Prefer",        "return=minimal");
        http.setTimeout(10000);

        // JSON manual para manejar tilde UTF-8 correctamente
        String body = String("{")
            + "\"fk_trabajador\":\""   + fk_trabajador + "\","
            + "\"tecnolog\xC3\xADa\":\"Biometrico\","
            + "\"valor\":\""           + templateHex   + "\","
            + "\"activo\":true}";

        Serial.println("[DB] POST Biometrico, body size: " + String(body.length()));
        int    code = http.POST(body);
        String resp = http.getString();
        http.end();

        Serial.println("[DB] crearBiometrico: " + String(code));
        if (code != 200 && code != 201) {
            Serial.println("[DB] ERR: " + resp.substring(0, 100));
            return false;
        }
        return true;
    }

    // ----------------------------------------------------------------
    // Descarga huellas Biometrico de Supabase y las carga en el sensor.
    // Cache: slot → id_credencial del NFC del mismo trabajador.
    // ----------------------------------------------------------------
    void cargarHuellasEnSensor(HardwareService& hw, std::map<int, String>& vinculos);

    // ----------------------------------------------------------------
    // Registra asistencia.
    // fk_credencial = id_credencial del NFC (no de la huella).
    // El trigger asistencia_set_orden asigna orden automáticamente.
    // Retorna: 1=OK, 0=error, -1=duplicado
    // ----------------------------------------------------------------
    int enviarMarcaje(String id_credencial_nfc, String fechaHora) {
        HTTPClient http;
        http.begin(String(SB_URL) + "/rest/v1/asistencia");
        http.addHeader("apikey",        SB_KEY);
        http.addHeader("Authorization", "Bearer " + String(SB_KEY));
        http.addHeader("Content-Type",  "application/json");
        http.addHeader("Prefer",        "return=minimal");
        http.setTimeout(8000);

        StaticJsonDocument<512> doc;
        doc["fk_sede"]           = fk_sede_equipo;
        doc["fk_equipo_control"] = id_equipo_control;
        doc["fk_credencial"]     = id_credencial_nfc;
        doc["fecha_hora"]        = fechaHora;
        doc["metodo"]            = "Biometrico";

        String body;
        serializeJson(doc, body);
        Serial.println("[DB] Marcaje: " + body);

        int    code = http.POST(body);
        String resp = http.getString();
        http.end();

        Serial.println("[DB] Marcaje resp: " + String(code));
        if (code == 201) return 1;
        if (code == 409) return -1;
        Serial.println("[DB] ERR: " + resp.substring(0, 100));
        return 0;
    }
};

#endif