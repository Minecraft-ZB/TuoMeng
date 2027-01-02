#pragma once
#include <algorithm>
#include <array>
#include <cmath>
#include <memory>

#include "acoustic_processor.h"
#include "modules/audio_processing/utility/pffft_wrapper.h"

namespace tuomeng {
// The main echo canceller remains WebRTC AEC3. This independent, full-band
// partitioned adaptive filter estimates what AEC3 may have removed during
// overlapping speech. Its residual is only eligible after independent echo
// predictions explain most of the mic power. No raw bypass on a missed lock.
class ReferenceModel {
  using Block = AcousticProcessor::Block;
  static constexpr int hop = 480, size = 960, partitions = 12;
  using Frame = std::array<float, size>;
  std::array<float, 48000> ring{};
  std::array<Frame, partitions> history{}, filters{};
  Frame echo{}, error{}, update{}, power{};
  int head = 0, slot = 0, lead_ms = -1, trained = 0;
  int early = 0, gain_frames = 0, settling = 0;
  int independent_frames = 0;
  float gain_estimate = 1;
  unsigned adjustments = 0;
  webrtc::Pffft fft{size, webrtc::Pffft::FftType::kReal};
  std::unique_ptr<webrtc::Pffft::FloatBuffer> buffer = fft.CreateBuffer(),
                                              spectrum = fft.CreateBuffer();
  void Forward(Frame& f) {
    std::copy(f.begin(), f.end(), buffer->GetView().begin());
    fft.ForwardTransform(*buffer, spectrum.get(), true);
    std::copy_n(spectrum->GetView().begin(), size, f.begin());
  }
  void Inverse(Frame& f) {
    std::copy(f.begin(), f.end(), buffer->GetView().begin());
    fft.BackwardTransform(*buffer, spectrum.get(), true);
    std::copy_n(spectrum->GetView().begin(), size, f.begin());
    for (float& v : f) v /= size;
  }

 public:
  int lost = 0;
  float confidence = 0, smooth_input = 0, smooth_error = 0;
  bool ready() const { return trained > 34; }
  unsigned Adjustments() const { return adjustments; }
  bool Recalibrating() const { return settling != 0 || early != 0; }
  bool Independent() const { return independent_frames >= 5; }
  Block Estimate(const Block& input, const Block& render, int ms) {
    if (settling) --settling;
    for (float v : render) {
      ring[head] = v;
      head = (head + 1) % 48000;
    }
    // Keep the 120 ms echo tail inside the ring. A changed coarse delay
    // invalidates the old filter; silence alone never invalidates it.
    // A shorter delay is asymmetric: an echo arriving before the first
    // causal tap can never be predicted. Confirm the earlier timestamp
    // for 30 ms before moving the filter, ignoring a one-block wobble.
    const bool timed = ms > 0 && ms < 780;
    early = timed && lead_ms >= 0 && ms + 10 < lead_ms ? early + 1 : 0;
    if (timed && (lead_ms < 0 || std::abs(ms - lead_ms) > 22 || early >= 3)) {
      if (lead_ms >= 0 && ready()) ++adjustments;
      lead_ms = std::max(ms - 2, 0);
      trained = early = lost = gain_frames = independent_frames = 0;
      confidence = smooth_input = smooth_error = 0;
      for (auto& f : filters) f.fill(0);
      // Keep this render stream's recent power history to normalize the
      // first updates. A device change instead replaces the entire model.
    }
    if (lead_ms < 0) return input;
    slot = (slot + 1) % partitions;
    auto& current = history[slot];
    for (int j = 0; j < size; ++j)
      current[j] = ring[(head + 48000 - size - lead_ms * 48 + j) % 48000];
    Forward(current);
    echo.fill(0);
    power.fill(.002f);
    for (int i = 0; i < partitions; ++i) {
      const auto& signal = history[(slot + partitions - i) % partitions];
      auto& filter = filters[i];
      for (int j = 2; j < size; j += 2) {
        echo[j] += signal[j] * filter[j] - signal[j + 1] * filter[j + 1];
        echo[j + 1] += signal[j] * filter[j + 1] + signal[j + 1] * filter[j];
        power[j] += signal[j] * signal[j] + signal[j + 1] * signal[j + 1];
      }
    }
    Inverse(echo);
    Block clean{};
    float error_energy = 0, input_energy = 0, echo_energy = 0;
    error.fill(0);
    for (int j = 0; j < hop; ++j) {
      float estimate = echo[j + hop];
      float delta = input[j] - estimate;
      error_energy += delta * delta;
      input_energy += input[j] * input[j];
      echo_energy += estimate * estimate;
      error[j + hop] = delta;
      clean[j] = delta;
    }
    if (error_energy > input_energy * 1.4f) clean = input;
    // A real speaker-volume step changes echo gain without changing its
    // waveform. The double-talk freeze below used to keep that stale gain
    // for ~15 seconds. Refit only after four consecutive coherent blocks
    // with a stable regression slope. Independent speech and background
    // noise alone cannot satisfy the correlation test.
    const float cross = .5f * (input_energy + echo_energy - error_energy);
    const float slope = cross / (echo_energy + 1.e-8f);
    // Only override the freeze when the gain change alone explains its
    // trigger. Let ordinary adaptation handle smaller gain variations.
    const float gain_error = (slope - 1.f) * (slope - 1.f);
    if (trained > 120 && confidence > .9f &&
        echo_energy > .005f && input_energy > .005f &&
        cross > .94f * std::sqrt(input_energy * echo_energy) &&
        slope > .20f && slope < 5.f && gain_error > .20f) {
      // Outstanding overlap and filter-bank samples predate the correction.
      if (std::abs(slope - gain_estimate) > .12f * slope) gain_frames = 0;
      gain_estimate += (slope - gain_estimate) / static_cast<float>(++gain_frames);
      if (gain_frames >= 2) settling = 4;
      if (gain_frames >= 4) {
        for (auto& filter : filters)
          for (float& value : filter) value *= gain_estimate;
        for (int i = 0; i < hop; i++)
          clean[i] = input[i] - echo[i + hop] * gain_estimate;
        gain_frames = lost = independent_frames = 0;
        smooth_input = smooth_error = 0;
        ++adjustments;
        return clean;
      }
    } else {
      gain_frames = 0;
    }
    // A predicted echo with little correlation to the mic is evidence
    // of a path change, even before AEC3 posts its next delay estimate.
    if (echo_energy > .1f && echo_energy > .24f * input_energy &&
        input_energy + echo_energy - error_energy <
            std::sqrt(input_energy * echo_energy) * .5f) {
      if (++lost >= 3) confidence = 0;
    } else if (lost > 0)
      --lost;
    if (echo_energy > .0001f &&
        (input_energy > .0004f || error_energy > .0004f)) {
      smooth_input = .50f * smooth_input + input_energy;
      smooth_error = .50f * smooth_error + error_energy;
      const float quality = 1.f - smooth_error / (smooth_input + .0001f);
      const bool independent = confidence > .99f && echo_energy > .005f &&
          error_energy > .012f * echo_energy &&
          std::abs(cross - echo_energy) <
              .22f * std::sqrt(error_energy * echo_energy);
      independent_frames = independent ? std::min(8, independent_frames + 1)
                                       : std::max(0, independent_frames - 2);
      // Independent, sustained speech should not make the microphone
      // gradually disappear. A correlated residual still ages normally.
      confidence = std::max((independent ? .999995f : .99993f) * confidence,
                            quality);
    }
    // Do not learn the local speaker as part of the acoustic path.
    if (trained > 120 && confidence > .9f && error_energy > .2f * echo_energy)
      return clean;
    // Frequency-domain normalized LMS. The first half of each update
    // contains causal taps. Drop wraparound before updating the weights.
    Forward(error);
    if (input_energy > .002f) ++trained;
    float step =
        trained < 110
            ? .83f
            : std::clamp(echo_energy / (error_energy + .00001f) * .075f, .023f,
                         .43f);
    for (int j = 2; j < size; j += 2) {
      float lambda = step / (power[j] + 2.f * (error[j] * error[j] +
                                               error[j + 1] * error[j + 1]));
      error[j] *= lambda;
      error[j + 1] *= lambda;
    }
    for (int i = 0; i < partitions; i++) {
      const auto& signal = history[(slot + partitions - i) % partitions];
      auto& filter = filters[i];
      update.fill(0.f);
      for (int j = 2; j < size; j += 2) {
        update[j] = signal[j] * error[j] + signal[j + 1] * error[j + 1];
        update[j + 1] = signal[j] * error[j + 1] - signal[j + 1] * error[j];
      }
      Inverse(update);
      std::fill(update.begin() + hop, update.end(), 0.f);
      Forward(update);
      for (int k = 2; k < size; k++)
        filter[k] = .99996f * filter[k] + update[k];
    }
    return clean;
  }
};

// AEC3's residual suppressor can remove quiet local speech, especially
// consonants above 4 kHz. Use a 20 ms sine window with 50% overlap to mix
// back independently predicted local bins. Gains are continuous per bin,
// never a half-duplex decision for a whole frame.
class SpeechRecovery {
  using Block = AcousticProcessor::Block;
  // The pinned 48 kHz APM with both AEC and NS active introduces 718
  // samples before overlap-add. The native regression test measures it.
  static constexpr int size = 960, hop = size / 2, delay = 718;
  using Frame = std::array<float, size>;
  Frame linear{}, filtered{}, window{};
  alignas(32) std::array<float, delay> residual_delay{};
  std::array<float, hop> overlap{};
  int cursor = 0;
  Frame echo{};
  std::array<float, delay> echo_delay{};
  ReferenceModel model;
  webrtc::Pffft fft{size, webrtc::Pffft::FftType::kReal};
  std::unique_ptr<webrtc::Pffft::FloatBuffer> scratch = fft.CreateBuffer(),
                                              residual_bins =
                                                  fft.CreateBuffer(),
                                              apm_bins = fft.CreateBuffer(),
                                              echo_ptr = fft.CreateBuffer();

  static constexpr int lags = 70, bands = 100;
  using Magnitudes = std::array<float, hop>;
  std::array<Magnitudes, lags> spectra{};
  std::array<float, lags> strengths{}, weights{};
  Frame playback{};
  int winner = 0;
  int latest = 0;
  int age = 0;
  int stable = 0;
  float render_average = 0, strong_reference = 0;
  Magnitudes fallback{};
  float fallback_weight = 0;
  std::array<float, hop / 20> previous_bands{};
  float stationary = 0;
  // Ambient hiss can be much louder than a quiet playback reference.
  // In that case a novel spectrum alone isn't evidence of near speech.
  // Test spectral spread within each 1 kHz band and change between frames.
  // Only the extra speech restoration fades away after sustained evidence.
  // An onset restores it immediately; the APM path is always retained.
  float SpeechSupport(webrtc::Pffft::FloatBuffer& bins) {
    auto x = bins.GetView();
    float total = 0, variation = 0, spread = 0;
    for (int band = 0; band < static_cast<int>(previous_bands.size()); ++band) {
      float power = 0, squares = 0;
      for (int k = std::max(2, band * 20); k < (band + 1) * 20; ++k) {
        const float p = x[2 * k] * x[2 * k] +
                        x[2 * k + 1] * x[2 * k + 1];
        power += p;
        squares += p * p;
      }
      spread += power * power * power / (20.f * squares + .00001f);
      total += power;
      variation += std::abs(power - previous_bands[band]);
      previous_bands[band] = power;
    }
    if (total > .1f && spread > .30f * total && variation < .50f * total)
      stationary = std::min(1.f, stationary + .10f);
    else if (variation > .70f * total || spread < .18f * total)
      stationary = 0;
    else
      stationary = std::max(0.f, stationary - .08f);
    return std::min(1.f, (1.f - stationary) * 2.5f);
  }
  std::unique_ptr<webrtc::Pffft::FloatBuffer> render_fft = fft.CreateBuffer();
  // When clock drift or packet jitter prevents a sample-level delay lock,
  // compare spectral envelopes over the last 700 ms. Only use this path
  // after the same lag repeatedly wins by a clear margin. It cannot
  // replace AEC3 when no useful playback reference exists.
  void Envelope(const Block& ref, bool enabled) {
    latest = (latest + 1) % lags;
    if (age < 90) ++age;
    std::copy(playback.begin() + hop, playback.end(), playback.begin());
    std::copy(ref.begin(), ref.end(), playback.begin() + hop);
    Forward(playback, render_fft.get());
    auto far_bins = render_fft->GetView();
    auto residual = residual_bins->GetView();
    float mic_energy = .0001f, ref_energy = .0001f;
    Magnitudes magnitude{};
    for (int k = 2; k < hop; k++) {
      int p = k * 2;
      float ref_bin =
          far_bins[p] * far_bins[p] + far_bins[p + 1] * far_bins[p + 1];
      float mic_bin =
          residual[p] * residual[p] + residual[p + 1] * residual[p + 1];
      magnitude[k] = std::sqrt(mic_bin);
      spectra[latest][k] = std::sqrt(ref_bin);
      if (k < bands) {
        mic_energy += mic_bin;
        ref_energy += ref_bin;
      }
    }
    strengths[latest] = std::sqrt(ref_energy);
    if (!enabled) {
      fallback_weight = 0;
      stable = 0;
      weights.fill(0);
      return;
    }
    float best_score = 0, average = 0;
    int best = 0;
    for (int t = 0; t < lags; t++) {
      int j = (latest + lags - t) % lags;
      float v = 0;
      if (strengths[j] > .1f && mic_energy > .5f) {
        for (int k = 2; k < bands; k++) v += magnitude[k] * spectra[j][k];
        v /= std::sqrt(mic_energy) * strengths[j];
      }
      if (mic_energy > .2f) weights[t] = .98f * weights[t] + .02f * v;
      average += weights[t];
      if (weights[t] > best_score) {
        best = t;
        best_score = weights[t];
      }
    }
    average /= lags;
    if (best_score > average + .05f && best_score > .55f) {
      if (std::abs(winner - best) > 2)
        stable = 0;
      else if (stable < 10)
        ++stable;
      winner = best;
    }
    auto pos = (latest + lags - winner) % lags;
    fallback_weight = (age < 90 || stable < 10 || winner == 0 ||
                       strengths[pos] < .1f || best_score < .45f)
                          ? 0
                          : 1.f;
    if (fallback_weight > 0)
      for (int k = 2; k < hop; k++) {
        const float r0 = spectra[pos][k], r1 = spectra[(pos + 1) % lags][k],
                    r2 = spectra[(pos + lags - 1) % lags][k];
        const float echo_bin = .5f * r0 * r0 + .25f * (r1 * r1 + r2 * r2);
        const float local = magnitude[k] * magnitude[k];
        fallback[k] = 1.35f * std::clamp((local - 1.35f * echo_bin - .001f) /
                                             (local + .75f * echo_bin + .005f),
                                         0.f, 1.f);
      }
  }
  // When far playback is quiet, do not try to reconstruct the microphone
  // waveform from the linear model. A running spectral estimate instead
  // tests whether individual bands contain energy absent from the far end.
  void QuietReference(int lag_ms, webrtc::Pffft::FloatBuffer& bins,
                      float processed_power) {
    // Account for the three-band filter and ~4 ms AEC3 alignment headroom.
    auto residual = bins.GetView();
    const int center =
        (latest + lags - std::clamp((lag_ms + 23) / 10, 1, lags - 1)) % lags;
    int position = center;
    float best = 0;
    for (int shift = -3; shift <= 3; shift++) {
      const int candidate = (center + shift + lags) % lags;
      float score = 0;
      for (int k = 2; k < bands; k++)
        score += spectra[candidate][k] *
                 std::hypot(residual[2 * k], residual[2 * k + 1]);
      score *= (1.f - .03f * std::abs(shift)) / (.2f + strengths[candidate]);
      if (score > best) {
        best = score;
        position = candidate;
      }
    }
    if (best <= 0 || strengths[position] < .12f) return;
    float novelty = 0, total = 0;
    for (int k = 2; k < hop; k++) {
      const int p = 2 * k;
      const float power =
          residual[p] * residual[p] + residual[p + 1] * residual[p + 1];
      const float earlier = spectra[(position + lags - 1) % lags][k];
      const float later = spectra[(position + 1) % lags][k];
      const float echo_bin = spectra[position][k] * spectra[position][k] +
                             .45f * (earlier * earlier + later * later);
      const float mask = std::clamp(
          (power - .42f * echo_bin - .001f) / (power + .12f * echo_bin + .001f),
          0.f, 1.f);
      fallback[k] = mask;
      novelty += power * mask * mask;
      total += power;
    }
    // No recovered band is allowed unless there is both independent local
    // speech energy and support in AEC3's output. Ease the boost back for a
    // loud interrupter and let the existing peak limiter handle gain.
    const float support =
        std::min(1.f, 22.f * std::sqrt(processed_power / (total + .1f)));
    fallback_weight =
        std::clamp((novelty - .17f * total - .25f) / (.12f * total + .5f), 0.f,
                   1.f) *
        support;
    const float boost =
        1.30f + .66f * std::clamp((195.f - novelty) / 140.f, 0.f, 1.f);
    for (int k = 2; k < hop; k++) fallback[k] *= boost;
  }

  // Track short-lived changes in the acoustic path independently of the
  // coarse AEC delay. The filter can lose its lock for several syllables
  // after a Bluetooth playout buffer changes. Measure the *original*
  // microphone spectrum, not the already suppressed output.
  std::array<float, lags> matches{};
  Magnitudes leak{};
  int matched_ms = 0;
  float local_share = 0, voiced = 0;
  float tone = 0, independent_run = 0;
  float coherent = 0;
  float measured_gain = 1.f;
  float MatchPlayback() {
    matched_ms = 0;
    measured_gain = 1.f;
    local_share = voiced = 0;
    independent_run = std::max(0.f, independent_run - .09f);
    tone = std::max(0.f, tone - .08f);
    const auto clean = residual_bins->GetView();
    const auto echo_bins = echo_ptr->GetView();
    Magnitudes mic{};
    float power = .001f;
    for (int k = 2; k < hop; ++k) {
      const int p = 2 * k;
      const float x = clean[p] + echo_bins[p];
      const float y = clean[p + 1] + echo_bins[p + 1];
      mic[k] = std::sqrt(x * x + y * y);
      if (k < bands) power += mic[k] * mic[k];
    }
    const float norm = std::sqrt(power);
    int position = 0;
    float best = 0, average = 0, similarity = 0;
    // Compare the voice range (100 Hz to 5 kHz) across the existing
    // 700 ms render history. Blend recent and instantaneous similarity
    // so a single loud syllable cannot permanently move the delay.
    for (int lag = 1; lag < lags - 1; ++lag) {
      const int j = (latest + lags - lag) % lags;
      float score = 0;
      if (strengths[j] > .25f && norm > .45f) {
        for (int k = 2; k < bands; ++k) score += mic[k] * spectra[j][k];
        score /= norm * strengths[j];
      }
      matches[lag] += .25f * (score - matches[lag]);
      const float rank = .6f * matches[lag] + .4f * score;
      average += rank;
      if (rank > best) {
        position = j;
        best = rank;
        similarity = score;
      }
    }
    average /= lags - 2;
    // Subtract the analysis delay, using the same 10 ms grid as
    // QuietReference. This estimate never changes the WebRTC clock.
    if (best > .57f && best - average > .15f && similarity > .56f)
      matched_ms = std::max(1, (latest + lags - position) % lags * 10 - 20);
    const float confidence =
        std::clamp((best - .44f) / .19f, 0.f, 1.f) *
        std::clamp((best - average - .08f) / .12f, 0.f, 1.f) *
        std::clamp((similarity - .42f) / .22f, 0.f, 1.f);
    const float evidence =
        std::clamp((best - .62f) / .14f, 0.f, 1.f) *
        std::clamp((best - average - .17f) / .13f, 0.f, 1.f);
    coherent += (evidence > coherent ? .30f : .13f) * (evidence - coherent);
    if (confidence <= 0) return 0;
    // Estimate room gain from the shared component. Adjacent render
    // frames cover fractional delay, drift and early reflections.
    const float scale = std::min(4.f, similarity * norm / strengths[position]);
    // Only use high-confidence playback matches. A loud local speaker can
    // also raise the input/render ratio, without matching the waveform.
    const float certain = std::clamp((similarity - .76f) * 9.f, 0.f, 1.f) *
        std::clamp((best - .69f) * 10.f, 0.f, 1.f) * evidence;
    measured_gain = 1.f + certain * std::max(0.f, scale - 1.f);
    float novel = 0, peak = 0;
    for (int k = 1; k < hop; ++k) {
      const float here = spectra[position][k];
      const float before = spectra[(position + lags - 1) % lags][k];
      const float after = spectra[(position + 1) % lags][k];
      const float expected = scale * scale *
          (here * here + .34f * (before * before + after * after));
      const float captured = mic[k] * mic[k];
      leak[k] = std::clamp((3.f * expected - .55f * captured) /
                               (captured + .45f * expected + .0002f),
                           0.f, 1.f);
      if (k < bands) {
        const float extra = std::max(0.f, captured - 3.f * expected);
        novel += extra;
        if (k >= 3) peak = std::max(peak, extra);
      }
    }
    // Overlapping local speech can occupy the same bins. Release part
    // of the attenuation when independent components are clearly audible.
    local_share = std::clamp((novel / power - .06f) / .14f, 0.f, 1.f);
    if (peak > .04f * power + .30f && peak > .18f * novel)
      tone = std::min(1.f, tone + .245f);
    const float dominant = std::clamp((best - average - .22f) / .095f, 0.f, 1.f) *
                           std::clamp((best - .64f) / .16f, 0.f, 1.f);
    // A brief reflection can look novel in one frequency band. Only
    // sustained, concentrated energy without a dominant playback match
    // can actively recover speech the first stage has removed.
    independent_run = std::min(
        1.f, independent_run + .35f * local_share * (1.f - .9f * dominant));
    const float protect = std::clamp(2.f * independent_run, 0.f, 1.f);
    local_share *=
        1.f - std::clamp(2.0f * coherent - .93f, 0.f, .94f) * (1.f - protect);
    voiced =
        std::clamp((tone - .56f) * 4.f, 0.f, 1.f) * protect * (1.f - dominant);
    return confidence;
  }

  void Forward(Frame& frame, webrtc::Pffft::FloatBuffer* spectrum) {
    auto temp = scratch->GetView();
    for (int i = 0; i < size; i++) temp[i] = frame[i] * window[i];
    fft.ForwardTransform(*scratch, spectrum, true);
  }

 public:
  int EnvelopeDelay() const {
    return fallback_weight > 0 ? std::max(0, winner * 10 - 15) : -1;
  }
  unsigned Adjustments() const { return model.Adjustments(); }
  SpeechRecovery() {
    for (int i = 0; i < size; i++)
      window[i] = std::sin(3.141592653589793 * (i + .5) / size);
  }
  void Apply(const Block& capture, Block& output, const Block& render, int ms) {
    auto input = model.Estimate(capture, render, ms);
    if (ms <= 0 || strong_reference < .006f) input = capture;
    std::copy(echo.begin() + hop, echo.end(), echo.begin());
    std::copy(linear.begin() + hop, linear.end(), linear.begin());
    std::copy(filtered.begin() + hop, filtered.end(), filtered.begin());
    for (int i = 0; i < hop; i++) {
      echo[i + hop] = echo_delay[cursor];
      echo_delay[cursor] = capture[i] - input[i];
      linear[i + hop] = residual_delay[cursor];
      residual_delay[cursor] = input[i];
      cursor = (cursor + 1) % delay;
      filtered[i + hop] = output[i];
    }
    Forward(linear, residual_bins.get());
    Forward(filtered, apm_bins.get());
    Envelope(render, ms <= 0);
    auto residual = residual_bins->GetView();
    auto apm = apm_bins->GetView();
    auto predicted = echo_ptr->GetView();
    Forward(echo, echo_ptr.get());
    // 50 Hz per bin. Compare speech and consonant bands independently
    // against predicted echo and the noise floor of the analysis window.
    float mid_power = 0, mid_echo = 0, high_power = 0, high_echo = 0,
          apm_power = 0;
    for (int i = 4; i < 920; i++) apm_power += apm[i] * apm[i];
    for (int i = 6; i < 170; i++) {
      mid_power += residual[i] * residual[i];
      mid_echo += predicted[i] * predicted[i];
    }
    for (int i = 170; i < 920; i++) {
      high_power += residual[i] * residual[i];
      high_echo += predicted[i] * predicted[i];
    }
    const float consonant = std::clamp(
        (high_power - .20f * high_echo - 1.4f) / (.35f * high_echo + 1.6f), 0.f,
        1.f);
    const float speech = std::clamp(
        (mid_power - .11f * mid_echo - 1.f) / (.14f * mid_echo + 2.f), 0.f,
        1.f);

    float trust = std::clamp((model.confidence - .845f) * 10.f, 0.f, 1.f);
    const float local_voice =
        std::max(consonant, speech) *
        std::min(1.f, .12f + 150.f * std::sqrt(apm_power / (mid_power + 1.f))) *
        std::clamp((model.confidence - .55f) * 3.f, 0.f, 1.f);
    // A quiet participant may be well under 11% of a louder echo. Once
    // the independently learned filter has proven that accurate, compare
    // the residual against its measured uncertainty instead. This is
    // available only to the high-confidence, strongly driven model.
    const float floor =
        std::max(.012f, 3.f * (1.f - model.confidence)) * (mid_echo + high_echo);
    const float independent = !model.Independent() ? 0.f :
        std::clamp((model.confidence - .99f) * 180.f, 0.f, 1.f) *
        std::clamp((mid_power + high_power - floor - 2.f) / (floor + 3.f),
                   0.f, 1.f);
    trust *= std::max({consonant, local_voice, independent});
    float activity = std::clamp(
        10.f * (mid_power - .2f * mid_echo - 2.f) / (mid_echo + 3.f), 0.f, 1.f);
    if (ms <= 0 || model.Recalibrating() || mid_power < .01f ||
        mid_echo + high_echo < .06f)
      trust = 0;
    // On quiet reference signals, the extra full-band model can be dominated
    // by local room noise and mistake echo for near speech. Retain AEC3 only
    // until a sustained, sufficiently strong far signal has been observed.
    float render_power = 0;
    for (float v : render) render_power += v * v;
    render_average = .99f * render_average + .01f * render_power / hop;
    strong_reference = std::max(.995f * strong_reference, render_average);
    const float match = MatchPlayback();
    if (strong_reference < .006f) {
      trust = 0;
      fallback_weight = 0;
      if (ms > 0) {
        // Outside the normal +/- 30 ms search window the old estimate
        // can bring back a whole syllable from the speaker.
        const int restore_ms =
            matched_ms > 0 && std::abs(matched_ms - ms) >= 40 ? matched_ms : ms;
        QuietReference(restore_ms, *residual_bins, apm_power);
      }
      fallback_weight *= SpeechSupport(*residual_bins);
      if (voiced > 0 && ms > 0) {
        const float restore = std::min(1.f, 6.f * match) * voiced;
        if (restore > fallback_weight) {
          for (int k = 2; k < hop; ++k)
            fallback[k] = 1.74f * (1.f - leak[k]);
          fallback_weight = restore;
        }
      }
    } else {
      stationary = 0;
    }
    // Do not restore playback harmonics as an interrupter when a loud
    // acoustic copy of the speaker explains the microphone spectrum.
    const float speaker_only = match * (1.f - local_share) *
        std::clamp((measured_gain - 1.15f) * 2.f, 0.f, 1.f);
    const float retained =
        std::sqrt(apm_power / (mid_power + high_power + 1.f));
    residual[0] = apm[0] * (1.f - trust);
    residual[1] = apm[1] * (1.f - trust);
    for (int k = 1; k < hop; k++) {
      int p = k * 2;
      float residual_power =
          residual[p] * residual[p] + residual[p + 1] * residual[p + 1];
      float wet_power = apm[p] * apm[p] + apm[p + 1] * apm[p + 1];
      float ratio = std::sqrt(wet_power / (residual_power + .000002f));
      float echo_power =
          predicted[p] * predicted[p] + predicted[p + 1] * predicted[p + 1];
      float presence =
          std::clamp((residual_power - .005f * echo_power - .0004f) /
                         (residual_power + .005f * echo_power + .00042f),
                     0.f, 1.f);
      float mix = k >= 90
                      ? trust
                      : trust * std::max(std::max(independent, activity),
                                         std::min(1.f, .06f + 20.f * retained));
      float gain = std::max(std::min(1.f, ratio * 1.3f), presence);
      if (!model.ready()) gain = std::min(1.f, ratio);
      if (k < 80) gain *= 1.34f;
      if (k == 1) gain *= .86f;
      if (k >= 90) gain = std::max(gain, presence * consonant);
      if (fallback_weight > 0) {
        gain = fallback[k];
        mix = fallback_weight;
      }
      residual[p] = gain * residual[p] * mix + apm[p] * (1.f - mix);
      residual[p + 1] = gain * residual[p + 1] * mix + apm[p + 1] * (1.f - mix);
      if (match > 0 && trust < 1.f) {
        // Apply the guard after both mixing paths, including recovered
        // speech. Leave bins already recovered by a trusted independent
        // linear filter alone to avoid suppressing local speech twice.
        const float keep =
            1.f + match * (1.f - trust) * (.44f * local_share -
                           .97f * leak[k] * (1.f - .32f * local_share) -
                           .84f * (1.f - leak[k]) * (1.f - local_share));
        const float protected_gain =
            keep * (1.f - .94f * speaker_only * (.33f + .67f * leak[k]));
        residual[p] *= protected_gain;
        residual[p + 1] *= protected_gain;
      }
    }
    fft.BackwardTransform(*residual_bins, scratch.get(), true);
    auto temp = scratch->GetView();
    for (int i = 0; i < hop; i++) {
      output[i] = overlap[i] + temp[i] * window[i] / size;
      overlap[i] = temp[i + hop] * window[i + hop] / size;
    }
  }
};
}  // namespace tuomeng
