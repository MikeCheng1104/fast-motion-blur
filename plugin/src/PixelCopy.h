// Fast Motion Blur: format-aware, bounds-checked pixel copies and debug views.
// No SDK types here, so it compiles and tests without a host.
#ifndef FMB_PIXELCOPY_H
#define FMB_PIXELCOPY_H

namespace fmb
{
enum class Format { ARGB8, BGRA8, BGRA32f, Unknown };

// rowBytes may be negative (rows stored bottom-up; data points at the first row).
struct Image
{
    void* data;
    int width;
    int height;
    int rowBytes;
    Format format;
};

// Bytes per pixel: 4 for the 8-bit formats, 16 for BGRA32f, 0 for Unknown.
int bytesPerPixel(Format f);

// Same width, height, known equal format, both data pointers non-null.
bool sameLayout(const Image& a, const Image& b);

// Exact copy; false and dst untouched if !sameLayout.
bool copy(const Image& src, const Image& dst);

// Always leaves dst fully written (unless dst itself is unusable: then nothing is touched).
// sameLayout: exact copy, true. Same known format but different size: copies the top-left
// overlap and clears the rest to transparent black, false. Unknown or different formats, or
// src data null: clears dst to transparent black, false. dst data null: no-op, false.
bool passThrough(const Image& src, const Image& dst);

enum class DebugView { Off, Triptych, Previous, Next, Diff };

// prev/next/same may be null (absent). Absent strips are filled magenta. On layout mismatch
// falls back to passThrough(cur, dst) and returns false.
// Triptych: three equal vertical strips previous | current | next, each the source squeezed 3x
// in width (nearest), full height. Previous / Next: that frame alone (magenta if absent).
// Diff: |cur - same| * 8 per colour channel, alpha from cur; same = checkout at current time.
// resizeNeighbours (test mode): a present neighbour of the same format but another size is first
// scaled (nearest, pixel position x * srcW / dstW) to cur's size, so a triptych of a Transform
// clip or a quarter-resolution preview can still be drawn. Other formats are never converted
// (fallback as above). With false, any size mismatch falls back.
bool drawDebug(DebugView v, const Image& cur, const Image* prev, const Image* next, const Image* same,
               const Image& dst, bool resizeNeighbours = false);
} // namespace fmb

#endif
