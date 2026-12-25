// Fast Motion Blur: test-mode settings, read once per process.
//
// Source, in this order: the environment variable FMB_SETTINGS (host-free tests only; ignored
// inside Premiere, Media Encoder and PProHeadless), else the text file fmb-settings.txt in the
// folder that contains the loaded .plugin bundle, else defaults. Lines of the file are
// key=value; the variable uses commas instead of line breaks. Unknown keys and unreadable
// values mean the default.
//   fetch=0|1                                    (default 0)
//   debugView=off|triptych|previous|next|diff    (default off; anything but off implies fetch)
//   log=0|1                                      (default 0)
//   blur=1|0                                     (default 1; 0 forces pass-through, no engine; no effect yet)
//   speed=auto|<0.05..20>                        (default auto; forces the speed used for neighbour distance)
// Test mode only (fetch=1 or a debug view; ignored by the real render):
//   fetchStep=<0.25..8>                          (default 1; neighbour distance in source frames, times speed)
//   resize=0|1                                   (default 0; debug view scales neighbours of another size)
// No SDK types here.
#ifndef FMB_SETTINGS_H
#define FMB_SETTINGS_H

#include "PixelCopy.h"

#include <string>

namespace fmb
{
struct Settings
{
    bool fetch;
    DebugView debugView;
    bool log;
    bool blur;
    bool speedAuto;
    double speed;     // used only when !speedAuto
    double fetchStep; // test mode
    bool resize;      // test mode
};

// Thread-safe; the first call reads, every later call returns the same object.
const Settings& settings();

// Where the active settings came from, for the log line ("environment", "file <path>",
// "defaults (no file <path>)", ...). Valid for the life of the process.
const std::string& settingsSource();

// Text form for the log line, e.g. "fetch=1 debugView=diff log=0".
std::string describe(const Settings& s);

// Test-mode neighbour distance in host time units: llround(fetchStep * speedUsed * timeStep),
// speedUsed = forced speed, or 1 when speed=auto. At least 1 when timeStep > 0 (the neighbour is
// never the same instant); 0 when timeStep <= 0. Done in double; never overflows for valid settings.
long long testFetchDistance(const Settings& s, long long timeStep);

// Parses key=value text (separated by line breaks or commas). Exposed for tests.
Settings parseSettings(const std::string& text);
} // namespace fmb

#endif
