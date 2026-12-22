// Copy this file to config.h and fill it in. config.h is not committed.
#pragma once

#define WIFI_SSID "your-wifi"
#define WIFI_PASSWORD "your-wifi-password"

// The Raspberry Pi running unbound_box_gateway.py
#define GATEWAY_HOST "192.168.1.50"
#define GATEWAY_PORT 8090

// Letters, digits, - and _ only, at most 32
#define CAMERA_NAME "front-door"

// The same value as UNBOUND_CAM_SECRET on the Raspberry Pi
#define CAM_SECRET "paste-the-secret-here"

// Raise these if the camera records without a reason, lower them if it misses things
#define MOTION_THRESHOLD 18
#define MOTION_MIN_BLOCKS 4
