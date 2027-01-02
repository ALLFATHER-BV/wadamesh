#if defined(ESP32) && defined(MULTI_TRANSPORT_COMPANION)
#include "MqttBridge.h"

// The single global bridge instance (extern in the header). Defined for every board: the header
// makes MqttBridge a no-op stub on the P4 boards and in a browser (MQTT_BRIDGE_STUB), and the
// real bridge below everywhere else.
MqttBridge mqtt_bridge;

#if !defined(MQTT_BRIDGE_STUB)   // ---- real PubSubClient/WiFiClient implementation ----
#include "SdNvsPrefs.h"   // NOT raw NVS Preferences: the touch firmware abandoned NVS (tiny, shared,
                         // doesn't survive Launcher) for a file-backed store. MQTT was the last setting
                         // still on NVS, so its writes silently failed / didn't persist (GH #128).
#include <WiFi.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <math.h>
#include <lwip/sockets.h>
#include "esp_random.h"
#include "mbedtls/gcm.h"
#include "mbedtls/md.h"
#include "mbedtls/base64.h"

// Only hand bytes to lwIP when the socket can accept them right now (zero-timeout
// select). Otherwise WiFiClient::write() blocks in 1 s select() retries against a
// broker that stopped ACKing — on the loop thread that is a visible UI freeze per
// publish. A refused write fails the publish; PubSubClient then flags the
// connection down and the (async) reconnect path takes over.
size_t MqttNbClient::write(const uint8_t* buf, size_t size) {
    int fd_ = fd();
    if (fd_ < 0) return 0;
#if defined(WADA_WEB)
    // The desktop build: poll(), as a desktop process's descriptors can pass FD_SETSIZE.
    struct pollfd p = { fd_, POLLOUT, 0 };
    if (poll(&p, 1, 0) <= 0 || !(p.revents & POLLOUT)) return 0;
#else
    fd_set wset;
    FD_ZERO(&wset);
    FD_SET(fd_, &wset);
    struct timeval tv;
    tv.tv_sec = 0;
    tv.tv_usec = 0;
    if (select(fd_ + 1, NULL, &wset, NULL, &tv) <= 0 || !FD_ISSET(fd_, &wset)) return 0;
#endif
    return WiFiClient::write(buf, size);
}

void MqttBridge::getStatus(MqttBridgeStatus& out) const {
    portENTER_CRITICAL(&_statusMux);
    out = _status;
    portEXIT_CRITICAL(&_statusMux);
}

void MqttBridge::syncStatusConfig(MqttBridgePhase phase) {
    MqttBridgeStatus next;
    next.phase = phase;
    next.available = true;
    next.requestedEnabled = _requestedEnabled;
    next.publishDm = _pubDm;
    next.publishChannel = _pubChannel;
    next.encrypted = _encOn;
    strncpy(next.host, _host, sizeof(next.host) - 1);
    next.port = _port;
    portENTER_CRITICAL(&_statusMux);
    _status = next;
    portEXIT_CRITICAL(&_statusMux);
}

void MqttBridge::setStatusPhase(MqttBridgePhase phase, int result, uint32_t now,
                                bool recordResult, uint32_t retryAt) {
    portENTER_CRITICAL(&_statusMux);
    _status.phase = phase;
    _status.retryAtMs = retryAt;
    if (phase == MqttBridgePhase::Connecting) _status.lastAttemptMs = now;
    if (phase == MqttBridgePhase::Connected)  _status.lastConnectedMs = now;
    if (recordResult) {
        _status.lastResult = (int8_t)result;
        _status.lastResultMs = now;
    }
    portEXIT_CRITICAL(&_statusMux);
}

// Read every field from the "mqtt" NVS namespace into the members. isKey() guards
// avoid the [E] NOT_FOUND log spam that getString emits for absent keys on the
// USB-CDC companion stream (see TouchPrefsStore prefsGetStr note).
void MqttBridge::loadConfig() {
    _requestedEnabled = false; _enabled = false; _pubDm = false; _pubChannel = true;
    _host[0] = _user[0] = _pwd[0] = _psk[0] = '\0';
    _port = 1883;
    _observer = false;

    SdNvsPrefs p;
    if (p.begin("mqtt", true)) {
        _requestedEnabled = p.getBool("en", false);
        _port       = (uint16_t)p.getUInt("port", 1883);
        _pubDm      = p.getBool("dm", false);
        _pubChannel = p.getBool("ch", true);
        if (p.isKey("host")) p.getString("host", _host, sizeof(_host));
        if (p.isKey("user")) p.getString("user", _user, sizeof(_user));
        if (p.isKey("pwd"))  p.getString("pwd",  _pwd,  sizeof(_pwd));
        if (p.isKey("psk"))  p.getString("psk",  _psk,  sizeof(_psk));
#if CAP_MQTT_OBSERVER
        _observer = p.getBool("obs", false);
        _iata[0] = '\0';
        if (p.isKey("iata")) p.getString("iata", _iata, sizeof(_iata));
#endif
        p.end();
    }
    if (!_iata[0]) _observer = false;   // no region, no topic to publish under
    deriveKey();
    _enabled = _requestedEnabled && _host[0] != '\0';
    MqttBridgePhase phase = MqttBridgePhase::Disabled;
    if (_requestedEnabled && _host[0] == '\0') phase = MqttBridgePhase::Misconfigured;
    else if (_enabled) phase = WiFi.status() == WL_CONNECTED
                                ? MqttBridgePhase::RetryWait
                                : MqttBridgePhase::WaitingForWifi;
    syncStatusConfig(phase);
}

// Derive the AES key from the passphrase. mbedtls_md() (generic digest) is used
// rather than mbedtls_sha256(), whose _ret suffix differs across mbedTLS 2.x/3.x.
void MqttBridge::deriveKey() {
    _encOn = (_psk[0] != '\0');
    if (!_encOn) { memset(_key, 0, sizeof(_key)); return; }
    const mbedtls_md_info_t* info = mbedtls_md_info_from_type(MBEDTLS_MD_SHA256);
    if (!info || mbedtls_md(info, (const unsigned char*)_psk, strlen(_psk), _key) != 0) {
        memset(_key, 0, sizeof(_key));
        _encOn = false;   // can't derive → fail closed to plaintext-disabled publishing
    }
}

void MqttBridge::begin(const char* nodeHex) {
    // Begun again for another node (the desktop builds follow the companion node they
    // link to): wait out a connect in flight, then end the old node's session, marked
    // offline as its will would mark it (a clean disconnect does not fire the will).
    while (_connecting) delay(10);
    if (_nodeHex[0] && strcmp(_nodeHex, nodeHex) != 0 && _mqtt.connected()) {
        char lwtTopic[80];
        snprintf(lwtTopic, sizeof(lwtTopic), "wadamesh/%s/status", _nodeHex);
        _mqtt.publish(lwtTopic, "offline", true);
        _mqtt.disconnect();
        _lastReconnectMs = 0;   // the new node's session on the next loop()
    }
    strncpy(_nodeHex, nodeHex, sizeof(_nodeHex) - 1);
    _nodeHex[sizeof(_nodeHex) - 1] = '\0';

    loadConfig();
    if (!_enabled) return;

    _mqtt.setServer(_host, _port);
    _mqtt.setKeepAlive(60);
    _mqtt.setSocketTimeout(2);                  // bound connect/read — a dead broker must not stall loop()
    _mqtt.setBufferSize((_encOn || _observer) ? 1024 : 512);   // sealed base64 / raw packets need the bigger buffer
    Serial.printf("[MQTT] configured -> %s:%u dm=%d ch=%d enc=%d\n",
                  _host, _port, (int)_pubDm, (int)_pubChannel, (int)_encOn);
}

bool MqttBridge::reconnect() {
    if (!_enabled) return false;
    if (WiFi.status() != WL_CONNECTED) {
        setStatusPhase(MqttBridgePhase::WaitingForWifi, MQTT_DISCONNECTED,
                       millis(), false);
        return false;
    }

    char clientId[32], lwtTopic[120];
    snprintf(clientId, sizeof(clientId), "wadamesh-%s", _nodeHex);
    snprintf(lwtTopic, sizeof(lwtTopic), "wadamesh/%s/status", _nodeHex);
    // An observer's will is the observer status the servers watch (one will per connection).
    const bool obs = CAP_MQTT_OBSERVER && _observer && _obsPub[0];
    char obsStatus[120], willMsg[200];
    snprintf(obsStatus, sizeof(obsStatus), "meshcore/%s/%s/status", _iata, _obsPub);
    if (obs) snprintf(willMsg, sizeof(willMsg),
                      "{\"status\":\"offline\",\"origin\":\"%s\",\"origin_id\":\"%s\"}", _obsName, _obsPub);
    const char* willTopic = obs ? obsStatus : lwtTopic;
    const char* will = obs ? willMsg : "offline";
    const bool willRetain = !obs;

    bool ok = _user[0]
        ? _mqtt.connect(clientId, _user, _pwd, willTopic, 0, willRetain, will)
        : _mqtt.connect(clientId, nullptr, nullptr, willTopic, 0, willRetain, will);

    const uint32_t now = millis();
    const int result = _mqtt.state();
    if (ok) {
        setStatusPhase(MqttBridgePhase::Connected, result, now, true);
        _mqtt.publish(lwtTopic, "online", true);
        if (obs) {
            char on[260];
            snprintf(on, sizeof(on),
                     "{\"status\":\"online\",\"origin\":\"%s\",\"origin_id\":\"%s\","
                     "\"model\":\"wadamesh\",\"firmware_version\":\"%s\",\"client_version\":\"wadamesh\"}",
                     _obsName, _obsPub, _obsFw);
            _mqtt.publish(obsStatus, on);
        }
        Serial.printf("[MQTT] connected as %s\n", clientId);
    } else {
        MqttBridgeStatus current;
        getStatus(current);
        const uint32_t retryAt = current.lastAttemptMs
                                   ? current.lastAttemptMs + RECONNECT_INTERVAL_MS
                                   : now + RECONNECT_INTERVAL_MS;
        setStatusPhase(MqttBridgePhase::RetryWait, result, now, true,
                       retryAt);
        Serial.printf("[MQTT] connect failed, rc=%d\n", result);
    }
    return ok;
}

// reconnect() blocks on DNS + TCP connect + CONNACK (2-10 s against an unreachable
// broker) — never run it on the loop thread, it drives LVGL. One-shot task instead;
// _connecting hands _mqtt/_wc to the task and back.
void MqttBridge::reconnectTask(void* arg) {
    MqttBridge* self = (MqttBridge*)arg;
    self->reconnect();
    self->_connecting = false;
    vTaskDelete(nullptr);
}

void MqttBridge::loop() {
    // !_nodeHex[0]: not begun (a desktop build whose node has not reported yet, or its
    // demo): no identity to name the client and topics after, so nothing to connect.
    if (!_enabled || _connecting || !_nodeHex[0]) return;
    uint32_t now = millis();
    if (WiFi.status() != WL_CONNECTED) {
        if (_mqtt.connected()) _mqtt.loop();
        setStatusPhase(MqttBridgePhase::WaitingForWifi, MQTT_DISCONNECTED,
                       now, false);
        return;
    }
    if (!_mqtt.connected()) {
        MqttBridgeStatus current;
        getStatus(current);
        if (current.phase == MqttBridgePhase::Connected) {
            setStatusPhase(MqttBridgePhase::RetryWait, _mqtt.state(), now, true,
                           now);
        }
        if ((uint32_t)(now - _lastReconnectMs) >= RECONNECT_INTERVAL_MS) {
            _lastReconnectMs = now;
            _connecting = true;
            setStatusPhase(MqttBridgePhase::Connecting, MQTT_DISCONNECTED,
                           now, false);
            if (xTaskCreatePinnedToCore(reconnectTask, "mqtt_conn", 6144, this,
                                        1, nullptr, 0) != pdPASS) {
                _connecting = false;   // task OOM — try again next interval
                setStatusPhase(MqttBridgePhase::RetryWait, MQTT_DISCONNECTED,
                               now, false, now + RECONNECT_INTERVAL_MS);
            }
        } else {
            setStatusPhase(MqttBridgePhase::RetryWait, MQTT_DISCONNECTED,
                           now, false, _lastReconnectMs + RECONNECT_INTERVAL_MS);
        }
        return;
    }
    if (!_mqtt.loop()) {
        setStatusPhase(MqttBridgePhase::RetryWait, _mqtt.state(), now, true,
                       now);
    }
}

// AES-256-GCM seal: out = base64( nonce[12] || ciphertext || tag[16] ). Single-task
// use (mesh callbacks + loop() run on the same Arduino task), so the stack buffers
// are safe. Returns false on any crypto/size failure (caller then publishes nothing).
bool MqttBridge::sealToB64(const char* plain, char* out, size_t outCap) {
    size_t plen = strlen(plain);
    if (plen > 480) return false;                 // matches the json[] producers below

    uint8_t blob[12 + 480 + 16];
    esp_fill_random(blob, 12);                    // fresh nonce per message
    uint8_t tag[16];

    mbedtls_gcm_context gcm;
    mbedtls_gcm_init(&gcm);
    int rc = mbedtls_gcm_setkey(&gcm, MBEDTLS_CIPHER_ID_AES, _key, 256);
    if (rc == 0) {
        rc = mbedtls_gcm_crypt_and_tag(&gcm, MBEDTLS_GCM_ENCRYPT, plen,
                                       blob, 12, nullptr, 0,
                                       (const unsigned char*)plain, blob + 12,
                                       16, tag);
    }
    mbedtls_gcm_free(&gcm);
    if (rc != 0) return false;

    memcpy(blob + 12 + plen, tag, 16);
    size_t blobLen = 12 + plen + 16, olen = 0;
    return mbedtls_base64_encode((unsigned char*)out, outCap, &olen, blob, blobLen) == 0;
}

void MqttBridge::pub(const char* subtopic, const char* json) {
    if (!_enabled || _connecting || !_mqtt.connected()) return;
    char topic[80];
    snprintf(topic, sizeof(topic), "wadamesh/%s/%s", _nodeHex, subtopic);
    if (_encOn) {
        char b64[720];                            // base64 of the ~508-byte sealed blob
        if (sealToB64(json, b64, sizeof(b64))) _mqtt.publish(topic, b64);
    } else {
        _mqtt.publish(topic, json);
    }
}

#if CAP_MQTT_OBSERVER
void MqttBridge::setObserverIdentity(const char* pubHex64, const char* name, const char* fw) {
    escapeJson(fw ? fw : "", _obsFw, sizeof(_obsFw));
    snprintf(_obsPub, sizeof(_obsPub), "%s", pubHex64 ? pubHex64 : "");
    for (char* c = _obsPub; *c; ++c) if (*c >= 'a' && *c <= 'f') *c = (char)(*c - 32);   // upper-case hex, as observers send
    escapeJson(name ? name : "", _obsName, sizeof(_obsName));
}
#else
void MqttBridge::setObserverIdentity(const char*, const char*, const char*) {}
#endif

#if CAP_MQTT_OBSERVER
void MqttBridge::publishRaw(const uint8_t* raw, int len, float snr, int rssi, const char* hash16,
                            uint8_t ptype, char route, int payloadLen) {
    if (!_enabled || !_observer || !_obsPub[0] || _connecting || !_mqtt.connected() || !raw || len <= 0) return;
    if (len > 255) len = 255;
    static const char* H = "0123456789ABCDEF";
    char hex[511];
    for (int i = 0; i < len; ++i) { hex[i * 2] = H[raw[i] >> 4]; hex[i * 2 + 1] = H[raw[i] & 15]; }
    hex[len * 2] = '\0';
    char hashU[17] = "";
    if (hash16) { for (int i = 0; i < 16 && hash16[i]; ++i) { char c = hash16[i]; hashU[i] = (c >= 'a' && c <= 'f') ? (char)(c - 32) : c; hashU[i + 1] = '\0'; } }
    const time_t t = time(nullptr);
    struct tm g;
    gmtime_r(&t, &g);
    char iso[32], hms[12], dmy[16];
    strftime(iso, sizeof(iso), "%Y-%m-%dT%H:%M:%S+00:00", &g);
    strftime(hms, sizeof(hms), "%H:%M:%S", &g);
    snprintf(dmy, sizeof(dmy), "%d/%d/%d", g.tm_mday, g.tm_mon + 1, g.tm_year + 1900);
    char json[900];
    const int n = snprintf(json, sizeof(json),
        "{\"origin\":\"%s\",\"origin_id\":\"%s\",\"timestamp\":\"%s\",\"type\":\"PACKET\",\"direction\":\"rx\","
        "\"time\":\"%s\",\"date\":\"%s\",\"len\":\"%d\",\"packet_type\":\"%u\",\"route\":\"%c\",\"payload_len\":\"%d\","
        "\"raw\":\"%s\",\"SNR\":\"%d\",\"RSSI\":\"%d\",\"score\":\"1000\",\"duration\":\"0\",\"hash\":\"%s\"}",
        _obsName, _obsPub, iso, hms, dmy, len, (unsigned)ptype, route, payloadLen, hex,
        (int)lroundf(snr), rssi, hashU);
    if (n <= 0 || n >= (int)sizeof(json)) return;
    char topic[120];
    snprintf(topic, sizeof(topic), "meshcore/%s/%s/packets", _iata, _obsPub);
    _mqtt.publish(topic, json);
}

void MqttBridge::saveObserver(bool on, const char* iata) {
    char code[8] = "";
    int n = 0;
    for (const char* c = iata ? iata : ""; *c && n < 7; ++c) {
        char ch = *c;
        if (ch >= 'a' && ch <= 'z') ch = (char)(ch - 32);
        if ((ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9')) code[n++] = ch;
    }
    code[n] = '\0';
    SdNvsPrefs p;
    if (!p.begin("mqtt", false)) return;
    p.putBool("obs", on && code[0]);
    p.putString("iata", code);
    p.end();
}
#else
void MqttBridge::publishRaw(const uint8_t*, int, float, int, const char*, uint8_t, char, int) {}
void MqttBridge::saveObserver(bool, const char*) {}
#endif

void MqttBridge::escapeJson(const char* src, char* dst, size_t dstLen) {
    static const char* hexd = "0123456789abcdef";
    size_t j = 0;
    for (size_t i = 0; src[i] && j + 7 < dstLen; ++i) {   // +7: worst case is \u00XX (6) + NUL
        unsigned char c = (unsigned char)src[i];
        if (c == '"' || c == '\\') { dst[j++] = '\\'; dst[j++] = (char)c; }
        else if (c == '\n')        { dst[j++] = '\\'; dst[j++] = 'n'; }
        else if (c == '\r')        { dst[j++] = '\\'; dst[j++] = 'r'; }
        else if (c == '\t')        { dst[j++] = '\\'; dst[j++] = 't'; }
        else if (c < 0x20) {                              // other control chars → \u00XX (valid JSON)
            dst[j++] = '\\'; dst[j++] = 'u'; dst[j++] = '0'; dst[j++] = '0';
            dst[j++] = hexd[(c >> 4) & 0xF]; dst[j++] = hexd[c & 0xF];
        } else { dst[j++] = (char)c; }
    }
    dst[j] = '\0';
}

void MqttBridge::publishDM(const char* senderName, const uint8_t* senderKey32,
                            float snr, uint8_t hops, uint32_t ts, const char* text) {
    if (!_enabled || !_pubDm || _connecting || !_mqtt.connected()) return;   // DMs are opt-in
    char keyHex[13] = {};
    for (int i = 0; i < 6; ++i) snprintf(keyHex + i * 2, 3, "%02x", senderKey32[i]);

    char safeName[48], safeText[300];
    escapeJson(senderName, safeName, sizeof(safeName));
    escapeJson(text,       safeText, sizeof(safeText));

    char json[480];
    snprintf(json, sizeof(json),
        "{\"sender\":\"%s\",\"key\":\"%s\",\"snr\":%.1f,\"hops\":%u,\"ts\":%lu,\"text\":\"%s\"}",
        safeName, keyHex, snr, (unsigned)hops, (unsigned long)ts, safeText);
    pub("msg/dm", json);
}

void MqttBridge::publishChannel(int channelIdx, const char* channelName,
                                 float snr, uint8_t hops, uint32_t ts, const char* text) {
    if (!_enabled || !_pubChannel || _connecting || !_mqtt.connected()) return;   // channel publish toggle
    char safeName[48], safeText[300];
    escapeJson(channelName, safeName, sizeof(safeName));
    escapeJson(text,        safeText, sizeof(safeText));

    char json[480];
    snprintf(json, sizeof(json),
        "{\"channel\":\"%s\",\"ch_idx\":%d,\"snr\":%.1f,\"hops\":%u,\"ts\":%lu,\"text\":\"%s\"}",
        safeName, channelIdx, snr, (unsigned)hops, (unsigned long)ts, safeText);
    pub("msg/ch", json);
}

void MqttBridge::saveConfig(const char* host, uint16_t port,
                             const char* user, const char* pwd,
                             bool pubDm, bool pubChannel, const char* psk, bool enable) {
    SdNvsPrefs p;
    if (!p.begin("mqtt", false)) return;
    p.putBool("en",     enable);
    p.putString("host", host);
    p.putUInt("port",   port);
    p.putString("user", user);
    p.putString("pwd",  pwd);
    p.putBool("dm",     pubDm);
    p.putBool("ch",     pubChannel);
    p.putString("psk",  psk);
    p.end();
}

void MqttBridge::reloadConfig() {
    // A connect attempt may be in flight on the one-shot task; PubSubClient is not
    // thread-safe, so wait it out (bounded: DNS + TCP + CONNACK <= ~10 s, and it
    // only overlaps when Save lands inside an attempt window on a dead broker).
    while (_connecting) delay(10);
    if (_mqtt.connected()) _mqtt.disconnect();
    loadConfig();
    if (!_enabled) { Serial.println("[MQTT] disabled"); return; }
    _mqtt.setServer(_host, _port);
    _mqtt.setKeepAlive(60);
    _mqtt.setSocketTimeout(2);
    _mqtt.setBufferSize((_encOn || _observer) ? 1024 : 512);
    _lastReconnectMs = 0;   // reconnect on next loop() tick
    Serial.printf("[MQTT] reloaded -> %s:%u en=%d dm=%d ch=%d enc=%d\n",
                  _host, _port, (int)_enabled, (int)_pubDm, (int)_pubChannel, (int)_encOn);
}

#endif // !MQTT_BRIDGE_STUB (real implementation)
#endif // ESP32 && MULTI_TRANSPORT_COMPANION
