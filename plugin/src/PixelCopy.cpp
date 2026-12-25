#include "PixelCopy.h"

#include <cstddef>
#include <cstdint>
#include <cstring>
#include <initializer_list>
#include <new>
#include <vector>

namespace fmb
{
namespace
{
using i64 = std::int64_t;

// An image whose pointer, size and row pitch can be walked safely.
bool usable(const Image& im)
{
    const int bpp = bytesPerPixel(im.format);
    if (im.data == nullptr || bpp == 0 || im.width <= 0 || im.height <= 0)
    {
        return false;
    }
    const i64 pitch = im.rowBytes < 0 ? -static_cast<i64>(im.rowBytes) : im.rowBytes;
    return pitch >= static_cast<i64>(im.width) * bpp;
}

unsigned char* rowPtr(const Image& im, i64 y)
{
    return static_cast<unsigned char*>(im.data) + y * static_cast<i64>(im.rowBytes);
}

void clearRows(const Image& dst, i64 y0, i64 y1, i64 x0, i64 x1)
{
    const int bpp = bytesPerPixel(dst.format);
    for (i64 y = y0; y < y1; ++y)
    {
        if (x1 > x0)
        {
            std::memset(rowPtr(dst, y) + x0 * bpp, 0, static_cast<size_t>((x1 - x0) * bpp));
        }
    }
}

void putMagenta(Format f, unsigned char* p)
{
    switch (f)
    {
    case Format::ARGB8: p[0] = 255; p[1] = 255; p[2] = 0; p[3] = 255; break;
    case Format::BGRA8: p[0] = 255; p[1] = 0; p[2] = 255; p[3] = 255; break;
    case Format::BGRA32f:
    {
        const float v[4] = {1.0f, 0.0f, 1.0f, 1.0f};
        std::memcpy(p, v, sizeof v);
        break;
    }
    case Format::Unknown: break;
    }
}

void fillMagenta(const Image& dst, i64 x0, i64 x1)
{
    const int bpp = bytesPerPixel(dst.format);
    for (i64 y = 0; y < dst.height; ++y)
    {
        unsigned char* row = rowPtr(dst, y);
        for (i64 x = x0; x < x1; ++x)
        {
            putMagenta(dst.format, row + x * bpp);
        }
    }
}

// Squeezes src into dst columns [x0, x1) by nearest sampling at pixel centres, full height.
void squeezeInto(const Image& src, const Image& dst, i64 x0, i64 x1)
{
    const int bpp = bytesPerPixel(dst.format);
    const i64 stripW = x1 - x0;
    for (i64 x = x0; x < x1; ++x)
    {
        const i64 sx = ((x - x0) * 2 + 1) * src.width / (2 * stripW);
        for (i64 y = 0; y < dst.height; ++y)
        {
            std::memcpy(rowPtr(dst, y) + x * bpp, rowPtr(src, y) + sx * bpp, static_cast<size_t>(bpp));
        }
    }
}

// Nearest-neighbour copy of src (any size, same format as dst) into an own tightly packed buffer of
// dst-sized pixels. Returns an Image over `store`.
Image scaleToSize(const Image& src, int width, int height, std::vector<unsigned char>& store)
{
    const int bpp = bytesPerPixel(src.format);
    const i64 pitch = static_cast<i64>(width) * bpp;
    store.resize(static_cast<size_t>(pitch * height));
    for (i64 y = 0; y < height; ++y)
    {
        const unsigned char* srow = rowPtr(src, y * src.height / height);
        unsigned char* drow = store.data() + y * pitch;
        for (i64 x = 0; x < width; ++x)
        {
            std::memcpy(drow + x * bpp, srow + (x * src.width / width) * bpp, static_cast<size_t>(bpp));
        }
    }
    return Image{store.data(), width, height, static_cast<int>(pitch), src.format};
}

void diffInto(const Image& cur, const Image& same, const Image& dst)
{
    const int bpp = bytesPerPixel(dst.format);
    for (i64 y = 0; y < dst.height; ++y)
    {
        const unsigned char* a = rowPtr(cur, y);
        const unsigned char* b = rowPtr(same, y);
        unsigned char* o = rowPtr(dst, y);
        for (i64 x = 0; x < dst.width; ++x)
        {
            const unsigned char* pa = a + x * bpp;
            const unsigned char* pb = b + x * bpp;
            unsigned char* po = o + x * bpp;
            if (dst.format == Format::BGRA32f)
            {
                float fa[4], fb[4], fo[4];
                std::memcpy(fa, pa, sizeof fa);
                std::memcpy(fb, pb, sizeof fb);
                for (int c = 0; c < 3; ++c)
                {
                    float d = fa[c] - fb[c];
                    d = (d < 0 ? -d : d) * 8.0f;
                    fo[c] = d > 1.0f ? 1.0f : (d == d ? d : 0.0f);
                }
                fo[3] = fa[3];
                std::memcpy(po, fo, sizeof fo);
            }
            else
            {
                const int alpha = dst.format == Format::ARGB8 ? 0 : 3;
                for (int c = 0; c < 4; ++c)
                {
                    if (c == alpha)
                    {
                        po[c] = pa[c];
                        continue;
                    }
                    int d = static_cast<int>(pa[c]) - static_cast<int>(pb[c]);
                    d = (d < 0 ? -d : d) * 8;
                    po[c] = static_cast<unsigned char>(d > 255 ? 255 : d);
                }
            }
        }
    }
}
} // namespace

int bytesPerPixel(Format f)
{
    switch (f)
    {
    case Format::ARGB8:
    case Format::BGRA8: return 4;
    case Format::BGRA32f: return 16;
    case Format::Unknown: break;
    }
    return 0;
}

bool sameLayout(const Image& a, const Image& b)
{
    return a.data != nullptr && b.data != nullptr && a.width == b.width && a.height == b.height &&
           a.format != Format::Unknown && a.format == b.format;
}

bool copy(const Image& src, const Image& dst)
{
    if (!sameLayout(src, dst) || !usable(src) || !usable(dst))
    {
        return false;
    }
    const size_t n = static_cast<size_t>(static_cast<i64>(src.width) * bytesPerPixel(src.format));
    for (i64 y = 0; y < src.height; ++y)
    {
        std::memmove(rowPtr(dst, y), rowPtr(src, y), n);
    }
    return true;
}

bool passThrough(const Image& src, const Image& dst)
{
    if (!usable(dst))
    {
        return false;
    }
    if (!usable(src) || src.format != dst.format)
    {
        clearRows(dst, 0, dst.height, 0, dst.width);
        return false;
    }
    if (sameLayout(src, dst))
    {
        return copy(src, dst);
    }
    const i64 w = src.width < dst.width ? src.width : dst.width;
    const i64 h = src.height < dst.height ? src.height : dst.height;
    const int bpp = bytesPerPixel(dst.format);
    for (i64 y = 0; y < h; ++y)
    {
        std::memmove(rowPtr(dst, y), rowPtr(src, y), static_cast<size_t>(w * bpp));
    }
    clearRows(dst, 0, h, w, dst.width);
    clearRows(dst, h, dst.height, 0, dst.width);
    return false;
}

bool drawDebug(DebugView v, const Image& cur, const Image* prev, const Image* next, const Image* same,
               const Image& dst, bool resizeNeighbours)
{
    if (!usable(dst))
    {
        return false;
    }
    auto present = [](const Image* im) { return im != nullptr && im->data != nullptr; };
    auto fallback = [&]() { passThrough(cur, dst); return false; };

    if (v == DebugView::Off || !usable(cur) || !sameLayout(cur, dst))
    {
        return v == DebugView::Off ? passThrough(cur, dst) : fallback();
    }
    // With resizeNeighbours, a usable neighbour of cur's format but another size is replaced by a
    // scaled copy (own memory) before anything is drawn.
    std::vector<unsigned char> scaled[3];
    Image scaledImg[3];
    const Image* srcs3[3] = {prev, next, same};
    const Image* use[3];
    for (int i = 0; i < 3; ++i)
    {
        const Image* im = srcs3[i];
        use[i] = im;
        if (!present(im))
        {
            continue;
        }
        if (!usable(*im))
        {
            return fallback();
        }
        if (!sameLayout(*im, cur))
        {
            if (!resizeNeighbours || im->format != cur.format)
            {
                return fallback();
            }
            try
            {
                scaledImg[i] = scaleToSize(*im, cur.width, cur.height, scaled[i]);
            }
            catch (const std::bad_alloc&)
            {
                return fallback();
            }
            use[i] = &scaledImg[i];
        }
    }
    prev = use[0];
    next = use[1];
    same = use[2];

    const i64 w = dst.width;
    switch (v)
    {
    case DebugView::Previous:
    case DebugView::Next:
    {
        const Image* f = v == DebugView::Previous ? prev : next;
        if (present(f))
        {
            copy(*f, dst);
        }
        else
        {
            fillMagenta(dst, 0, w);
        }
        return true;
    }
    case DebugView::Diff:
        if (!present(same))
        {
            return fallback();
        }
        diffInto(cur, *same, dst);
        return true;
    case DebugView::Triptych:
    {
        const Image* srcs[3] = {prev, &cur, next};
        for (int s = 0; s < 3; ++s)
        {
            const i64 x0 = (s * w + 2) / 3;
            const i64 x1 = ((s + 1) * w + 2) / 3;
            if (x1 <= x0)
            {
                continue;
            }
            if (present(srcs[s]))
            {
                squeezeInto(*srcs[s], dst, x0, x1);
            }
            else
            {
                fillMagenta(dst, x0, x1);
            }
        }
        return true;
    }
    case DebugView::Off: break;
    }
    return fallback();
}
} // namespace fmb
