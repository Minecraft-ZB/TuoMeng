#ifndef RUNNER_CHAT_CLIPBOARD_DATA_H_
#define RUNNER_CHAT_CLIPBOARD_DATA_H_

#include <cstddef>
#include <cstdint>
#include <string>

namespace tuomeng::paste {

// Only clipboard bitmap conversion needs a memory ceiling. Files stream from
// disk and use 64-bit offsets, independent of the number of pending drafts.
constexpr size_t kPixels = 24 * 1024 * 1024;
constexpr size_t kBitmapBytes = kPixels * 5;
// IO_REPARSE_TAG_CLOUD and CLOUD_1 ... CLOUD_F differ in bits 12–15.
// In particular, this does not admit symlinks or mount-point/junction tags.
inline bool ResidentCloudTag(uint32_t tag) {
  return (tag & 0xffff0fffu) == 0x9000001au;
}
inline bool ValidFileLength(uint64_t size) {
  return size > 0 && size <= INT64_MAX;
}

// Validate the entire local path before making any filesystem query. Reject
// UNC/device paths, alternate streams, traversal and ambiguous Win32 names.
inline bool LocalPath(const std::wstring& path) {
  if (path.size() < 4 || path.size() >= 32767 ||
      !((path[0] >= L'A' && path[0] <= L'Z') ||
        (path[0] >= L'a' && path[0] <= L'z')) ||
      path[1] != L':' || path[2] != L'\\' ||
      path.find_first_of(L":/*?\"<>|", 2) != std::wstring::npos) return false;
  for (size_t i = 3; i < path.size(); ++i) {
    if (path[i] < L' ') return false;
    if (path[i] == L'\\' &&
        (path[i - 1] == L'\\' || path[i - 1] == L'.' || path[i - 1] == L' ')) {
      return false;
    }
  }
  return path.back() != L'\\' && path.back() != L'.' && path.back() != L' ';
}

inline uint32_t Little(const uint8_t* p) {
  return p[0] | (uint32_t{p[1]} << 8) | (uint32_t{p[2]} << 16) |
         (uint32_t{p[3]} << 24);
}
inline uint32_t Big(const uint8_t* p) {
  return p[3] | (uint32_t{p[2]} << 8) | (uint32_t{p[1]} << 16) |
         (uint32_t{p[0]} << 24);
}

inline const char* Dimensions(uint32_t w, uint32_t h) {
  if (!w || !h) return "unsupported";
  if (w > 16384 || h > 16384 || uint64_t{w} * h > kPixels) return "too_large";
  return nullptr;
}

// The clipboard allocation may include padding. Never send bytes after IEND.
inline const char* PngSize(const uint8_t* p, size_t capacity, size_t& bytes) {
  if (capacity < 33 || Big(p) != 0x89504e47 || Big(p + 4) != 0x0d0a1a0a ||
      Big(p + 8) != 13 || Big(p + 12) != 0x49484452) return "unsupported";
  if (auto err = Dimensions(Big(p + 16), Big(p + 20))) return err;
  bool data = false;
  for (size_t i = 33; capacity - i >= 12;) {
    const size_t length = Big(p + i);
    if (length > capacity - i - 12) return "unsupported";
    const uint32_t kind = Big(p + i + 4);
    i += length + 12;
    if (i > kBitmapBytes) return "too_large";
    if (kind == 0x49444154 && length) data = true;  // IDAT
    if (kind == 0x49454e44 && !length && data) {  // IEND
      bytes = i;
      return nullptr;
    }
  }
  return "unsupported";
}

struct Dib {
  uint32_t width = 0, height = 0;
  size_t offset = 0, stride = 0, pixel = 0;
  bool top_down = false;
  bool alpha = false;

  // Read unaligned clipboard memory, never dereference embedded pointers
  // or follow a linked color profile. Only common BGR screenshot layouts.
  const char* Parse(const uint8_t* p, size_t size) {
    if (size < 40) return "unsupported";
    const size_t header = Little(p);
    if ((header != 40 && header != 52 && header != 56 && header != 108 &&
         header != 124) || header > size) return "unsupported";
    width = Little(p + 4);
    const uint32_t raw = Little(p + 8);
    top_down = raw > 0x7fffffff;
    height = top_down ? 0u - raw : raw;
    if (auto err = Dimensions(width, height)) return err;
    const uint32_t format = Little(p + 12);
    if (format != 0x00180001 && format != 0x00200001) return "unsupported";
    pixel = (format >> 16) / 8;
    alpha = pixel == 4 && header >= 56 && Little(p + 52) == 0xff000000;
    const uint32_t compression = Little(p + 16);
    offset = header;
    if (compression == 3) {  // BI_BITFIELDS with standard BGR masks
      if (size < 52 || Little(p + 40) != 0x00ff0000 ||
          Little(p + 44) != 0x0000ff00 || Little(p + 48) != 0x000000ff) {
        return "unsupported";
      }
      if (header == 40) offset = 52;
    } else if (compression != 0) {
      return "unsupported";
    }
    const uint32_t colors = Little(p + 32);
    if (colors > 256 || (header == 124 && Little(p + 116))) return "unsupported";
    offset += static_cast<size_t>(colors) * 4;
    stride = (width * pixel + 3) & ~size_t{3};
    if (offset > size || stride > (size - offset) / height) return "unsupported";
    return nullptr;
  }

  void BgrRow(const uint8_t* p, uint32_t y, uint8_t* row) const {
    const auto* src = p + offset + (top_down ? y : height - 1 - y) * stride;
    // Ignore padding unless the header explicitly defines an alpha mask.
    for (uint32_t x = 0; x < width; ++x, src += pixel) {
      *row++ = src[0];
      *row++ = src[1];
      *row++ = src[2];
      if (alpha) *row++ = src[3];
    }
  }
};

}  // namespace tuomeng::paste
#endif  // RUNNER_CHAT_CLIPBOARD_DATA_H_
