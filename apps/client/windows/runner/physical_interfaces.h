#ifndef RUNNER_PHYSICAL_INTERFACES_H_
#define RUNNER_PHYSICAL_INTERFACES_H_

#include <cstdint>
#include <vector>

// Local interface indices only. Never changes routes or contacts a gateway.
std::vector<int32_t> PhysicalIpv4Interfaces();

#endif  // RUNNER_PHYSICAL_INTERFACES_H_
