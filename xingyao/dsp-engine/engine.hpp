#pragma once

#include "params.hpp"

#include <atomic>
#include <cstdint>

namespace xyaudio {

// Nahimic-style DSP engine, 48 kHz stereo, planar in-place buffers.
//
// Threading contract:
//  - Process(): single real-time thread only. No allocation, no locks; it
//    reads an atomically-swapped parameter/coefficient snapshot (double
//    buffer with a reader-count handshake in SetParams).
//  - SetParams(): control thread only (never from the Process thread).
//    Coefficient computation happens here. It may briefly wait for an
//    in-flight Process block holding the slot it wants to reuse.
//  - Load(): control thread, must not run concurrently with Process().
//
// Process(l, r, n): l/r are separate (planar) in-place sample buffers,
// n <= 4096 per call assumed by the caller contract; larger n is handled
// by internal chunking. Non-finite input samples are replaced with 0 in
// the processing path (as in the existing XYDSP engine); a snapshot that
// is a pure passthrough takes a no-op fast path and preserves bits exactly
// for finite (and non-finite) input.
class Engine {
public:
    Engine();
    Engine(const Engine&) = delete;
    Engine& operator=(const Engine&) = delete;

    // FIR file: float32[2][2048], channel 0 = left, channel 1 = right.
    // h[0] multiplies the current sample (causal, matches the existing
    // XYDSP vDSP_conv layout). Validates exact size and finite/|v| <= 2,
    // reusing the existing XYDSP checks. On failure the previous FIR (if
    // any) and convolution history are left untouched. On success the
    // convolution history is cleared.
    bool Load(const char* firPath);

    // Stores a clamped snapshot with precomputed coefficients and swaps it
    // in atomically. Gain/coefficient changes are ramped over 20 ms inside
    // Process to avoid zipper noise.
    void SetParams(const Params& p);

    void Process(float* l, float* r, int n);

    uint64_t Frames() const { return frames_.load(std::memory_order_relaxed); }

private:
    static constexpr int kFirTaps = 2048;
    static constexpr int kMaxBlock = 4096;
    static constexpr int kRampSamples = 960; // 20 ms at 48 kHz

    enum Stage {
        kStageBass = 0,
        kStageVoiceLow = 1,
        kStagePresence = 2,
        kStageTreble = 3,
        kStageEq0 = 4, // 4..13
        kStageWidthLP1 = 14,
        kStageWidthLP2 = 15,
        kStageWidthHP1 = 16,
        kStageWidthHP2 = 17,
        kStageCompLP1 = 18,
        kStageCompLP2 = 19,
        kStageCompHP1 = 20,
        kStageCompHP2 = 21,
        kNumStages = 22
    };

    struct Biquad {
        // Normalized coefficients {b0, b1, b2, a1, a2} (a0 = 1):
        //   y = b0*x + b1*x1 + b2*x2 - a1*y1 - a2*y2
        float coeff[5] = {1.0f, 0.0f, 0.0f, 0.0f, 0.0f};
        float from[5] = {1.0f, 0.0f, 0.0f, 0.0f, 0.0f};
        float to[5] = {1.0f, 0.0f, 0.0f, 0.0f, 0.0f};
        float x1 = 0.0f, x2 = 0.0f, y1 = 0.0f, y2 = 0.0f;
        int rampPos = 0;
        bool active = false;  // false => run() is a bit-exact pass-through
        bool ramping = false;
        void setTarget(const float t[5]);
        float run(float x);
    };

    struct Ramp {
        float cur = 0.0f, from = 0.0f, target = 0.0f;
        int pos = 0;
        bool ramping = false;
        void setTarget(float t);
        float next();
        bool settled() const { return !ramping && cur == target; }
    };

    struct Snapshot {
        Params params;
        float coeff[kNumStages][5] = {}; // precomputed RBJ coefficients
        float masterInLin = 1.0f;
        float masterOutLin = 1.0f;
        float widthAmount = 0.0f;    // effective target (0 when off)
        float surroundAmount = 0.0f; // effective target (0 when off)
        float reverbAmount = 0.0f;   // effective target (0 when off)
        float compAmount = 0.0f;     // effective target: compOn ? compLevel/2 : 0
        float compRatio1 = 1.0f, compRatio2 = 1.0f;
        float compMakeupBaseDb1 = 0.0f, compMakeupBaseDb2 = 0.0f; // clamp(-ref,0,12), unscaled
        float compAttackCoeff = 0.0f, compReleaseCoeff1 = 0.0f, compReleaseCoeff2 = 0.0f;
        float attThrLin = 1.0f;
        float attReleaseCoeff = 0.0f;
        float drcRatio = 1.0f;
        float drcOutLin = 1.0f; // includes drcOn gating
        float drcAttackCoeff = 0.0f, drcReleaseCoeff = 0.0f;
        float limiterThrLin = 1.0f;
        float limiterReleaseCoeff = 0.0f;
        bool passthrough = true;
        uint64_t version = 0;
    };

    static void MakeSnapshot(const Params& in, Snapshot& out, uint64_t version);

    void ApplySnapshotTargets(const Snapshot& s);
    bool IsSettledPassthrough(const Snapshot& s) const;
    void ProcessChunk(float* l, float* r, int n, const Snapshot& snap);
    float ReverbRun(float x, int ch);

    Snapshot slots_[2];
    std::atomic<int> current_;
    std::atomic<uint64_t> versionCounter_{0};
    std::atomic<uint64_t> frames_{0};
    std::atomic<int> slotUsers_[2];
    uint64_t lastSeenVersion_ = 0; // Process thread only

    float fir_[2][kFirTaps] = {};
    bool firLoaded_ = false;
    float firBuf_[2][kFirTaps - 1 + kMaxBlock] = {};
    float workL_[kMaxBlock] = {};
    float workR_[kMaxBlock] = {};

    Biquad stage_[2][kNumStages];

    Ramp masterIn_, masterOut_, widthAmt_, surroundAmt_, reverbAmt_, compAmt_;

    float compEnv_[2] = {0.0f, 0.0f};
    float attEnv_ = 0.0f, attGain_ = 1.0f;
    float drcEnv_ = 0.0f;
    float limiterGain_ = 1.0f;

    // Virtual-surround delay lines (always fed, see engine.cpp).
    static constexpr int kSurroundDelay = 24; // 0.5 ms at 48 kHz (guess)
    static constexpr int kSurroundRing = 128;
    float surroundHist_[2][kSurroundRing] = {};
    int surroundWrite_ = 0;

    // Schroeder/Freeverb-style reverb state.
    static constexpr int kNumCombs = 4;
    static constexpr int kCombMax = 2048;
    static constexpr int kAllpassMax = 1024; // must exceed max kAllpassDelay (556)
    static constexpr int kCombDelay[2][kNumCombs] = {
        {1687, 1617, 1491, 1422}, {1693, 1597, 1543, 1439}};
    static constexpr int kAllpassDelay[2] = {225, 556};
    float combBuf_[2][kNumCombs][kCombMax] = {};
    float combState_[2][kNumCombs] = {};
    int combPos_[2][kNumCombs] = {};
    float allpassBuf_[2][2][kAllpassMax] = {};
    int allpassPos_[2][2] = {};
};

} // namespace xyaudio
