#pragma once

#include <array>
#include <memory>

namespace tuomeng {

// Processing owns exactly one near-end chain. Outside this interface samples
// are mono PCM16 in float storage. The playback reference is normalized.
class AcousticProcessor {
 public:
  static constexpr int kEcho = 1;
  static constexpr int kNoise = 2;
  static constexpr int kAutomatic = 4;
  static constexpr int kAll = kEcho | kNoise | kAutomatic;
  using Block = std::array<float, 480>;
  explicit AcousticProcessor(int flags);
  ~AcousticProcessor();
  AcousticProcessor(const AcousticProcessor&) = delete;
  AcousticProcessor& operator=(const AcousticProcessor&) = delete;

  int Applied() const;
  int Delay() const;
  unsigned Adjustments() const;
  double ProcessedPower() const;
  bool Restart();
  static bool EnhancedNoise();
  static bool LegacyEcho();
  static bool SetEnhancedNoiseSuppression(bool enabled);
  static bool SetLegacyEcho(bool enabled);
  bool Process(const Block& render, float* capture);

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

}  // namespace tuomeng
