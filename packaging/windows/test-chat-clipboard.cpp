#include "../../apps/client/windows/runner/chat_clipboard_data.h"

#include <array>
#include <cassert>
#include <cstdio>
#include <vector>

#ifdef _WIN32
// Standalone native test, built without the Flutter application. These tests
// never invoke the clipboard APIs. All pixels and file data are synthetic.
#include "../../apps/client/windows/runner/chat_clipboard.cpp"
#endif

namespace {
using namespace tuomeng::paste;
using Buffer = std::vector<uint8_t>;

void Put(Buffer& bytes, size_t at, uint32_t value) {
  for (int i = 0; i < 4; ++i) {
    bytes[at++] = static_cast<uint8_t>(value);
    value >>= 8;
  }
}

Buffer MakeDib(bool v5) {
  const size_t offset = v5 ? 124 : 40;
  Buffer input(offset + 16);
  Put(input, 0, static_cast<uint32_t>(offset));
  Put(input, 4, 2);
  Put(input, 8, v5 ? 0xfffffffe : 2);
  Put(input, 12, v5 ? 0x00200001 : 0x00180001);
  if (v5) {
    Put(input, 16, 3);
    Put(input, 40, 0xff0000);
    Put(input, 44, 0x00ff00);
    Put(input, 48, 0x0000ff);
  }
  input[offset + (v5 ? 0 : 8)] = 11;
  input[offset + (v5 ? 4 : 11)] = 22;
  input[offset + (v5 ? 8 : 0)] = 33;
  return input;
}

void TestDib(bool v5) {
  Dib layout;
  auto input = MakeDib(v5);
  assert(!layout.Parse(input.data(), input.size()));
  std::array<uint8_t, 6> row{};
  layout.BgrRow(input.data(), 0, row.data());
  assert(row[0] == 11 && row[3] == 22);
  layout.BgrRow(input.data(), 1, row.data());
  assert(row[0] == 33);
  for (size_t len = 0; len < input.size(); ++len) {
    assert(layout.Parse(input.data(), len));
  }
  auto bad = input;
  Put(bad, 8, 0x80000000);
  assert(layout.Parse(bad.data(), bad.size()));
  Put(bad, 8, 0);
  assert(layout.Parse(bad.data(), bad.size()));
  bad = input;
  Put(bad, 16, 1);
  assert(layout.Parse(bad.data(), bad.size()));
  if (v5) {
    bad = input;
    Put(bad, 116, 1234);
    assert(layout.Parse(bad.data(), bad.size()));
    bad = input;
    Put(bad, 44, 1234);
    assert(layout.Parse(bad.data(), bad.size()));
  }
#ifdef _WIN32
  Buffer encoded;
  assert(!EncodeDib(input, encoded));
  size_t length = 0;
  encoded.push_back(0x7f);
  assert(!PngSize(encoded.data(), encoded.size(), length));
  assert(length + 1 == encoded.size());
  assert(Big(encoded.data() + 16) == 2 && Big(encoded.data() + 20) == 2);
  for (size_t len = 0; len < length; ++len) {
    assert(PngSize(encoded.data(), len, length));
  }
  encoded[33] = 0xff;
  assert(PngSize(encoded.data(), encoded.size(), length));
#endif
}
}  // namespace

int main() {
  using namespace tuomeng::paste;
  assert(!CheckSize(4, kFileBytes, kFileBytes));
  assert(CheckSize(5, 0, 1));
  assert(CheckSize(0, 0, 0));
  assert(CheckSize(0, 0, kFileBytes + 1));
  assert(CheckSize(2, kTotalBytes, 1));
  assert(CheckSize(1, 1, UINT64_MAX));
  assert(!LocalPath(LR"(\\server\share\a.txt)"));
  for (const wchar_t letter : {L'A', L'Z', L'd'}) {
    const std::wstring drive{letter, L':'};
    assert(LocalPath(drive + LR"(\local\screen shot.png)"));
    assert(!LocalPath(LR"(\\?\)" + drive + LR"(\x)"));
    for (const auto* part : {LR"(\..\x)", LR"(\path\)", LR"(\a:stream)",
                             LR"(\x\\y)", L"relative", L"/network"}) {
      assert(!LocalPath(drive + part));
    }
  }
  assert(!Dimensions(7680, 2160));
  assert(Dimensions(16384, 16384));
  assert(Dimensions(0, 1));
#ifdef _WIN32
  assert(SUCCEEDED(::CoInitializeEx(nullptr, COINIT_MULTITHREADED)));
#endif
  TestDib(false);
  TestDib(true);
#ifdef _WIN32
  ::CoUninitialize();
#endif
  std::puts("Synthetic paste checks passed");
}
