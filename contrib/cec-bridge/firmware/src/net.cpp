// WLAN, OTA-Update und Web-/REST-Schnittstelle der CEC-Bridge.
//
// Sicherheit: Jede /api/-Anfrage braucht den Header
//   Authorization: Bearer <token>
// Der Token wird beim ersten Start zufällig erzeugt (Befehl "token" über USB
// zeigt ihn). Header statt Cookie/Basic-Auth: eine fremde Webseite im Browser
// kann so keine Befehle auslösen (kein CSRF). HTTP ist unverschlüsselt, also nur
// im eigenen LAN betreiben. Derselbe Token ist das ArduinoOTA-Passwort.

#include <Arduino.h>
#include <ArduinoOTA.h>
#include <ESPmDNS.h>
#include <Preferences.h>
#include <Update.h>
#include <WebServer.h>
#include <WiFi.h>
#include <esp_random.h>

#include "app.h"
#include "web_ui.h"

namespace {

Preferences np;
WebServer server(80);
String g_ssid, g_psk, g_token, g_host;
bool g_enabled = false;
bool g_was_connected = false;
bool g_ota_started = false;
bool g_upload_auth = false;
bool g_upload_ok = false;
bool g_server_started = false;

class StringPrint : public Print {
 public:
  String s;
  size_t write(uint8_t c) override {
    s += (char)c;
    return 1;
  }
  size_t write(const uint8_t *b, size_t n) override {
    s.concat((const char *)b, n);
    return n;
  }
};

void json_escape(String &out, const String &in) {
  for (size_t i = 0; i < in.length(); ++i) {
    char c = in[i];
    if (c == '"' || c == '\\') {
      out += '\\';
      out += c;
    } else if ((uint8_t)c < 0x20) {
      char b[8];
      snprintf(b, sizeof(b), "\\u%04x", c);
      out += b;
    } else {
      out += c;
    }
  }
}

// "a=1 b=\"x y\" c=3" -> JSON-Felder anhängen
void kv_to_json(String &json, const String &text, bool &first) {
  size_t i = 0, n = text.length();
  while (i < n) {
    while (i < n && text[i] == ' ') ++i;
    size_t ks = i;
    while (i < n && text[i] != '=' && text[i] != ' ') ++i;
    if (i >= n || text[i] != '=') {
      while (i < n && text[i] != ' ') ++i;
      continue;
    }
    String key = text.substring(ks, i);
    ++i;
    String val;
    if (i < n && text[i] == '"') {
      size_t e = text.indexOf('"', i + 1);
      if (e == (size_t)-1) e = n;
      val = text.substring(i + 1, e);
      i = e + 1;
    } else {
      size_t vs = i;
      while (i < n && text[i] != ' ') ++i;
      val = text.substring(vs, i);
    }
    if (!key.length()) continue;
    json += first ? "\"" : ",\"";
    first = false;
    json_escape(json, key);
    json += "\":\"";
    json_escape(json, val);
    json += '"';
  }
}

// Führt einen Befehl aus und liefert
// {"ok":bool,"reply":"ok ...","data":{k:v...},"lines":["...",...]}
String run_json(const String &cmd, int &http_code) {
  StringPrint sp;
  app_command(cmd.c_str(), sp);
  String json = "{\"ok\":", lines = "[", data = "{", reply;
  bool first_line = true, first_kv = true;
  int start = 0;
  while (start < (int)sp.s.length()) {
    int nl = sp.s.indexOf('\n', start);
    if (nl < 0) nl = sp.s.length();
    String l = sp.s.substring(start, nl);
    l.trim();
    start = nl + 1;
    if (!l.length()) continue;
    if (l.startsWith("# ")) {
      String body = l.substring(2);
      if (!first_line) lines += ',';
      first_line = false;
      lines += '"';
      json_escape(lines, body);
      lines += '"';
      kv_to_json(data, body, first_kv);
    } else {
      reply = l;
    }
  }
  bool ok = reply.startsWith("ok");
  int sp1 = reply.indexOf(' ');
  if (sp1 > 0) kv_to_json(data, reply.substring(sp1 + 1), first_kv);
  json += ok ? "true" : "false";
  json += ",\"reply\":\"";
  json_escape(json, reply);
  json += "\",\"data\":" + data + "},\"lines\":" + lines + "]}";
  http_code = ok ? 200 : (reply.length() ? 502 : 500);
  if (reply.startsWith("err unknown-command") || reply.indexOf("bad-") > 0) http_code = 400;
  return json;
}

bool authed() {
  if (!g_token.length()) return false;
  String h = server.header("Authorization");
  String want = "Bearer " + g_token;
  if (h.length() != want.length()) return false;
  uint8_t diff = 0;  // konstante Laufzeit
  for (size_t i = 0; i < h.length(); ++i) diff |= h[i] ^ want[i];
  return diff == 0;
}

bool require_auth() {
  if (authed()) return true;
  server.send(401, "application/json", "{\"ok\":false,\"reply\":\"err unauthorized\"}");
  return false;
}

void send_cmd(const String &cmd) {
  if (!require_auth()) return;
  int code;
  String j = run_json(cmd, code);
  server.send(code, "application/json", j);
}

String new_token() {
  char t[33];
  for (int i = 0; i < 16; ++i) snprintf(t + 2 * i, 3, "%02x", (unsigned)(esp_random() & 0xFF));
  return String(t);
}

void wifi_connect() {
  // Vor dem ersten WiFi.mode() existiert der TCP/IP-Stack noch nicht: dann weder
  // disconnect() noch Sockets (WebServer) anfassen, sonst lwIP-Assert und Reboot.
  if (WiFi.getMode() != WIFI_OFF) WiFi.disconnect(true);
  g_was_connected = false;
  if (!g_enabled || !g_ssid.length()) {
    WiFi.mode(WIFI_OFF);
    return;
  }
  WiFi.mode(WIFI_STA);
  WiFi.setHostname(g_host.c_str());
  WiFi.setSleep(false);  // schnellere Antworten; Strom ist über 5Vsby genug da
  WiFi.setAutoReconnect(true);
  WiFi.begin(g_ssid.c_str(), g_psk.c_str());
  emit("ev wifi connecting %s", g_ssid.c_str());
}

void ota_begin() {
  ArduinoOTA.setHostname(g_host.c_str());
  ArduinoOTA.setPassword(g_token.c_str());
  ArduinoOTA.setRebootOnSuccess(true);
  ArduinoOTA.onStart([]() { emit("ev ota start %s", ArduinoOTA.getCommand() == U_FLASH ? "firmware" : "filesystem"); });
  ArduinoOTA.onEnd([]() { emit("ev ota done"); });
  ArduinoOTA.onError([](ota_error_t e) { emit("ev ota error %u", (unsigned)e); });
  ArduinoOTA.begin();  // startet auch mDNS (<host>.local)
  MDNS.addService("http", "tcp", 80);
  g_ota_started = true;
}

const char *wifi_state() {
  if (!g_enabled) return "off";
  if (!g_ssid.length()) return "unconfigured";
  switch (WiFi.status()) {
    case WL_CONNECTED: return "connected";
    case WL_NO_SSID_AVAIL: return "no-ssid";
    case WL_CONNECT_FAILED: return "auth-failed";
    default: return "connecting";
  }
}

void setup_routes() {
  static const char *hdrs[] = {"Authorization"};
  server.collectHeaders(hdrs, 1);

  server.on("/", HTTP_GET, []() { server.send_P(200, "text/html; charset=utf-8", kWebUi); });

  server.on("/api/cmd", HTTP_ANY, []() {
    String c = server.hasArg("cmd") ? server.arg("cmd") : server.arg("plain");
    c.trim();
    if (!c.length()) {
      if (!require_auth()) return;
      return server.send(400, "application/json", "{\"ok\":false,\"reply\":\"err empty\"}");
    }
    send_cmd(c);
  });

  // Kurzformen; Parameter optional per Query (?la=0, ?name=vol-up, ...)
  struct Simple {
    const char *path;
    const char *cmd;
  };
  static const Simple simple[] = {
      {"/api/status", "status"}, {"/api/on", "on"},         {"/api/standby", "standby"}, {"/api/as", "as"},
      {"/api/ivo", "ivo"},       {"/api/power", "power"},   {"/api/scan", "scan"},       {"/api/macros", "macro list"},
      {"/api/ops", "ops"},       {"/api/keys", "keys"},     {"/api/inactive", "inactive"},
  };
  for (const Simple &s : simple) {
    const char *cmd = s.cmd;
    server.on(s.path, HTTP_ANY, [cmd]() { send_cmd(cmd); });
  }
  server.on("/api/tvinfo", HTTP_ANY, []() { send_cmd("tvinfo " + (server.hasArg("la") ? server.arg("la") : String("0"))); });
  server.on("/api/probe", HTTP_ANY, []() {
    send_cmd("probe " + (server.hasArg("la") ? server.arg("la") : String("0")) + (server.hasArg("all") ? " all" : ""));
  });
  server.on("/api/key", HTTP_ANY, []() { send_cmd("key " + server.arg("name") + " " + (server.hasArg("la") ? server.arg("la") : String("0"))); });
  server.on("/api/play", HTTP_ANY, []() { send_cmd("play " + server.arg("name") + (server.hasArg("as-me") ? " as-me" : "")); });
  server.on("/api/learn", HTTP_ANY, []() {
    send_cmd("learn " + server.arg("name") + " " + (server.hasArg("sec") ? server.arg("sec") : String("10")));
  });
  server.on("/api/log", HTTP_GET, []() {
    if (!require_auth()) return;
    String j;
    app_log_json(server.hasArg("since") ? strtoul(server.arg("since").c_str(), nullptr, 10) : 0, j);
    server.send(200, "application/json", j);
  });

  // Firmware-Upload (multipart/form-data, Feld "firmware"); danach Neustart
  server.on(
      "/api/update", HTTP_POST,
      []() {
        if (!g_upload_auth) return (void)server.send(401, "application/json", "{\"ok\":false,\"reply\":\"err unauthorized\"}");
        if (g_upload_ok) {
          server.send(200, "application/json", "{\"ok\":true,\"reply\":\"ok update rebooting\"}");
          emit("ev ota done web");
          delay(500);
          ESP.restart();
        } else {
          server.send(500, "application/json", String("{\"ok\":false,\"reply\":\"err update ") + Update.errorString() + "\"}");
        }
      },
      []() {
        HTTPUpload &up = server.upload();
        if (up.status == UPLOAD_FILE_START) {
          g_upload_auth = authed();
          g_upload_ok = false;
          if (!g_upload_auth) return;
          emit("ev ota start web %s", up.filename.c_str());
          Update.begin(UPDATE_SIZE_UNKNOWN, U_FLASH);
        } else if (up.status == UPLOAD_FILE_WRITE) {
          if (g_upload_auth && Update.isRunning()) Update.write(up.buf, up.currentSize);
          app_pump();
        } else if (up.status == UPLOAD_FILE_END) {
          if (g_upload_auth) g_upload_ok = Update.end(true);
        } else if (up.status == UPLOAD_FILE_ABORTED) {
          if (Update.isRunning()) Update.abort();
        }
      });

  server.onNotFound([]() { server.send(404, "application/json", "{\"ok\":false,\"reply\":\"err not-found\"}"); });
}

}  // namespace

void net_begin() {
  np.begin("cecnet", false);
  g_ssid = np.getString("ssid", "");
  g_psk = np.getString("psk", "");
  g_enabled = np.getBool("en", true);
  g_host = np.getString("host", "tvcec");
  g_token = np.getString("token", "");
  if (g_token.length() < 8) {
    g_token = new_token();
    np.putString("token", g_token);
  }
  setup_routes();  // server.begin() erst nach der ersten WLAN-Verbindung
  wifi_connect();
}

void net_loop() {
  bool connected = g_enabled && WiFi.status() == WL_CONNECTED;
  if (connected && !g_was_connected) {
    emit("ev wifi connected ip=%s rssi=%d host=%s.local", WiFi.localIP().toString().c_str(), WiFi.RSSI(), g_host.c_str());
    if (!g_server_started) {
      server.begin();
      g_server_started = true;
    }
    if (!g_ota_started) ota_begin();
  } else if (!connected && g_was_connected) {
    emit("ev wifi disconnected");
  }
  g_was_connected = connected;
  if (connected) {
    server.handleClient();
    ArduinoOTA.handle();
  }
}

void net_status(Print &out) {
  out.printf(" wifi=%s", wifi_state());
  if (g_enabled && WiFi.status() == WL_CONNECTED)
    out.printf(" ip=%s rssi=%d host=%s.local", WiFi.localIP().toString().c_str(), WiFi.RSSI(), g_host.c_str());
}

bool net_command(const char *cmd, const char *arg, Print &out) {
  String a(arg);
  a.trim();
  if (!strcmp(cmd, "wifi")) {
    if (a.startsWith("ssid ")) {
      g_ssid = a.substring(5);
      np.putString("ssid", g_ssid);
      wifi_connect();
    } else if (a.startsWith("psk ")) {
      g_psk = a.substring(4);
      np.putString("psk", g_psk);
      wifi_connect();
    } else if (a == "on" || a == "off") {
      g_enabled = a == "on";
      np.putBool("en", g_enabled);
      wifi_connect();
    } else if (a == "reconnect") {
      wifi_connect();
    } else if (a == "scan") {
      if (WiFi.getMode() == WIFI_OFF) WiFi.mode(WIFI_STA);
      int n = WiFi.scanNetworks();
      for (int i = 0; i < n; ++i) out.printf("# ssid=\"%s\" rssi=%d ch=%d\n", WiFi.SSID(i).c_str(), WiFi.RSSI(i), WiFi.channel(i));
      WiFi.scanDelete();
      out.printf("ok wifi scan %d\n", n < 0 ? 0 : n);
      return true;
    } else if (a.length()) {
      out.println("err wifi ssid <s>|psk <p>|on|off|reconnect|scan");
      return true;
    }
    out.printf("ok wifi enabled=%d ssid=\"%s\" psk=%s state=%s", g_enabled, g_ssid.c_str(), g_psk.length() ? "set" : "empty",
               wifi_state());
    if (g_enabled && WiFi.status() == WL_CONNECTED)
      out.printf(" ip=%s rssi=%d", WiFi.localIP().toString().c_str(), WiFi.RSSI());
    out.println();
    return true;
  }
  if (!strcmp(cmd, "token")) {
    if (a == "new" || a.startsWith("set ")) {
      String t = a == "new" ? new_token() : a.substring(4);
      if (t.length() < 8) return out.println("err token min-8-chars"), true;
      g_token = t;
      np.putString("token", g_token);
      if (g_ota_started) ArduinoOTA.setPassword(g_token.c_str());  // greift bei der nächsten OTA-Sitzung
    }
    out.printf("ok token %s\n", g_token.c_str());
    return true;
  }
  if (!strcmp(cmd, "hostname")) {
    if (a.length()) {
      g_host = a;
      np.putString("host", g_host);
      out.printf("ok hostname %s (wirksam nach reboot)\n", g_host.c_str());
    } else {
      out.printf("ok hostname %s\n", g_host.c_str());
    }
    return true;
  }
  return false;
}
