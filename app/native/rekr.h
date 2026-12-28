// The macOS side of Rekr. Blood (main.blood) decides what happens; this layer
// only draws the pill, captures the screen and touches the clipboard.
#pragma once
#include <stddef.h>
#include <stdint.h>

// Events returned by rekr_next_event. Keep in step with Event in main.blood.
enum {
  REKR_TOGGLE = 1,    // Record or Stop, from the pill or the shortcut
  REKR_AGAIN = 2,     // Record again
  REKR_DELETE = 3,    // Delete the finished recording
  REKR_MIC_OFF = 4,
  REKR_SCREEN = 5,
  REKR_WINDOW = 6,
  REKR_AREA = 7,
  REKR_QUIT = 8,
  REKR_TICK = 9,      // Once a second while recording
  REKR_STARTED = 10,
  REKR_FINISHED = 11, // The file is complete on disk
  REKR_FAILED = 12,
  REKR_CANCELLED = 13, // The person backed out of choosing a window or area
  REKR_ICON = 14,     // Menu bar icon clicked
  REKR_CODEC = 15,    // "Plays Everywhere" switch in the menu
  REKR_EXPIRED = 16,  // The "Copied" pill has been up long enough
  REKR_DENIED = 17,   // No screen recording permission
  REKR_CLOSE = 18,    // Put the pill away; Rekr stays in the menu bar
  REKR_MIC_ON = 19,   // A microphone was chosen from the list
  REKR_VIDEO = 20,
  REKR_IMAGE = 21,
};

void rekr_init(void);
uint32_t rekr_next_event(void);
uint32_t rekr_pref(const uint8_t *key, size_t n, uint32_t fallback);
void rekr_set_pref(const uint8_t *key, size_t n, uint32_t value);
void rekr_show_ready(uint32_t image, uint32_t mode, uint32_t mic);
void rekr_show_recording(const uint8_t *time, size_t n);
void rekr_show_copied(uint32_t image, const uint8_t *detail, size_t n);
void rekr_show_message(const uint8_t *text, size_t n, uint32_t settings);
void rekr_hide(void);
// Lets the person pick a window (1) or an area (2) now; 0 forgets the last pick.
void rekr_choose(uint32_t mode);
uint32_t rekr_visible(void);
// An image goes straight to REKR_FINISHED: there is nothing to stop.
void rekr_start(uint32_t image, uint32_t mode, uint32_t mic, uint32_t h264, const uint8_t *path, size_t n);
void rekr_stop(void);
void rekr_recording_began(void);
void rekr_recording_ended(void);
uint32_t rekr_copy(const uint8_t *path, size_t n);
uint32_t rekr_delete(const uint8_t *path, size_t n);
uint64_t rekr_file_size(const uint8_t *path, size_t n);
// Writes a new file path into out and returns its length (0 if it can't).
uint64_t rekr_new_path(uint32_t image, uint32_t h264, uint8_t *out, size_t cap);
// Records Rekr's own moving test window and prints what it cost.
uint32_t rekr_bench(uint32_t seconds, uint32_t h264);
