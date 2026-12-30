#include "physical_interfaces.h"

#include <winsock2.h>
#include <ws2tcpip.h>
#include <iphlpapi.h>
#include <netioapi.h>

#include <algorithm>
#include <limits>
#include <memory>
#include <utility>

namespace {
bool HasGateway(const IP_ADAPTER_ADDRESSES& adapter) {
  for (auto* p = adapter.FirstGatewayAddress; p; p = p->Next) {
    const auto& address = p->Address;
    if (!address.lpSockaddr || address.lpSockaddr->sa_family != AF_INET ||
        address.iSockaddrLength < static_cast<int>(sizeof(sockaddr_in))) {
      continue;
    }
    const auto* gateway = reinterpret_cast<const sockaddr_in*>(address.lpSockaddr);
    if (gateway->sin_addr.s_addr != INADDR_ANY) return true;
  }
  return false;
}
}  // namespace

std::vector<int32_t> PhysicalIpv4Interfaces() {
  constexpr ULONG flags = GAA_FLAG_INCLUDE_GATEWAYS | GAA_FLAG_SKIP_ANYCAST |
                          GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_DNS_SERVER |
                          GAA_FLAG_SKIP_FRIENDLY_NAME;
  ULONG bytes = 15 * 1024;
  // Re-enumeration can race a hotplug. Bound retries and allocation size.
  for (int attempt = 0; attempt < 3 && bytes && bytes <= 4 * 1024 * 1024;
       ++attempt) {
    const auto storage = std::make_unique<BYTE[]>(bytes);
    auto* head = reinterpret_cast<IP_ADAPTER_ADDRESSES*>(storage.get());
    const ULONG result = GetAdaptersAddresses(AF_INET, flags, nullptr, head, &bytes);
    if (result == ERROR_BUFFER_OVERFLOW) continue;
    if (result != NO_ERROR) return {};
    std::vector<std::pair<ULONG, int32_t>> candidates;
    for (auto* adapter = head; adapter; adapter = adapter->Next) {
      if (adapter->OperStatus != IfOperStatusUp || !adapter->Ipv4Enabled ||
          !adapter->IfIndex ||
          adapter->IfIndex > static_cast<ULONG>(std::numeric_limits<int32_t>::max()) ||
          (adapter->IfType != IF_TYPE_ETHERNET_CSMACD &&
           adapter->IfType != IF_TYPE_IEEE80211) || !HasGateway(*adapter)) {
        continue;
      }
      MIB_IF_ROW2 row{};
      row.InterfaceLuid = adapter->Luid;
      if (GetIfEntry2(&row) != NO_ERROR || row.InterfaceIndex != adapter->IfIndex ||
          row.OperStatus != IfOperStatusUp ||
          !row.InterfaceAndOperStatusFlags.HardwareInterface) {
        continue;
      }
      candidates.emplace_back(adapter->Ipv4Metric, static_cast<int32_t>(adapter->IfIndex));
    }
    std::sort(candidates.begin(), candidates.end());
    std::vector<int32_t> indices;
    for (const auto& candidate : candidates) indices.push_back(candidate.second);
    return indices;
  }
  return {};
}
