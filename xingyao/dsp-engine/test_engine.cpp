#include <sys/wait.h>
#include <unistd.h>
// Offline test harness for xyaudio::Engine (no CoreAudio needed).
//   T1 passthrough must be bit-exact identity.
//   T2 FIR-only output must match reference_fir.py (max abs diff < 1e-6).
//   T3 each factory preset on a 1 s sweep+noise: finite, |out| <= 1.0, RMS printed.
// Run from this directory (reference_fir.py is invoked by relative path).
// Optional args: [firPath] [referenceScriptPath]

#include "engine.hpp"
#include "factory_params.hpp"

#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

namespace {

constexpr double kPi = 3.14159265358979323846;

struct Lcg {
    uint32_t s;
    explicit Lcg(uint32_t seed) : s(seed) {}
    float next01() { // [0,1)
        s = s * 1664525u + 1013904223u;
        return (float)((s >> 8) & 0xFFFFFFu) * (1.0f / 16777216.0f);
    }
    float bipolar() { return next01() * 2.0f - 1.0f; } // [-1,1)
};

bool FileExists(const char* path) {
    std::FILE* f = std::fopen(path, "rb");
    if (!f) return false;
    std::fclose(f);
    return true;
}

bool WriteInterleaved(const char* path, const std::vector<float>& l,
                      const std::vector<float>& r) {
    std::FILE* f = std::fopen(path, "wb");
    if (!f) return false;
    for (size_t i = 0; i < l.size(); ++i) {
        if (std::fwrite(&l[i], sizeof(float), 1, f) != 1 ||
            std::fwrite(&r[i], sizeof(float), 1, f) != 1) {
            std::fclose(f);
            return false;
        }
    }
    std::fclose(f);
    return true;
}

bool ReadInterleaved(const char* path, std::vector<float>& l, std::vector<float>& r) {
    std::FILE* f = std::fopen(path, "rb");
    if (!f) return false;
    std::fseek(f, 0, SEEK_END);
    long size = std::ftell(f);
    std::rewind(f);
    if (size < 0 || size % 8 != 0) { std::fclose(f); return false; }
    size_t frames = (size_t)size / 8;
    l.assign(frames, 0.0f);
    r.assign(frames, 0.0f);
    bool ok = true;
    for (size_t i = 0; i < frames && ok; ++i)
        ok = std::fread(&l[i], sizeof(float), 1, f) == 1 &&
             std::fread(&r[i], sizeof(float), 1, f) == 1;
    std::fclose(f);
    return ok;
}

xyaudio::Params PassthroughParams() {
    xyaudio::Params p{}; // defaults: everything off, gains 0 dB
    p.masterInDb = 0.0f; p.masterOutDb = 0.0f;
    p.firOn = false;
    return p;
}

int g_failures = 0;
void Report(const char* name, bool ok, const std::string& detail) {
    std::printf("%s %s: %s\n", ok ? "PASS" : "FAIL", name, detail.c_str());
    if (!ok) ++g_failures;
}

bool TestT1() {
    const int n = 1024;
    std::vector<float> inL(n), inR(n);
    Lcg lcg(0x1234567u);
    for (int i = 0; i < n; ++i) {
        double t = (double)i / 48000.0;
        inL[i] = (float)(0.6 * std::sin(2 * kPi * 440.0 * t)) + 0.2f * lcg.bipolar();
        inR[i] = (float)(0.5 * std::sin(2 * kPi * 880.0 * t + 0.3)) + 0.2f * lcg.bipolar();
    }
    // Edge values that must survive bit-exactly (passthrough fast path).
    inL[0] = 0.0f; inL[1] = -0.0f; inL[2] = 1e-30f; inL[3] = -1.0f;
    inR[0] = 1.0f; inR[1] = -1.0f; inR[2] = 123.5f; inR[3] = -0.0f;
    std::vector<float> outL = inL, outR = inR;
    xyaudio::Engine e;
    e.SetParams(PassthroughParams());
    for (int off = 0; off < n; off += 256)
        e.Process(outL.data() + off, outR.data() + off, 256);
    bool same = std::memcmp(outL.data(), inL.data(), n * sizeof(float)) == 0 &&
                std::memcmp(outR.data(), inR.data(), n * sizeof(float)) == 0;
    char buf[160];
    std::snprintf(buf, sizeof(buf), "bit-exact=%d frames=%llu (expect 1024)",
                  (int)same, (unsigned long long)e.Frames());
    bool ok = same && e.Frames() == (uint64_t)n;
    Report("T1 passthrough", ok, buf);
    return ok;
}

bool TestT2(const char* firPath, const char* refScript) {
    const int n = 512;
    std::vector<float> inL(n), inR(n);
    Lcg lcg(0xABCDEFu);
    for (int i = 0; i < n; ++i) {
        double t = (double)i / 48000.0;
        inL[i] = (float)(0.6 * std::sin(2 * kPi * 440.0 * t)) + 0.25f * lcg.bipolar();
        inR[i] = (float)(0.5 * std::sin(2 * kPi * 880.0 * t + 0.3)) + 0.25f * lcg.bipolar();
    }
    inL[10] = 1.0f;  // impulse exposes tap orientation / channel order
    inR[10] = -0.75f;
    const char* inBin = "firtest_input.bin";
    const char* outBin = "firtest_engine.bin";
    const char* expBin = "firtest_expected.bin";
    if (!WriteInterleaved(inBin, inL, inR)) {
        Report("T2 FIR-only", false, "cannot write input bin");
        return false;
    }
    std::vector<float> outL = inL, outR = inR;
    xyaudio::Engine e;
    if (!e.Load(firPath)) {
        Report("T2 FIR-only", false, "Engine::Load failed");
        return false;
    }
    xyaudio::Params p = PassthroughParams();
    p.firOn = true; // everything else off
    e.SetParams(p);
    for (int off = 0; off < n; off += 256) // two blocks: exercises history carry
        e.Process(outL.data() + off, outR.data() + off, 256);
    if (!WriteInterleaved(outBin, outL, outR)) {
        Report("T2 FIR-only", false, "cannot write engine bin");
        return false;
    }
    int rc = -1;
    pid_t child = fork();
    if (child == 0) {
        execlp("python3", "python3", refScript, inBin, firPath, expBin, (char*)nullptr);
        _exit(127);
    }
    if (child > 0 && waitpid(child, &rc, 0) < 0) rc = -1;
    if (rc != 0) {
        Report("T2 FIR-only", false, "reference_fir.py failed rc=" + std::to_string(rc));
        return false;
    }
    std::vector<float> expL, expR;
    if (!ReadInterleaved(expBin, expL, expR) || expL.size() != (size_t)n) {
        Report("T2 FIR-only", false, "cannot read expected bin");
        return false;
    }
    double maxDiff = 0.0;
    for (int i = 0; i < n; ++i) {
        maxDiff = std::max(maxDiff, (double)std::fabs(outL[i] - expL[i]));
        maxDiff = std::max(maxDiff, (double)std::fabs(outR[i] - expR[i]));
    }
    char buf[160];
    std::snprintf(buf, sizeof(buf), "maxAbsDiff=%.3g (threshold 1e-6), frames=%llu",
                  maxDiff, (unsigned long long)e.Frames());
    bool ok = maxDiff < 1e-6;
    Report("T2 FIR-only", ok, buf);
    return ok;
}

bool TestT3(const char* firPath) {
    const char* names[4] = {"Music", "Movie", "Gaming", "Communication"};
    const int n = 48000; // 1 s
    bool allOk = true;
    for (int m = 0; m < 4; ++m) {
        xyaudio::Engine e;
        if (!e.Load(firPath)) {
            Report("T3 factory presets", false, "Load failed");
            return false;
        }
        e.SetParams(xyaudio::factoryPreset[m]);
        Lcg lcg(0x7777u + (uint32_t)m * 131u);
        double phase = 0.0;
        double sumSq = 0.0, maxAbs = 0.0;
        bool finite = true;
        std::vector<float> bufL(512), bufR(512);
        for (int off = 0; off < n; off += 512) {
            int chunk = std::min(512, n - off);
            for (int i = 0; i < chunk; ++i) {
                int idx = off + i;
                double f = 20.0 * std::pow(10000.0 / 20.0, (double)idx / (double)(n - 1));
                phase += 2 * kPi * f / 48000.0;
                bufL[i] = (float)(0.5 * std::sin(phase)) + 0.1f * lcg.bipolar();
                bufR[i] = (float)(0.5 * std::sin(phase + 0.5)) + 0.1f * lcg.bipolar();
            }
            e.Process(bufL.data(), bufR.data(), chunk);
            for (int i = 0; i < chunk; ++i) {
                if (!std::isfinite(bufL[i]) || !std::isfinite(bufR[i])) finite = false;
                sumSq += (double)bufL[i] * bufL[i] + (double)bufR[i] * bufR[i];
                maxAbs = std::max(maxAbs, (double)std::fabs(bufL[i]));
                maxAbs = std::max(maxAbs, (double)std::fabs(bufR[i]));
            }
        }
        double rms = std::sqrt(sumSq / (2.0 * n));
        bool ok = finite && maxAbs <= 1.0;
        allOk = allOk && ok;
        char buf[256];
        std::snprintf(buf, sizeof(buf),
                      "mode=%s finite=%d maxAbs=%.6f RMS=%.6f frames=%llu",
                      names[m], (int)finite, maxAbs, rms,
                      (unsigned long long)e.Frames());
        Report("T3 factory preset", ok, buf);
    }
    return allOk;
}

} // namespace

int main(int argc, char** argv) {
    const char* firPath = argc > 1 ? argv[1] : nullptr;
    const char* refScript = argc > 2 ? argv[2] : "reference_fir.py";
    static const char* kCandidates[] = {
        "/Applications/XingyaoControlCenter.app/Contents/Resources/P916F.f32",
        "P916F.f32",
    };
    if (!firPath) {
        for (const char* c : kCandidates)
            if (FileExists(c)) { firPath = c; break; }
    }
    if (!firPath || !FileExists(firPath)) {
        std::printf("FAIL setup: FIR not found (pass path as argv[1])\n");
        return 1;
    }
    std::printf("FIR: %s\n", firPath);
    {
        xyaudio::Engine probe;
        if (!probe.Load(firPath)) {
            std::printf("FAIL setup: Engine::Load(%s) returned false\n", firPath);
            return 1;
        }
        if (probe.Load("/nonexistent/nope.f32")) {
            std::printf("FAIL setup: Load of missing file unexpectedly succeeded\n");
            return 1;
        }
        std::printf("Load validation: ok file accepted, missing file rejected\n");
    }
    // Factory sanity: spot-check merged values against the .nsx files.
    const auto& mus = xyaudio::factoryPreset[0];
    const auto& mov = xyaudio::factoryPreset[1];
    bool factoryOk = mus.bassOn && mus.bassGainDb == 6.0f && mus.voiceGainDb == 4.0f &&
                     mus.trebleGainDb == 4.0f && !mus.compOn && mus.firOn &&
                     mov.surroundOn && mov.widthOn && mov.reverbOn && mov.compOn &&
                     !mov.trebleOn && mov.trebleGainDb == 0.0f &&
                     mus.drcThrDb == -70.0f && !mus.drcOn && mus.limiterOn && mus.limiterThrDb == -1.0f &&
                     mus.bassFreqHz == 250.0f && mus.compFreqHz == 200.0f;
    Report("T0 factory spot-check", factoryOk,
           "Music bass6/voice4/treble4/compOff, Movie surround+width+reverb+comp on");

    TestT1();
    TestT2(firPath, refScript);
    TestT3(firPath);

    std::printf("SUMMARY: %s (%d failure%s)\n", g_failures == 0 ? "PASS" : "FAIL",
                g_failures, g_failures == 1 ? "" : "s");
    return g_failures == 0 ? 0 : 1;
}
