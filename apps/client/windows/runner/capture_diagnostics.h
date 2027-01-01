#pragma once

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>

namespace tuomeng {

// These values also identify the last completed repair in Dart telemetry.
enum class CaptureRepair {
  none = 0, reference = 1, clock = 2, realigned = 3, processor = 4,
  reopened = 5, resumed = 6
};

// All energy values are sums of normalized squares over the same 10 ms
// block. No samples, device names, account IDs or track IDs are retained.
struct CapturePower {
  double input = 0, reference = 0, apm = 0, filtered = 0, output = 0;
};

struct CaptureReport {
  int active = 0, muted = 0, flags = 0, gain_percent = 100;
  int enhanced_noise = 0, legacy_echo = 0;
  int64_t session = 0, valid = 0, silent = 0, voiced = 0;
  int64_t references = 0, matches = 0, discontinuities = 0;
  int64_t recoveries = 0, reopens = 0;
  int recovery_reason = 0;
  int delay_ms = -1, age_ms = -1;
  int input_dbfs = -120, reference_dbfs = -120, apm_dbfs = -120,
      filtered_dbfs = -120, output_dbfs = -120;
  uint64_t last_frame = 0;

  void MeasureAge(uint64_t now) {
    if (last_frame)
      age_ms = static_cast<int>(std::min<uint64_t>(
          now >= last_frame ? now - last_frame : 0, INT32_MAX));
  }
};

class CaptureMeter {
 public:
  CaptureReport report;

  void Recovered(CaptureRepair reason) {
    if (reason == CaptureRepair::none) return;
    if (reason == CaptureRepair::reopened) ++report.reopens;
    ++report.recoveries;
    report.recovery_reason = static_cast<int>(reason);
  }

  void Muted(uint64_t now) {
    report.last_frame = now;
    ++report.silent;
    report.muted = 1;
    report.delay_ms = -1;
    report.input_dbfs = report.reference_dbfs = report.apm_dbfs =
        report.filtered_dbfs = report.output_dbfs = -120;
    cursor_ = count_ = 0;
  }

  void Observe(const CapturePower& power, uint64_t now, bool voiced,
               bool matched, int delay_ms) {
    report.last_frame = now;
    report.muted = 0;
    ++report.valid;
    if (voiced) ++report.voiced;
    if (power.reference > .00001) ++report.references;
    if (matched) ++report.matches;
    report.delay_ms = matched ? delay_ms : -1;
    history_[cursor_] = power;
    cursor_ = (cursor_ + 1) % kWindow;
    count_ = std::min(count_ + 1, kWindow);
    CapturePower total;
    for (int i = 0; i < count_; i++) {
      const auto& v = history_[i];
      total.input += v.input;
      total.reference += v.reference;
      total.apm += v.apm;
      total.filtered += v.filtered;
      total.output += v.output;
    }
    report.input_dbfs = Db(total.input);
    report.reference_dbfs = Db(total.reference);
    report.apm_dbfs = Db(total.apm);
    report.filtered_dbfs = Db(total.filtered);
    report.output_dbfs = Db(total.output);
  }

 private:
  static constexpr int kWindow = 20;
  std::array<CapturePower, kWindow> history_{};
  int cursor_ = 0, count_ = 0;
  int Db(double sum) const {
    if (sum <= 0 || !std::isfinite(sum)) return -120;
    return static_cast<int>(std::clamp(
        std::round(10. * std::log10(sum / (count_ * 480.))), -120., 24.));
  }
};

CaptureReport ReadCaptureDiagnostics();

}  // namespace tuomeng
