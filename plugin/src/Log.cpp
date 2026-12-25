#include "Log.h"

#include "Settings.h"

#include <os/log.h>

#include <cstdarg>
#include <cstdio>

namespace
{
os_log_t Logger()
{
    // Function-local static: created once, thread-safe, never changed afterwards.
    static const os_log_t log = os_log_create("com.fastmotionblur.effect", "effect");
    return log;
}

void Write(os_log_type_t type, const char* fmt, va_list args)
{
    char buf[512];
    vsnprintf(buf, sizeof buf, fmt, args);
    os_log_with_type(Logger(), type, "%{public}s", buf);
}
} // namespace

namespace fmb
{
void LogInfo(const char* fmt, ...)
{
    va_list args;
    va_start(args, fmt);
    Write(OS_LOG_TYPE_DEFAULT, fmt, args);
    va_end(args);
}

bool logEnabled()
{
    return settings().log;
}

void LogFrame(const char* fmt, ...)
{
    if (!settings().log)
    {
        return;
    }
    va_list args;
    va_start(args, fmt);
    Write(OS_LOG_TYPE_DEFAULT, fmt, args);
    va_end(args);
}

void LogError(const char* fmt, ...)
{
    va_list args;
    va_start(args, fmt);
    Write(OS_LOG_TYPE_ERROR, fmt, args);
    va_end(args);
}
} // namespace fmb
