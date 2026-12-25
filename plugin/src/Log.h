// Fast Motion Blur: logging through os_log (subsystem com.fastmotionblur.effect).
// Read it with:  log show --last 5m --predicate 'subsystem == "com.fastmotionblur.effect"'
#ifndef FMB_LOG_H
#define FMB_LOG_H

#if defined(__GNUC__)
#define FMB_PRINTF_LIKE(a, b) __attribute__((format(printf, a, b)))
#else
#define FMB_PRINTF_LIKE(a, b)
#endif

namespace fmb
{
// Lifecycle and errors: always written.
void LogInfo(const char* fmt, ...) FMB_PRINTF_LIKE(1, 2);
void LogError(const char* fmt, ...) FMB_PRINTF_LIKE(1, 2);

// Per-frame lines: written only when the setting log=1 is on (otherwise nothing, and the
// arguments are still evaluated, so callers check logEnabled() before gathering costly ones).
bool logEnabled();
void LogFrame(const char* fmt, ...) FMB_PRINTF_LIKE(1, 2);
} // namespace fmb

#endif
