#include "engine.hpp"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <thread>

// Chain order (HAL-AudioServer-Design.md section 4):
//   MasterInputGain -> DeviceOptimizationFIR -> BassBoost shelf ->
//   VoiceBoost (low-shelf cut + presence peak) -> TrebleBoost high shelf ->
//   EQ (10 peaking biquads) -> StereoWidening (freq-split) ->
//   SpkVirtualSurround (crosstalk-cancellation approximation) ->
//   Reverb (Schroeder network approximation) ->
//   two-band compressor (Linkwitz-Riley 4th-order crossover) ->
//   Attenuator -> DRC -> Limiter -> MasterOutputGain
// Nahimic internals are closed; every guessed mapping is documented in
// README.md and at the block below.

namespace xyaudio {
namespace {

constexpr double kPi = 3.14159265358979323846;
constexpr float kSampleRate = 48000.0f;
constexpr float kEqCentersHz[10] = {31.0f, 62.0f, 125.0f, 250.0f, 500.0f,
                                    1000.0f, 2000.0f, 4000.0f, 8000.0f, 16000.0f};

float ClampF(float v, float lo, float hi) {
    if (!(v == v)) return lo; // NaN -> lo bound (defensive; UI should not send NaN)
    return std::min(std::max(v, lo), hi);
}

float DbToLin(float db) { return std::exp(db * 0.11512925464885765f); } // 10^(db/20)
float LevelDb(float env) { return 8.685889638065037f * std::log(std::max(env, 1e-12f)); }
float Ballistic(float env, float peak, float attackCoeff, float releaseCoeff) {
    if (peak > env) return attackCoeff * env + (1.0f - attackCoeff) * peak;
    return releaseCoeff * env + (1.0f - releaseCoeff) * peak;
}
float TimeCoeff(float seconds) { // one-pole coefficient for a time constant
    return (float)std::exp(-1.0 / (std::max(seconds, 1e-6f) * (double)kSampleRate));
}
bool CoeffEqual(const float a[5], const float b[5]) {
    return a[0] == b[0] && a[1] == b[1] && a[2] == b[2] && a[3] == b[3] && a[4] == b[4];
}
bool CoeffIdentity(const float c[5]) {
    return c[0] == 1.0f && c[1] == 0.0f && c[2] == 0.0f && c[3] == 0.0f && c[4] == 0.0f;
}
void SetIdentity(float c[5]) {
    c[0] = 1.0f; c[1] = c[2] = c[3] = c[4] = 0.0f;
}

// RBJ audio EQ cookbook. Shelf alpha uses the sin(w)/(2Q) variant
// (documented simplification; no shelf slope exists in the .nsx data).
void Peaking(float freq, float q, float db, float c[5]) {
    double w = 2.0 * kPi * freq / kSampleRate;
    double a = std::pow(10.0, db / 40.0);
    double alpha = std::sin(w) / (2.0 * q);
    double d = 1.0 + alpha / a;
    c[0] = (float)((1.0 + alpha * a) / d);
    c[1] = (float)(-2.0 * std::cos(w) / d);
    c[2] = (float)((1.0 - alpha * a) / d);
    c[3] = c[1]; // normalized a1 equals b1 for RBJ peaking
    c[4] = (float)((1.0 - alpha / a) / d);
}
void LowShelf(float freq, float q, float db, float c[5]) {
    double w = 2.0 * kPi * freq / kSampleRate;
    double a = std::pow(10.0, db / 40.0);
    double alpha = std::sin(w) / (2.0 * q);
    double cosw = std::cos(w), sq = std::sqrt(a);
    double b0 = a * ((a + 1) - (a - 1) * cosw + 2 * sq * alpha);
    double b1 = 2 * a * ((a - 1) - (a + 1) * cosw);
    double b2 = a * ((a + 1) - (a - 1) * cosw - 2 * sq * alpha);
    double a0 = (a + 1) + (a - 1) * cosw + 2 * sq * alpha;
    double a1 = -2 * ((a - 1) + (a + 1) * cosw);
    double a2 = (a + 1) + (a - 1) * cosw - 2 * sq * alpha;
    c[0] = (float)(b0 / a0); c[1] = (float)(b1 / a0); c[2] = (float)(b2 / a0);
    c[3] = (float)(a1 / a0); c[4] = (float)(a2 / a0);
}
void HighShelf(float freq, float q, float db, float c[5]) {
    double w = 2.0 * kPi * freq / kSampleRate;
    double a = std::pow(10.0, db / 40.0);
    double alpha = std::sin(w) / (2.0 * q);
    double cosw = std::cos(w), sq = std::sqrt(a);
    double b0 = a * ((a + 1) + (a - 1) * cosw + 2 * sq * alpha);
    double b1 = -2 * a * ((a - 1) + (a + 1) * cosw);
    double b2 = a * ((a + 1) + (a - 1) * cosw - 2 * sq * alpha);
    double a0 = (a + 1) - (a - 1) * cosw + 2 * sq * alpha;
    double a1 = 2 * ((a - 1) - (a + 1) * cosw);
    double a2 = (a + 1) - (a - 1) * cosw - 2 * sq * alpha;
    c[0] = (float)(b0 / a0); c[1] = (float)(b1 / a0); c[2] = (float)(b2 / a0);
    c[3] = (float)(a1 / a0); c[4] = (float)(a2 / a0);
}
// Linkwitz-Riley building block: one Butterworth 2nd-order section; LR4 is
// two cascaded sections (see ProcessChunk).
void ButterLow(float freq, float c[5]) {
    double w = 2.0 * kPi * freq / kSampleRate;
    double alpha = std::sin(w) / (2.0 * 0.7071067811865476);
    double cosw = std::cos(w), a0 = 1.0 + alpha;
    c[0] = (float)(((1.0 - cosw) / 2.0) / a0);
    c[1] = (float)((1.0 - cosw) / a0);
    c[2] = c[0];
    c[3] = (float)(-2.0 * cosw / a0);
    c[4] = (float)((1.0 - alpha) / a0);
}
void ButterHigh(float freq, float c[5]) {
    double w = 2.0 * kPi * freq / kSampleRate;
    double alpha = std::sin(w) / (2.0 * 0.7071067811865476);
    double cosw = std::cos(w), a0 = 1.0 + alpha;
    c[0] = (float)(((1.0 + cosw) / 2.0) / a0);
    c[1] = (float)(-(1.0 + cosw) / a0);
    c[2] = c[0];
    c[3] = (float)(-2.0 * cosw / a0);
    c[4] = (float)((1.0 - alpha) / a0);
}

} // namespace

// ---- Biquad with 20 ms coefficient ramp -----------------------------------
void Engine::Biquad::setTarget(const float t[5]) {
    std::memcpy(to, t, sizeof(to));
    if (CoeffEqual(coeff, t)) {
        ramping = false;
        active = !CoeffIdentity(t);
        return;
    }
    std::memcpy(from, coeff, sizeof(from));
    rampPos = 0;
    ramping = true;
    active = true;
}

float Engine::Biquad::run(float x) {
    if (!active) return x; // bit-exact pass-through
    if (ramping) {
        ++rampPos;
        if (rampPos >= kRampSamples) {
            std::memcpy(coeff, to, sizeof(coeff));
            ramping = false;
        } else {
            float t = (float)rampPos / (float)kRampSamples;
            for (int k = 0; k < 5; ++k) coeff[k] = from[k] + (to[k] - from[k]) * t;
        }
    }
    float y = coeff[0] * x + coeff[1] * x1 + coeff[2] * x2 - coeff[3] * y1 - coeff[4] * y2;
    x2 = x1; x1 = x; y2 = y1;
    y1 = (std::fabs(y) < 1e-25f || !std::isfinite(y)) ? 0.0f : y; // denormal flush, as XYDSP
    if (!ramping && CoeffIdentity(coeff)) active = false;
    return y1;
}

// ---- Linear ramp ----------------------------------------------------------
void Engine::Ramp::setTarget(float t) {
    from = cur; target = t; pos = 0;
    ramping = (cur != t);
}
float Engine::Ramp::next() {
    if (ramping) {
        ++pos;
        if (pos >= kRampSamples) { cur = target; ramping = false; }
        else cur = from + (target - from) * ((float)pos / (float)kRampSamples);
    }
    return cur;
}

// ---- Snapshot construction (control thread) -------------------------------
void Engine::MakeSnapshot(const Params& in, Snapshot& out, uint64_t version) {
    Params& p = out.params;
    p = in;
    p.masterInDb = ClampF(in.masterInDb, -12.0f, 12.0f);
    p.masterOutDb = ClampF(in.masterOutDb, -24.0f, 6.0f);
    p.bassGainDb = ClampF(in.bassGainDb, -12.0f, 15.0f);
    p.bassFreqHz = ClampF(in.bassFreqHz, 30.0f, 300.0f);
    p.bassQOct = ClampF(in.bassQOct, 0.3f, 3.0f);
    p.voiceGainDb = ClampF(in.voiceGainDb, -12.0f, 15.0f);
    p.voiceLowHz = ClampF(in.voiceLowHz, 200.0f, 2000.0f);
    p.voiceHighHz = ClampF(in.voiceHighHz, 1000.0f, 8000.0f);
    if (p.voiceHighHz <= p.voiceLowHz) p.voiceHighHz = std::min(p.voiceLowHz + 100.0f, 8000.0f);
    p.presenceDb = ClampF(in.presenceDb, -6.0f, 12.0f);
    p.trebleGainDb = ClampF(in.trebleGainDb, -12.0f, 15.0f);
    p.trebleFreqHz = ClampF(in.trebleFreqHz, 3000.0f, 12000.0f);
    for (auto& b : p.eqBands) b = ClampF(b, -12.0f, 12.0f);
    p.widthAmount = ClampF(in.widthAmount, 0.0f, 1.0f);
    p.widthLowHz = ClampF(in.widthLowHz, 20.0f, 1000.0f);
    p.widthHighHz = ClampF(in.widthHighHz, 1000.0f, 12000.0f);
    if (p.widthHighHz <= p.widthLowHz) p.widthHighHz = std::min(p.widthLowHz + 100.0f, 12000.0f);
    p.surroundAmount = ClampF(in.surroundAmount, 0.0f, 1.0f);
    p.reverbAmount = ClampF(in.reverbAmount, 0.0f, 1.0f);
    p.compLevel = ClampF(in.compLevel, 0.0f, 2.0f);
    p.compFreqHz = ClampF(in.compFreqHz, 50.0f, 500.0f);
    p.c1ThrDb = ClampF(in.c1ThrDb, -60.0f, 0.0f);
    p.c1RefDb = ClampF(in.c1RefDb, -30.0f, 0.0f);
    p.c1Rate = ClampF(in.c1Rate, 0.0f, 1.0f);
    p.c1ReleaseSec = ClampF(in.c1ReleaseSec, 0.01f, 1.0f);
    p.c2ThrDb = ClampF(in.c2ThrDb, -60.0f, 0.0f);
    p.c2RefDb = ClampF(in.c2RefDb, -30.0f, 0.0f);
    p.c2Rate = ClampF(in.c2Rate, 0.0f, 1.0f);
    p.c2ReleaseSec = ClampF(in.c2ReleaseSec, 0.01f, 1.0f);
    p.attThrDb = ClampF(in.attThrDb, -30.0f, 0.0f);
    p.drcThrDb = ClampF(in.drcThrDb, -80.0f, 0.0f);
    p.drcRate = ClampF(in.drcRate, 0.0f, 1.0f);
    p.drcOutDb = ClampF(in.drcOutDb, -12.0f, 12.0f);
    p.limiterThrDb = ClampF(in.limiterThrDb, -12.0f, 0.0f);

    out.masterInLin = DbToLin(p.masterInDb);
    out.masterOutLin = DbToLin(p.masterOutDb);
    out.widthAmount = p.widthOn ? p.widthAmount : 0.0f;
    out.surroundAmount = p.surroundOn ? p.surroundAmount : 0.0f;
    out.reverbAmount = p.reverbOn ? p.reverbAmount : 0.0f;
    out.compAmount = p.compOn ? p.compLevel * 0.5f : 0.0f;
    out.compRatio1 = 1.0f + p.c1Rate * 15.0f;
    out.compRatio2 = 1.0f + p.c2Rate * 15.0f;
    // ReferenceDB makeup concept (guessed): makeup base = clamp(-ref, 0, 12) dB,
    // scaled in Process by the ramped comp amount (compLevel/2).
    out.compMakeupBaseDb1 = ClampF(-p.c1RefDb, 0.0f, 12.0f);
    out.compMakeupBaseDb2 = ClampF(-p.c2RefDb, 0.0f, 12.0f);
    out.compAttackCoeff = TimeCoeff(0.005f); // attack ~5 ms (derived, no .nsx field)
    out.compReleaseCoeff1 = TimeCoeff(p.c1ReleaseSec);
    out.compReleaseCoeff2 = TimeCoeff(p.c2ReleaseSec);
    out.attThrLin = DbToLin(p.attThrDb);
    out.attReleaseCoeff = TimeCoeff(0.05f); // guessed 50 ms release
    out.drcRatio = 1.0f + p.drcRate * 15.0f; // same rate mapping as compressor (assumed)
    out.drcOutLin = p.drcOn ? DbToLin(p.drcOutDb) : 1.0f;
    out.drcAttackCoeff = TimeCoeff(0.005f); // guessed 5 ms
    out.drcReleaseCoeff = TimeCoeff(0.1f);  // guessed 100 ms
    out.limiterThrLin = DbToLin(p.limiterThrDb);
    out.limiterReleaseCoeff = TimeCoeff(0.05f); // guessed 50 ms release smoothing

    for (auto& c : out.coeff) SetIdentity(c);
    if (p.bassOn && p.bassGainDb != 0.0f)
        LowShelf(p.bassFreqHz, p.bassQOct, p.bassGainDb, out.coeff[kStageBass]);
    if (p.voiceOn) {
        // Low-shelf cut mirrored on voice gain (DeboostFactor in the device
        // file is 0 for E005; the mandated cut uses -voiceGainDb, guessed).
        float cutDb = -p.voiceGainDb;
        if (cutDb != 0.0f)
            LowShelf(p.voiceLowHz, 0.707f, cutDb, out.coeff[kStageVoiceLow]);
        // Presence peak gain = voiceGainDb + presenceDb (guessed combination;
        // PresenceGainFactor 0 in E005 maps to presenceDb 0, see gen_factory.py).
        float presDb = ClampF(p.voiceGainDb + p.presenceDb, -24.0f, 30.0f);
        if (presDb != 0.0f) {
            float center = std::sqrt(p.voiceLowHz * p.voiceHighHz);
            Peaking(center, 0.7f, presDb, out.coeff[kStagePresence]);
        }
    }
    if (p.trebleOn && p.trebleGainDb != 0.0f)
        HighShelf(p.trebleFreqHz, 0.707f, p.trebleGainDb, out.coeff[kStageTreble]);
    if (p.eqOn) {
        for (int i = 0; i < 10; ++i) {
            if (p.eqBands[i] != 0.0f)
                Peaking(kEqCentersHz[i], 1.0f, p.eqBands[i], out.coeff[kStageEq0 + i]);
        }
    }
    // Crossover coefficients are always computed from the frequency fields;
    // the stages only run while their feature is active/fading.
    ButterLow(p.widthLowHz, out.coeff[kStageWidthLP1]);
    ButterLow(p.widthLowHz, out.coeff[kStageWidthLP2]);
    ButterHigh(p.widthHighHz, out.coeff[kStageWidthHP1]);
    ButterHigh(p.widthHighHz, out.coeff[kStageWidthHP2]);
    ButterLow(p.compFreqHz, out.coeff[kStageCompLP1]);
    ButterLow(p.compFreqHz, out.coeff[kStageCompLP2]);
    ButterHigh(p.compFreqHz, out.coeff[kStageCompHP1]);
    ButterHigh(p.compFreqHz, out.coeff[kStageCompHP2]);

    out.passthrough = !p.firOn && !p.bassOn && !p.voiceOn && !p.trebleOn && !p.eqOn &&
                     !p.widthOn && !p.surroundOn && !p.reverbOn && !p.compOn && !p.attOn &&
                     !p.drcOn && !p.limiterOn && p.masterInDb == 0.0f && p.masterOutDb == 0.0f;
    out.version = version;
}

// ---- Lifecycle ------------------------------------------------------------
Engine::Engine() {
    current_.store(0, std::memory_order_relaxed);
    slotUsers_[0].store(0, std::memory_order_relaxed);
    slotUsers_[1].store(0, std::memory_order_relaxed);
    MakeSnapshot(Params{}, slots_[0], 0);
    MakeSnapshot(Params{}, slots_[1], 0);
    masterIn_.cur = masterIn_.from = masterIn_.target = 1.0f;
    masterOut_.cur = masterOut_.from = masterOut_.target = 1.0f;
    // width/surround/reverb/comp ramps start settled at 0 (member defaults).
}

bool Engine::Load(const char* firPath) {
    if (!firPath) return false;
    std::FILE* f = std::fopen(firPath, "rb");
    if (!f) return false;
    if (std::fseek(f, 0, SEEK_END) != 0) { std::fclose(f); return false; }
    long size = std::ftell(f);
    if (size != (long)sizeof(fir_)) { std::fclose(f); return false; }
    std::rewind(f);
    float tmp[2][kFirTaps];
    bool ok = std::fread(tmp, sizeof(float), 2 * kFirTaps, f) == (size_t)(2 * kFirTaps);
    std::fclose(f);
    if (!ok) return false;
    // Same validation as existing XYDSP: finite and |v| <= 2.
    for (int c = 0; c < 2; ++c)
        for (float v : tmp[c])
            if (!std::isfinite(v) || std::fabs(v) > 2.0f) return false;
    std::memcpy(fir_, tmp, sizeof(fir_));
    std::memset(firBuf_, 0, sizeof(firBuf_));
    firLoaded_ = true;
    return true;
}

void Engine::SetParams(const Params& p) {
    uint64_t v = versionCounter_.fetch_add(1, std::memory_order_relaxed) + 1;
    int target = 1 - current_.load(std::memory_order_acquire);
    while (slotUsers_[target].load(std::memory_order_acquire) > 0)
        std::this_thread::yield();
    MakeSnapshot(p, slots_[target], v);
    current_.store(target, std::memory_order_release);
}

void Engine::ApplySnapshotTargets(const Snapshot& s) {
    for (int ch = 0; ch < 2; ++ch)
        for (int st = 0; st < kNumStages; ++st)
            stage_[ch][st].setTarget(s.coeff[st]);
    masterIn_.setTarget(s.masterInLin);
    masterOut_.setTarget(s.masterOutLin);
    widthAmt_.setTarget(s.widthAmount);
    surroundAmt_.setTarget(s.surroundAmount);
    reverbAmt_.setTarget(s.reverbAmount);
    compAmt_.setTarget(s.compAmount);
    lastSeenVersion_ = s.version;
}

bool Engine::IsSettledPassthrough(const Snapshot& s) const {
    if (!s.passthrough) return false;
    if (!masterIn_.settled() || !masterOut_.settled()) return false;
    if (masterIn_.cur != 1.0f || masterOut_.cur != 1.0f) return false;
    if (widthAmt_.cur != 0.0f || widthAmt_.ramping) return false;
    if (surroundAmt_.cur != 0.0f || surroundAmt_.ramping) return false;
    if (reverbAmt_.cur != 0.0f || reverbAmt_.ramping) return false;
    if (compAmt_.cur != 0.0f || compAmt_.ramping) return false;
    if (attGain_ != 1.0f || limiterGain_ != 1.0f) return false;
    for (int ch = 0; ch < 2; ++ch)
        for (int st = 0; st < kNumStages; ++st)
            if (stage_[ch][st].active) return false;
    return true;
}

// ---- Schroeder-style reverb (approximation, guessed tuning) ---------------
float Engine::ReverbRun(float x, int ch) {
    static constexpr float kFeedback = 0.84f;
    static constexpr float kDamp = 0.2f;
    static constexpr float kAllpassGain = 0.5f;
    float sum = 0.0f;
    float in = x * 0.5f;
    for (int c = 0; c < kNumCombs; ++c) {
        int d = kCombDelay[ch][c];
        float* buf = combBuf_[ch][c];
        int pos = combPos_[ch][c];
        if (pos < 0 || pos >= d) pos = 0; // defensive; pos is only advanced below
        float delayed = buf[pos];
        if (std::fabs(delayed) < 1e-20f) delayed = 0.0f;
        float& st = combState_[ch][c];
        st = delayed * (1.0f - kDamp) + st * kDamp;
        buf[pos] = in + st * kFeedback;
        combPos_[ch][c] = (pos + 1 >= d) ? 0 : pos + 1;
        sum += delayed;
    }
    float y = sum * 0.25f;
    for (int a = 0; a < 2; ++a) {
        int d = kAllpassDelay[a];
        float* buf = allpassBuf_[ch][a];
        int pos = allpassPos_[ch][a];
        if (pos < 0 || pos >= d) pos = 0; // defensive; pos is only advanced below
        float delayed = buf[pos];
        if (std::fabs(delayed) < 1e-20f) delayed = 0.0f;
        float out = -y + delayed;
        buf[pos] = y + delayed * kAllpassGain;
        allpassPos_[ch][a] = (pos + 1 >= d) ? 0 : pos + 1;
        y = out;
    }
    return y;
}

// ---- Processing -----------------------------------------------------------
void Engine::Process(float* l, float* r, int n) {
    if (!l || !r || n <= 0) return;
    int idx;
    const Snapshot* snap;
    // Acquire a stable snapshot slot for the whole call (see SetParams).
    while (true) {
        idx = current_.load(std::memory_order_acquire);
        slotUsers_[idx].fetch_add(1, std::memory_order_acq_rel);
        if (current_.load(std::memory_order_acquire) == idx) break;
        slotUsers_[idx].fetch_sub(1, std::memory_order_acq_rel);
    }
    snap = &slots_[idx];
    if (snap->version != lastSeenVersion_) ApplySnapshotTargets(*snap);

    if (!IsSettledPassthrough(*snap)) {
        for (int off = 0; off < n;) {
            int chunk = std::min(kMaxBlock, n - off);
            ProcessChunk(l + off, r + off, chunk, *snap);
            off += chunk;
        }
    }
    // Passthrough fast path: buffers are in-place, so doing nothing is the
    // bit-exact identity.
    frames_.fetch_add((uint64_t)n, std::memory_order_relaxed);
    slotUsers_[idx].fetch_sub(1, std::memory_order_acq_rel);
}

void Engine::ProcessChunk(float* l, float* r, int n, const Snapshot& snap) {
    const Params& p = snap.params;

    // MasterInputGain (ramped) + sanitize, into work buffers.
    for (int i = 0; i < n; ++i) {
        float g = masterIn_.next();
        float a = l[i] * g, b = r[i] * g;
        workL_[i] = std::isfinite(a) ? a : 0.0f;
        workR_[i] = std::isfinite(b) ? b : 0.0f;
    }

    // DeviceOptimizationFIR: direct causal convolution, double accumulator.
    // h[0] multiplies the current sample (matches XYDSP vDSP_conv layout).
    if (p.firOn && firLoaded_) {
        float* work[2] = {workL_, workR_};
        for (int c = 0; c < 2; ++c) {
            std::memcpy(&firBuf_[c][kFirTaps - 1], work[c], (size_t)n * sizeof(float));
            for (int i = 0; i < n; ++i) {
                const float* buf = &firBuf_[c][kFirTaps - 1 + i];
                double acc = 0.0;
                for (int j = 0; j < kFirTaps; ++j)
                    acc += (double)fir_[c][j] * (double)buf[-j];
                work[c][i] = (float)acc;
            }
            std::memmove(&firBuf_[c][0], &firBuf_[c][n],
                         (size_t)(kFirTaps - 1) * sizeof(float));
        }
    }

    for (int i = 0; i < n; ++i) {
        float sl = workL_[i], sr = workR_[i];

        // BassBoost -> VoiceBoost -> TrebleBoost -> EQ (stages 0..13).
        // Inactive stages return the sample untouched (bit-exact).
        for (int st = 0; st <= kStageEq0 + 9; ++st) sl = stage_[0][st].run(sl);
        for (int st = 0; st <= kStageEq0 + 9; ++st) sr = stage_[1][st].run(sr);

        // StereoWidening: low band (below widthLowHz) mono-ized by amount,
        // presence/mid band widened by (1+amount), high band unchanged.
        // Bands: low = LR(LP@low), high = LR(HP@high), mid = dry-low-high
        // (exact reconstruction at amount 0). Amount is ramped.
        float widthAmt = widthAmt_.next();
        if (p.widthOn || widthAmt > 0.0f || widthAmt_.ramping) {
            auto band = [&](float x, int ch, float& low, float& high) {
                low = stage_[ch][kStageWidthLP2].run(stage_[ch][kStageWidthLP1].run(x));
                high = stage_[ch][kStageWidthHP2].run(stage_[ch][kStageWidthHP1].run(x));
            };
            float lowL, highL, lowR, highR;
            band(sl, 0, lowL, highL);
            band(sr, 1, lowR, highR);
            float midL = sl - lowL - highL;
            float midR = sr - lowR - highR;
            float lowSideF = 1.0f - widthAmt;
            float midSideF = 1.0f + widthAmt;
            float m = (lowL + lowR) * 0.5f, s = (lowL - lowR) * 0.5f;
            lowL = m + s * lowSideF; lowR = m - s * lowSideF;
            m = (midL + midR) * 0.5f; s = (midL - midR) * 0.5f;
            midL = m + s * midSideF; midR = m - s * midSideF;
            sl = lowL + midL + highL;
            sr = lowR + midR + highR;
        }

        // SpkVirtualSurround approximation: subtract a delayed, attenuated
        // copy of the opposite channel (crosstalk-cancellation style).
        // Delay lines are fed every sample so enabling is primed; the
        // audible effect is gated by the ramped amount.
        float surrAmt = surroundAmt_.next();
        {
            int ri = ((surroundWrite_ - kSurroundDelay) % kSurroundRing + kSurroundRing) % kSurroundRing;
            float delayedL = surroundHist_[0][ri];
            float delayedR = surroundHist_[1][ri];
            surroundHist_[0][surroundWrite_] = sl;
            surroundHist_[1][surroundWrite_] = sr;
            surroundWrite_ = (surroundWrite_ + 1) & (kSurroundRing - 1);
            if (surrAmt > 0.0f) {
                float g = 0.6f * surrAmt; // guessed crosstalk gain
                float nl = sl - g * delayedR;
                float nr = sr - g * delayedL;
                sl = nl; sr = nr;
            }
        }

        // Reverb: dry + wet*amount*0.5 (wet scaling is a guessed constant;
        // feedback network itself is unit-ish). Bypassed at amount 0.
        float revAmt = reverbAmt_.next();
        if (revAmt > 0.0f || reverbAmt_.ramping) {
            float wetG = revAmt * 0.5f;
            sl += ReverbRun(sl, 0) * wetG;
            sr += ReverbRun(sr, 1) * wetG;
        }

        // Two-band compressor, LR4 crossover at compFreqHz.
        float compAmt = compAmt_.next();
        if (p.compOn || compAmt > 0.0f || compAmt_.ramping) {
            float dryL = sl, dryR = sr;
            float lowL = stage_[0][kStageCompLP2].run(stage_[0][kStageCompLP1].run(sl));
            float highL = stage_[0][kStageCompHP2].run(stage_[0][kStageCompHP1].run(sl));
            float lowR = stage_[1][kStageCompLP2].run(stage_[1][kStageCompLP1].run(sr));
            float highR = stage_[1][kStageCompHP2].run(stage_[1][kStageCompHP1].run(sr));

            float peak1 = std::max(std::fabs(lowL), std::fabs(lowR));
            float peak2 = std::max(std::fabs(highL), std::fabs(highR));
            compEnv_[0] = Ballistic(compEnv_[0], peak1, snap.compAttackCoeff, snap.compReleaseCoeff1);
            compEnv_[1] = Ballistic(compEnv_[1], peak2, snap.compAttackCoeff, snap.compReleaseCoeff2);

            float lvl1 = LevelDb(compEnv_[0]), lvl2 = LevelDb(compEnv_[1]);
            float gr1 = (lvl1 > p.c1ThrDb) ? -(lvl1 - p.c1ThrDb) * (1.0f - 1.0f / snap.compRatio1) : 0.0f;
            float gr2 = (lvl2 > p.c2ThrDb) ? -(lvl2 - p.c2ThrDb) * (1.0f - 1.0f / snap.compRatio2) : 0.0f;
            float g1 = DbToLin(compAmt * (snap.compMakeupBaseDb1 + gr1));
            float g2 = DbToLin(compAmt * (snap.compMakeupBaseDb2 + gr2));
            float wetL = lowL * g1 + highL * g2;
            float wetR = lowR * g1 + highR * g2;
            // Toggle crossfade reaches pure wet once compAmt >= 0.5
            // (compLevel >= 1); steady-state amount is carried by the
            // GR/makeup dB scaling above.
            float blend = std::min(1.0f, compAmt * 2.0f);
            sl = dryL * (1.0f - blend) + wetL * blend;
            sr = dryR * (1.0f - blend) + wetR * blend;
        }

        // Attenuator: envelope above threshold proportionally reduces gain
        // (fast attack, 50 ms release smoothing). Linked stereo.
        {
            float peak = std::max(std::fabs(sl), std::fabs(sr));
            attEnv_ = (peak > attEnv_) ? peak : attEnv_ * snap.attReleaseCoeff;
            float target = 1.0f;
            if (p.attOn && attEnv_ > snap.attThrLin && attEnv_ > 0.0f)
                target = snap.attThrLin / attEnv_;
            if (target < attGain_) attGain_ = target;
            else attGain_ += (1.0f - snap.attReleaseCoeff) * (target - attGain_);
            if (attGain_ != 1.0f) { sl *= attGain_; sr *= attGain_; }
        }

        // DRC: broadband downward compressor + fixed output gain (when on).
        if (p.drcOn) {
            float peak = std::max(std::fabs(sl), std::fabs(sr));
            drcEnv_ = Ballistic(drcEnv_, peak, snap.drcAttackCoeff, snap.drcReleaseCoeff);
            float lvl = LevelDb(drcEnv_);
            float gr = (lvl > p.drcThrDb) ? -(lvl - p.drcThrDb) * (1.0f - 1.0f / snap.drcRatio) : 0.0f;
            float g = DbToLin(gr) * snap.drcOutLin;
            sl *= g; sr *= g;
        } else {
            drcEnv_ *= snap.drcReleaseCoeff;
        }

        // Limiter: lookahead-free peak. Gain for the current sample is
        // computed from the current sample, so attack caps this sample;
        // release is one-pole smoothed (50 ms, guessed).
        {
            float peak = std::max(std::fabs(sl), std::fabs(sr));
            float target = 1.0f;
            if (p.limiterOn && peak > snap.limiterThrLin && peak > 0.0f)
                target = snap.limiterThrLin / peak;
            if (target < limiterGain_) limiterGain_ = target;
            else limiterGain_ += (1.0f - snap.limiterReleaseCoeff) * (target - limiterGain_);
            if (limiterGain_ != 1.0f) { sl *= limiterGain_; sr *= limiterGain_; }
        }

        // MasterOutputGain (ramped; sits after the limiter by design).
        float og = masterOut_.next();
        workL_[i] = sl * og;
        workR_[i] = sr * og;
    }

    std::memcpy(l, workL_, (size_t)n * sizeof(float));
    std::memcpy(r, workR_, (size_t)n * sizeof(float));
}

} // namespace xyaudio
