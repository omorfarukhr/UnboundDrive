// Motion detection on small RGB565 pictures. Plain C++ without Arduino, so it
// can be tested on a PC.
#pragma once
#include <stdint.h>

class MotionDetector {
 public:
  static const int kColumns = 16;
  static const int kRows = 12;
  static const int kBlocks = kColumns * kRows;

  // blockThreshold: brightness change (0-255) that counts for one block.
  // minBlocks: how many of the 192 blocks have to change.
  MotionDetector(int blockThreshold, int minBlocks)
      : blockThreshold_(blockThreshold), minBlocks_(minBlocks), warmup_(kWarmupFrames) {}

  // Feeds one picture (little-endian RGB565, as the camera library writes it).
  // Returns true if something moved compared to the last seconds.
  bool update(const uint8_t* pixels, int width, int height) {
    int brightness[kBlocks];
    int shift = 0;
    for (int b = 0; b < kBlocks; b++) {
      brightness[b] = blockBrightness(pixels, width, height, b % kColumns, b / kColumns);
      shift += brightness[b] * 16 - background_[b];
    }
    // The camera adjusting its exposure changes all blocks alike. That is not motion.
    shift /= kBlocks;

    int changed = 0;
    for (int b = 0; b < kBlocks; b++) {
      int difference = brightness[b] * 16 - background_[b] - shift;
      if (difference < 0) difference = -difference;
      if (difference > blockThreshold_ * 16) changed++;
      // The background follows slowly: things that stay become part of it.
      background_[b] += warmup_ > 0 ? brightness[b] * 16 - background_[b] : (brightness[b] * 16 - background_[b]) / 8;
    }
    if (warmup_ > 0) {
      warmup_--;
      return false;
    }
    return changed >= minBlocks_;
  }

 private:
  static const int kWarmupFrames = 10;  // exposure and white balance settle first

  static int blockBrightness(const uint8_t* pixels, int width, int height, int column, int row) {
    int x0 = column * width / kColumns, x1 = (column + 1) * width / kColumns;
    int y0 = row * height / kRows, y1 = (row + 1) * height / kRows;
    int sum = 0;
    for (int y = y0; y < y1; y++) {
      for (int x = x0; x < x1; x++) {
        const uint8_t* p = pixels + 2 * (y * width + x);
        int value = p[1] << 8 | p[0];
        int red = (value >> 11) << 3, green = (value >> 5 & 63) << 2, blue = (value & 31) << 3;
        sum += (red * 77 + green * 150 + blue * 29) >> 8;
      }
    }
    return sum / ((x1 - x0) * (y1 - y0));
  }

  int blockThreshold_;
  int minBlocks_;
  int warmup_;
  int background_[kBlocks] = {};  // times 16
};
