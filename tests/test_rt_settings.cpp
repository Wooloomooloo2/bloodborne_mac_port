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
    // The overlay row: why the switch is disabled (Task 4), and the cost line.
    {
        const auto off = [](RtSupport s, bool metal, bool created, bool unavailable) {
            return RtRow(s, metal, created, unavailable);
        };
        assert(!off(RtSupport::Unsupported, true, false, false).usable);
        assert(std::string(off(RtSupport::Unsupported, true, false, false).note) ==
               "Needs an M3 or newer");
        assert(!off(RtSupport::Offered, false, false, false).usable);
        assert(std::string(off(RtSupport::Offered, false, false, false).note) ==
               "Needs the Metal renderer");
        assert(!off(RtSupport::Recommended, true, true, true).usable);
        assert(std::string(off(RtSupport::Recommended, true, true, true).note) ==
               "Unavailable this session (see log)");
        assert(off(RtSupport::Offered, true, true, false).usable);
        assert(off(RtSupport::Recommended, true, true, false).note[0] == 0);
        char line[48];
        RtCostLine(line, sizeof(line), 1.26f);
        assert(std::string(line) == "Ray tracing: 1.3 ms");
        RtCostLine(line, sizeof(line), 0.0f);
        assert(std::string(line) == "Ray tracing: 0.0 ms");
    }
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
    // The effects: auto follows the level (Low: the moon alone), on and off hold at any level;
    // a value outside the three reads as auto.
    static_assert(RtDefaultQuality == RtLow);
    static_assert(!RtLevelHasExtras(RtLow) && RtLevelHasExtras(RtMedium) &&
                  RtLevelHasExtras(RtHigh) && !RtLevelHasExtras(7) && !RtLevelHasExtras(-3));
    for (int level : {RtLow, RtMedium, RtHigh}) {
        assert(ResolveRtEffect(RtAuto, level) == (level != RtLow));
        assert(ResolveRtEffect(RtOn, level));
        assert(!ResolveRtEffect(RtOff, level));
        assert(ResolveRtEffect(5, level) == (level != RtLow));
    }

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
        v.rt_quality = RtDefaultQuality;
        v.rt_ao = RtAuto;
        v.rt_lights = RtAuto;
        v.rt_ao_strength = RtDefaultAoStrength;
        Load();
    };
    // A fresh Values: Low, both effects following it.
    assert(v.rt_quality == RtLow && v.rt_ao == RtAuto && v.rt_lights == RtAuto &&
           v.rt_ao_strength == 0.8f);
    load("");
    assert(v.ray_tracing == RtAuto && v.rt_quality == RtLow);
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
    load("ray_tracing_quality=medium\n");
    assert(v.rt_quality == RtMedium);
    load("ray_tracing_quality=ultra\n");
    assert(v.rt_quality == RtLow);
    load("ray_tracing_ao=on\nray_tracing_lights=off\nray_tracing_ao_strength=0.35\n");
    assert(v.rt_ao == RtOn && v.rt_lights == RtOff && v.rt_ao_strength == 0.35f);
    load("ray_tracing_ao=0\nray_tracing_lights=1\nray_tracing_ao_strength=7\n");
    assert(v.rt_ao == RtOff && v.rt_lights == RtOn && v.rt_ao_strength == 1.0f);
    load("ray_tracing_ao=maybe\nray_tracing_lights=auto\nray_tracing_ao_strength=-2\n");
    assert(v.rt_ao == RtAuto && v.rt_lights == RtAuto && v.rt_ao_strength == 0.0f);

    // Round trip.
    load("ray_tracing=on\nray_tracing_quality=low\n");
    Save();
    std::string out = Read(config);
    assert(Count(out, "ray_tracing=on") == 1 && Count(out, "ray_tracing_quality=low") == 1);
    load(out.c_str());
    assert(v.ray_tracing == RtOn && v.rt_quality == RtLow);
    load("ray_tracing_quality=high\nray_tracing_ao=off\nray_tracing_lights=on\n"
         "ray_tracing_ao_strength=0.50\n");
    Save();
    out = Read(config);
    assert(Count(out, "ray_tracing_quality=high") == 1 && Count(out, "ray_tracing_ao=off") == 1 &&
           Count(out, "ray_tracing_lights=on") == 1 &&
           Count(out, "ray_tracing_ao_strength=0.50") == 1);
    load(out.c_str());
    assert(v.rt_quality == RtHigh && v.rt_ao == RtOff && v.rt_lights == RtOn &&
           v.rt_ao_strength == 0.5f);
    // A file without the keys gains the defaults.
    load("upscaler=off\n");
    Save();
    out = Read(config);
    assert(Count(out, "ray_tracing=auto") == 1 && Count(out, "ray_tracing_quality=low") == 1 &&
           Count(out, "ray_tracing_ao=auto") == 1 && Count(out, "ray_tracing_lights=auto") == 1 &&
           Count(out, "ray_tracing_ao_strength=0.80") == 1);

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
