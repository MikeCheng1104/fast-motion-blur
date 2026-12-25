#include "Settings.h"

#include <dlfcn.h>
#include <unistd.h>

#include <cmath>
#include <cstdlib>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <sstream>

namespace
{
std::string trim(const std::string& s)
{
    const char* ws = " \t\r\n";
    const size_t b = s.find_first_not_of(ws);
    if (b == std::string::npos)
    {
        return "";
    }
    const size_t e = s.find_last_not_of(ws);
    return s.substr(b, e - b + 1);
}

// Any function of this image will do for dladdr; this one lives in the same bundle as EffectMain.
void anchor() {}

struct Loaded
{
    fmb::Settings s;
    std::string source;
};

bool hostIgnoresEnvironment()
{
    const char* p = getprogname();
    if (p == nullptr)
    {
        return false;
    }
    return std::strncmp(p, "Adobe Premiere Pro", 18) == 0 || std::strncmp(p, "Adobe Media Encoder", 19) == 0 ||
           std::strcmp(p, "PProHeadless") == 0;
}

// Folder that contains the loaded .plugin bundle, or "" if it cannot be found.
std::string bundleParentFolder()
{
    Dl_info info;
    if (dladdr(reinterpret_cast<void*>(&anchor), &info) == 0 || info.dli_fname == nullptr)
    {
        return "";
    }
    std::string path = info.dli_fname; // .../X.plugin/Contents/MacOS/X
    const size_t pos = path.rfind(".plugin/");
    if (pos == std::string::npos)
    {
        return "";
    }
    const size_t slash = path.rfind('/', pos);
    if (slash == std::string::npos)
    {
        return "";
    }
    return slash == 0 ? "/" : path.substr(0, slash);
}

// Plain decimal only ("2", "0.25"): digits with at most one dot, at least one digit. No sign,
// exponent, hex, inf or nan. True and out set only when the value is within [lo, hi].
bool parseDecimal(const std::string& v, double lo, double hi, double& out)
{
    int digits = 0, dots = 0;
    for (char c : v)
    {
        if (c >= '0' && c <= '9') ++digits;
        else if (c == '.') ++dots;
        else return false;
    }
    if (digits == 0 || dots > 1)
    {
        return false;
    }
    const double d = std::strtod(v.c_str(), nullptr);
    if (!std::isfinite(d) || d < lo || d > hi)
    {
        return false;
    }
    out = d;
    return true;
}

Loaded load()
{
    Loaded r;
    r.s = fmb::parseSettings("");
    r.source = "defaults";
    try
    {
        const char* env = std::getenv("FMB_SETTINGS");
        if (env != nullptr && !hostIgnoresEnvironment())
        {
            r.s = fmb::parseSettings(env);
            r.source = "environment FMB_SETTINGS";
            return r;
        }
        const std::string dir = bundleParentFolder();
        if (dir.empty())
        {
            r.source = "defaults (bundle folder not found)";
            return r;
        }
        const std::string file = (dir == "/" ? "" : dir) + "/fmb-settings.txt";
        std::ifstream in(file);
        if (!in)
        {
            r.source = "defaults (no file " + file + ")";
            return r;
        }
        std::stringstream ss;
        ss << in.rdbuf();
        r.s = fmb::parseSettings(ss.str());
        r.source = "file " + file;
    }
    catch (...)
    {
        r.s = fmb::parseSettings("");
        r.source = "defaults (settings could not be read)";
    }
    return r;
}

const Loaded& loaded()
{
    // Function-local static: initialised once, thread-safe, never changed afterwards.
    static const Loaded value = load();
    return value;
}
} // namespace

namespace fmb
{
Settings parseSettings(const std::string& text)
{
    Settings s{false, DebugView::Off, false, true, true, 1.0, 1.0, false};
    std::string line;
    std::string normalized = text;
    for (char& c : normalized)
    {
        if (c == ',')
        {
            c = '\n';
        }
    }
    std::istringstream in(normalized);
    while (std::getline(in, line))
    {
        const size_t eq = line.find('=');
        if (eq == std::string::npos)
        {
            continue;
        }
        const std::string key = trim(line.substr(0, eq));
        const std::string value = trim(line.substr(eq + 1));
        if (key == "fetch")
        {
            if (value == "1") s.fetch = true;
            else if (value == "0") s.fetch = false;
        }
        else if (key == "log")
        {
            if (value == "1") s.log = true;
            else if (value == "0") s.log = false;
        }
        else if (key == "blur")
        {
            if (value == "1") s.blur = true;
            else if (value == "0") s.blur = false;
        }
        else if (key == "resize")
        {
            if (value == "1") s.resize = true;
            else if (value == "0") s.resize = false;
        }
        else if (key == "fetchStep")
        {
            double d;
            if (parseDecimal(value, 0.25, 8.0, d)) s.fetchStep = d;
        }
        else if (key == "speed")
        {
            double d;
            if (value == "auto") s.speedAuto = true;
            else if (parseDecimal(value, 0.05, 20.0, d))
            {
                s.speedAuto = false;
                s.speed = d;
            }
        }
        else if (key == "debugView")
        {
            if (value == "off") s.debugView = DebugView::Off;
            else if (value == "triptych") s.debugView = DebugView::Triptych;
            else if (value == "previous") s.debugView = DebugView::Previous;
            else if (value == "next") s.debugView = DebugView::Next;
            else if (value == "diff") s.debugView = DebugView::Diff;
        }
    }
    if (s.debugView != DebugView::Off)
    {
        s.fetch = true;
    }
    return s;
}

const Settings& settings()
{
    return loaded().s;
}

const std::string& settingsSource()
{
    return loaded().source;
}

std::string describe(const Settings& s)
{
    const char* view = "off";
    switch (s.debugView)
    {
    case DebugView::Triptych: view = "triptych"; break;
    case DebugView::Previous: view = "previous"; break;
    case DebugView::Next: view = "next"; break;
    case DebugView::Diff: view = "diff"; break;
    case DebugView::Off: break;
    }
    auto num = [](double d) {
        char buf[32];
        std::snprintf(buf, sizeof buf, "%g", d);
        return std::string(buf);
    };
    return std::string("fetch=") + (s.fetch ? "1" : "0") + " debugView=" + view + " log=" + (s.log ? "1" : "0") +
           " blur=" + (s.blur ? "1" : "0") + " speed=" + (s.speedAuto ? std::string("auto") : num(s.speed)) +
           " fetchStep=" + num(s.fetchStep) + " resize=" + (s.resize ? "1" : "0");
}

long long testFetchDistance(const Settings& s, long long timeStep)
{
    if (timeStep <= 0)
    {
        return 0;
    }
    const double speedUsed = s.speedAuto ? 1.0 : s.speed;
    const long long d = std::llround(s.fetchStep * speedUsed * static_cast<double>(timeStep));
    return d < 1 ? 1 : d;
}
} // namespace fmb
