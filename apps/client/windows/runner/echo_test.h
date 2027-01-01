#ifndef RUNNER_ECHO_TEST_H_
#define RUNNER_ECHO_TEST_H_

#include <string>

namespace tuomeng::selftest {
struct Info {
  const char* state;
  int elapsed;
  int reduction;
  int matched_ms;
  int delay_ms;
  bool weak_reference;
  bool quiet;
  bool clipped;
  bool bluetooth;
  bool mic_only;
  int level;
};

bool Start(const std::string& input, const std::string& output,
           const std::string& mode, int flags = 7, int gain = 100);
bool Play(bool filtered);
bool Stop(bool shutdown = false);
Info Read();
}  // namespace tuomeng::selftest
#endif  // RUNNER_ECHO_TEST_H_
