// SPDX-FileCopyrightText: Copyright 2026 Mark Hall
// SPDX-License-Identifier: GPL-2.0-or-later
// Ray tracing settings: chip classification, the start decision, ini parse/round trip, BB_RT.
#include <cassert>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <sstream>
#include <string>
#include <unistd.h>
#include "bbport_rt_support.h"
#include "bbport_settings.h"

static std::string Read(const char* path) {
    std::ifstream f(path);
    std::stringstream s;
    s << f.rdbuf();
    return s.str();
}
static void Write(const char* path, const char* text) {
    std::ofstream f(path);
    f << text;
}
static int Count(const std::string& text, const std::string& line) {
    int n = 0;
    std::istringstream in(text);
    for (std::string l; std::getline(in, l);) n += l == line;
    return n;
}

int main() {
    using namespace BbSettings;
    // Classification.
    for (const char* n : {"Apple M3 Pro", "Apple M4 Max", "Apple M3 Ultra", "Apple M6 Pro"})
        assert(ClassifyRtChip(n, true) == RtSupport::Recommended);
    for (const char* n : {"Apple M3", "Apple M4", "Apple M5", "Apple Paravirtual device",
                          "Apple M3 Professional", "Apple M3 Maxwell"})
        assert(ClassifyRtChip(n, true) == RtSupport::Offered);
    assert(ClassifyRtChip("Apple M2 Max", false) == RtSupport::Unsupported);
    assert(ClassifyRtChip("Apple M1", false) == RtSupport::Unsupported);
    assert(ClassifyRtChip("Apple M4 Max", false) == RtSupport::Unsupported);
    // Start decision.
    assert(ResolveRtStart(RtAuto, RtSupport::Recommended));
    assert(!ResolveRtStart(RtAuto, RtSupport::Offered));
    assert(!ResolveRtStart(RtAuto, RtSupport::Unsupported));
    assert(ResolveRtStart(RtOn, RtSupport::Offered));
    assert(ResolveRtStart(RtOn, RtSupport::Recommended));
    assert(!ResolveRtStart(RtOn, RtSupport::Unsupported));
    assert(!ResolveRtStart(RtOff, RtSupport::Recommended));

    char config[] = "/tmp/bbport-rt-settings-XXXXXX";
    int fd = mkstemp(config);
    assert(fd >= 0);
    close(fd);
    setenv("BB_CONFIG", config, 1);
    unsetenv("BB_RT");
    Values& v = Get();

    auto load = [&](const char* text) {
        Write(config, text);
        v.ray_tracing = RtAuto;
        v.rt_quality = RtMedium;
        Load();
    };
    load("");
    assert(v.ray_tracing == RtAuto && v.rt_quality == RtMedium);
    load("ray_tracing=on\n");
    assert(v.ray_tracing == RtOn);
    load("ray_tracing=off\n");
    assert(v.ray_tracing == RtOff);
    load("ray_tracing=auto\n");
    assert(v.ray_tracing == RtAuto);
    load("ray_tracing=yes\n");
    assert(v.ray_tracing == RtAuto);
    load("ray_tracing_quality=high\n");
    assert(v.rt_quality == RtHigh);
    load("ray_tracing_quality=low\n");
    assert(v.rt_quality == RtLow);
    load("ray_tracing_quality=ultra\n");
    assert(v.rt_quality == RtMedium);

    // Round trip.
    load("ray_tracing=on\nray_tracing_quality=low\n");
    Save();
    std::string out = Read(config);
    assert(Count(out, "ray_tracing=on") == 1 && Count(out, "ray_tracing_quality=low") == 1);
    load(out.c_str());
    assert(v.ray_tracing == RtOn && v.rt_quality == RtLow);
    // A file without the keys gains the defaults.
    load("upscaler=off\n");
    Save();
    out = Read(config);
    assert(Count(out, "ray_tracing=auto") == 1 && Count(out, "ray_tracing_quality=medium") == 1);

    // Environment.
    setenv("BB_RT", "1", 1);
    load("ray_tracing=off\n");
    assert(v.ray_tracing == RtOn);
    setenv("BB_RT", "0", 1);
    load("ray_tracing=on\n");
    assert(v.ray_tracing == RtOff);
    unsetenv("BB_RT");

    // Runtime state defaults, not persisted.
    assert(!v.rt_live && v.rt_support == int(RtSupport::Unsupported));
    Save();
    assert(Read(config).find("rt_live") == std::string::npos);
    unlink(config);
    std::puts("rt-settings-test: PASS");
}
