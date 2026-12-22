// UnboundCam: ESP32-CAM (AI-Thinker) that sends motion clips to an UnboundBox.
//
// Board: "AI Thinker ESP32-CAM", with PSRAM. Copy config.example.h to config.h
// before compiling. See ../README.md.

#include <Arduino.h>
#include <HTTPClient.h>
#include <WiFi.h>
#include <esp_camera.h>
#include <img_converters.h>
#include <mbedtls/md.h>

#include "config.h"
#include "motion.h"

static const uint32_t kFrameIntervalMs = 150;      // about 6 frames per second
static const uint32_t kKeepRecordingMs = 5000;     // after the last motion
static const uint32_t kMaxClipMs = 60000;          // then a new clip starts
static const uint32_t kRestartWithoutWifiMs = 600000;
static const int kMaxFailedFrames = 5;

// Frames are 640x480. Decoded at 1/8 size that is enough to see motion.
static const int kSmallWidth = 80;
static const int kSmallHeight = 60;
static uint8_t* smallPicture;

static MotionDetector motion(MOTION_THRESHOLD, MOTION_MIN_BLOCKS);
static WiFiClient wifi;
static HTTPClient http;

static char clip[9] = "";  // empty while not recording
static uint32_t clipStarted, lastMotion, lastFrame, lastWifi;
static int frameNumber, failedFrames;

static void stopForever(const char* message) {
  Serial.println(message);
  delay(10000);
  ESP.restart();
}

static void startCamera() {
  camera_config_t config = {};
  config.ledc_channel = LEDC_CHANNEL_0;
  config.ledc_timer = LEDC_TIMER_0;
  config.pin_d0 = 5;
  config.pin_d1 = 18;
  config.pin_d2 = 19;
  config.pin_d3 = 21;
  config.pin_d4 = 36;
  config.pin_d5 = 39;
  config.pin_d6 = 34;
  config.pin_d7 = 35;
  config.pin_xclk = 0;
  config.pin_pclk = 22;
  config.pin_vsync = 25;
  config.pin_href = 23;
  config.pin_sccb_sda = 26;
  config.pin_sccb_scl = 27;
  config.pin_pwdn = 32;
  config.pin_reset = -1;
  config.xclk_freq_hz = 20000000;
  config.pixel_format = PIXFORMAT_JPEG;
  config.frame_size = FRAMESIZE_VGA;
  config.jpeg_quality = 12;
  config.fb_count = 2;
  config.fb_location = CAMERA_FB_IN_PSRAM;
  config.grab_mode = CAMERA_GRAB_LATEST;
  if (esp_camera_init(&config) != ESP_OK) stopForever("Camera not found. Check the ribbon cable.");
}

// The type of the last parameter differs between versions of the camera
// library, but 3 means 1/8 size in all of them.
template <typename Scale>
static bool decodeSmall(bool (*decode)(const uint8_t*, size_t, uint8_t*, Scale), const camera_fb_t* frame) {
  return decode(frame->buf, frame->len, smallPicture, static_cast<Scale>(3));
}

// HMAC-SHA256 over "<camera>/<clip>/<part>\n" and the body. The secret itself
// is never sent.
static String signature(const String& message, const uint8_t* body, size_t length) {
  uint8_t digest[32];
  mbedtls_md_context_t context;
  mbedtls_md_init(&context);
  mbedtls_md_setup(&context, mbedtls_md_info_from_type(MBEDTLS_MD_SHA256), 1);
  mbedtls_md_hmac_starts(&context, reinterpret_cast<const uint8_t*>(CAM_SECRET), strlen(CAM_SECRET));
  mbedtls_md_hmac_update(&context, reinterpret_cast<const uint8_t*>(message.c_str()), message.length());
  if (length > 0) mbedtls_md_hmac_update(&context, body, length);
  mbedtls_md_hmac_finish(&context, digest);
  mbedtls_md_free(&context);

  char hex[65];
  for (int i = 0; i < 32; i++) snprintf(hex + 2 * i, 3, "%02x", digest[i]);
  return String(hex);
}

static bool post(const String& part, uint8_t* body, size_t length) {
  String path = String(CAMERA_NAME) + "/" + clip + "/" + part;
  http.setReuse(true);
  http.setConnectTimeout(3000);
  http.setTimeout(5000);
  if (!http.begin(wifi, GATEWAY_HOST, GATEWAY_PORT, "/cam/" + path)) return false;
  http.addHeader("Content-Type", "image/jpeg");
  http.addHeader("X-Signature", signature(path + "\n", body, length));
  int status = http.POST(body, length);
  http.end();
  if (status != 204) Serial.printf("Gateway answered %d for %s\n", status, path.c_str());
  return status == 204;
}

static void finishClip() {
  // If this gets lost, the gateway closes the clip by itself after some seconds
  post("end", nullptr, 0);
  Serial.printf("Clip %s: %d frames\n", clip, frameNumber);
  clip[0] = '\0';
}

static bool wifiReady() {
  if (WiFi.status() == WL_CONNECTED) {
    lastWifi = millis();
    return true;
  }
  if (millis() - lastWifi > kRestartWithoutWifiMs) ESP.restart();
  return false;
}

void setup() {
  Serial.begin(115200);
  if (!psramFound()) stopForever("This board has no PSRAM, which the camera needs.");
  smallPicture = static_cast<uint8_t*>(ps_malloc(kSmallWidth * kSmallHeight * 2));
  if (smallPicture == nullptr) stopForever("Out of memory.");
  startCamera();
  WiFi.mode(WIFI_STA);
  WiFi.setAutoReconnect(true);
  WiFi.begin(WIFI_SSID, WIFI_PASSWORD);
  lastWifi = millis();
}

void loop() {
  if (!wifiReady() || millis() - lastFrame < kFrameIntervalMs) {
    delay(5);
    return;
  }
  lastFrame = millis();

  camera_fb_t* frame = esp_camera_fb_get();
  if (frame == nullptr) return;

  if (frame->width == kSmallWidth * 8 && frame->height == kSmallHeight * 8 && decodeSmall(jpg2rgb565, frame) &&
      motion.update(smallPicture, kSmallWidth, kSmallHeight)) {
    lastMotion = millis();
    if (clip[0] == '\0') {
      snprintf(clip, sizeof(clip), "%08lx", static_cast<unsigned long>(esp_random()));
      clipStarted = lastMotion;
      frameNumber = failedFrames = 0;
    }
  }

  if (clip[0] != '\0') {
    failedFrames = post(String(frameNumber++), frame->buf, frame->len) ? 0 : failedFrames + 1;
  }
  esp_camera_fb_return(frame);

  if (clip[0] != '\0' && (millis() - lastMotion > kKeepRecordingMs || millis() - clipStarted > kMaxClipMs ||
                          failedFrames >= kMaxFailedFrames)) {
    finishClip();
  }
}
