#pragma once

// Parameter snapshot for xyaudio::Engine. Ranges in comments are the contract:
// Engine::SetParams clamps every field into its range (see README.md).
// Default-constructed Params is a bit-exact passthrough (all blocks off,
// gains 0 dB), matching the HAL design's "passthrough first" rule.
namespace xyaudio {

struct Params {
    float masterInDb = 0.0f;    // -12..12
    float masterOutDb = 0.0f;   // -24..6

    bool bassOn = false;
    float bassGainDb = 0.0f;    // -12..15
    float bassFreqHz = 250.0f;  // 30..300 (E005 device layer default)
    float bassQOct = 0.707f;    // 0.3..3   (E005 device layer default)

    bool voiceOn = false;
    float voiceGainDb = 0.0f;   // -12..15
    float voiceLowHz = 500.0f;  // 200..2000 (E005 device layer)
    float voiceHighHz = 4000.0f;// 1000..8000 (E005 device layer)
    float presenceDb = 0.0f;    // -6..12 (added to voiceGainDb for presence peak)

    bool trebleOn = false;
    float trebleGainDb = 0.0f;  // -12..15
    float trebleFreqHz = 8000.0f; // 3000..12000 (no .nsx source; guessed default)

    bool eqOn = false;
    float eqBands[10] = {};     // -12..12 each; centers 31,62,125,250,500,1000,2000,4000,8000,16000 Hz

    bool widthOn = false;
    float widthAmount = 0.5f;   // 0..1
    float widthLowHz = 200.0f;  // 20..1000 (no .nsx source for E005; guessed default)
    float widthHighHz = 4000.0f;// 1000..12000 (no .nsx source for E005; guessed default)

    bool surroundOn = false;
    float surroundAmount = 0.5f; // 0..1

    bool reverbOn = false;
    float reverbAmount = 0.0f;  // 0..1

    bool compOn = false;
    float compLevel = 1.0f;     // 0..2 (engine amount = compLevel/2, 0..1)
    float compFreqHz = 200.0f;  // 50..500
    float c1ThrDb = -36.0f;     // -60..0
    float c1RefDb = -12.0f;     // -30..0
    float c1Rate = 0.5f;        // 0..1 -> ratio 1+rate*15
    float c1ReleaseSec = 0.15f; // 0.01..1
    float c2ThrDb = -36.0f;     // -60..0
    float c2RefDb = -12.0f;     // -30..0
    float c2Rate = 0.5f;        // 0..1 -> ratio 1+rate*15
    float c2ReleaseSec = 0.05f; // 0.01..1

    bool attOn = false;
    float attThrDb = -18.0f;    // -30..0 (no .nsx source collapsed to one value; see factory header)

    bool drcOn = false;
    float drcThrDb = -24.0f;    // -80..0 (factory device DRCThresholdDB=-70)
    float drcRate = 0.5f;       // 0..1 -> ratio 1+rate*15 (assumed, see README)
    float drcOutDb = 0.0f;      // -12..12

    bool limiterOn = false;
    float limiterThrDb = -1.0f; // -12..0 (no .nsx threshold; guessed default)

    bool firOn = false;
};

} // namespace xyaudio
