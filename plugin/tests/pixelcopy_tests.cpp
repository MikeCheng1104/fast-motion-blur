// Host-free tests for PixelCopy. Run with plugin/tests/run.sh (ASan + UBSan).
#include "PixelCopy.h"

#include <cstdio>
#include <cstdint>
#include <cstring>
#include <vector>

using namespace fmb;

static int g_fail = 0, g_checks = 0;
#define CHECK(c)                                                                         \
    do {                                                                                 \
        ++g_checks;                                                                      \
        if (!(c)) { ++g_fail; std::printf("FAIL %s:%d  %s\n", __FILE__, __LINE__, #c); } \
    } while (0)

// A buffer with guard bytes before and after, so out-of-bounds writes are caught by
// ASan (heap) and by the guard check. Rows are padded; negative pitch is supported.
struct Buf
{
    std::vector<unsigned char> mem;
    Image im;
    size_t pad;
    Buf(int w, int h, Format f, int padBytes = 0, bool negative = false, unsigned char fill = 0xAB)
    {
        const int bpp = bytesPerPixel(f);
        const int pitch = w * bpp + padBytes;
        pad = 0;
        mem.assign(static_cast<size_t>(pitch) * h, fill);
        im.width = w; im.height = h; im.format = f;
        if (negative) { im.rowBytes = -pitch; im.data = mem.data() + static_cast<size_t>(pitch) * (h - 1); }
        else { im.rowBytes = pitch; im.data = mem.data(); }
    }
    unsigned char* px(int x, int y) const
    {
        return static_cast<unsigned char*>(im.data) + static_cast<long>(y) * im.rowBytes + x * bytesPerPixel(im.format);
    }
    void setPx(int x, int y, const unsigned char* v) { std::memcpy(px(x, y), v, bytesPerPixel(im.format)); }
    void fillPixels(const unsigned char* v)
    {
        for (int y = 0; y < im.height; ++y) for (int x = 0; x < im.width; ++x) setPx(x, y, v);
    }
    void fillPattern(int seed)
    {
        const int bpp = bytesPerPixel(im.format);
        for (int y = 0; y < im.height; ++y)
            for (int x = 0; x < im.width; ++x)
                for (int c = 0; c < bpp; ++c) px(x, y)[c] = static_cast<unsigned char>(seed + x * 7 + y * 13 + c * 31);
    }
    bool padUntouched(unsigned char fill = 0xAB) const
    {
        const int bpp = bytesPerPixel(im.format);
        const int rowPix = im.width * bpp;
        const int pitch = im.rowBytes < 0 ? -im.rowBytes : im.rowBytes;
        for (int y = 0; y < im.height; ++y)
            for (int i = rowPix; i < pitch; ++i)
                if (px(0, y)[i] != fill) return false;
        return true;
    }
    bool pixelsEqual(const Buf& o) const
    {
        const int bpp = bytesPerPixel(im.format);
        if (im.width != o.im.width || im.height != o.im.height) return false;
        for (int y = 0; y < im.height; ++y)
            if (std::memcmp(px(0, y), o.px(0, y), static_cast<size_t>(im.width) * bpp) != 0) return false;
        return true;
    }
    bool allZero(int x0, int y0, int x1, int y1) const
    {
        const int bpp = bytesPerPixel(im.format);
        for (int y = y0; y < y1; ++y) for (int x = x0; x < x1; ++x)
            for (int c = 0; c < bpp; ++c) if (px(x, y)[c] != 0) return false;
        return true;
    }
};

static const Format kFormats[3] = {Format::ARGB8, Format::BGRA8, Format::BGRA32f};

static void testCopyExact()
{
    for (Format f : kFormats)
        for (int variant = 0; variant < 4; ++variant)
        {
            const bool padded = variant & 1, neg = variant & 2;
            Buf a(5, 4, f, padded ? 12 : 0, neg), b(5, 4, f, padded ? 20 : 0, !neg);
            a.fillPattern(3);
            CHECK(copy(a.im, b.im));
            CHECK(a.pixelsEqual(b));
            CHECK(b.padUntouched());
        }
}

static void testCopyMismatch()
{
    Buf a(5, 4, Format::BGRA8), orig(5, 4, Format::BGRA8);
    a.fillPattern(1);
    Buf wrongW(6, 4, Format::BGRA8), wrongH(5, 5, Format::BGRA8), wrongF(5, 4, Format::ARGB8);
    for (Buf* d : {&wrongW, &wrongH, &wrongF})
    {
        std::vector<unsigned char> before = d->mem;
        CHECK(!copy(a.im, d->im));
        CHECK(d->mem == before);
    }
    Image nullSrc = a.im; nullSrc.data = nullptr;
    Buf d(5, 4, Format::BGRA8);
    std::vector<unsigned char> before = d.mem;
    CHECK(!copy(nullSrc, d.im));
    CHECK(d.mem == before);
    Image nullDst = d.im; nullDst.data = nullptr;
    CHECK(!copy(a.im, nullDst));
    CHECK(!sameLayout(a.im, nullSrc));
}

static void testPassThrough()
{
    for (Format f : kFormats)
    {
        // exact
        Buf a(4, 3, f, 8), d(4, 3, f, 8);
        a.fillPattern(5);
        CHECK(passThrough(a.im, d.im));
        CHECK(a.pixelsEqual(d));
        CHECK(d.padUntouched());
        // smaller source: overlap copied, rest transparent black
        Buf s(2, 2, f, 4), d2(4, 3, f, 8);
        s.fillPattern(9);
        CHECK(!passThrough(s.im, d2.im));
        for (int y = 0; y < 2; ++y)
            for (int x = 0; x < 2; ++x)
                CHECK(std::memcmp(d2.px(x, y), s.px(x, y), bytesPerPixel(f)) == 0);
        CHECK(d2.allZero(2, 0, 4, 3));
        CHECK(d2.allZero(0, 2, 4, 3));
        CHECK(d2.padUntouched());
        // larger source: top-left crop
        Buf big(6, 5, f, 0, true), d3(4, 3, f);
        big.fillPattern(2);
        CHECK(!passThrough(big.im, d3.im));
        for (int y = 0; y < 3; ++y)
            for (int x = 0; x < 4; ++x)
                CHECK(std::memcmp(d3.px(x, y), big.px(x, y), bytesPerPixel(f)) == 0);
        // narrower but taller
        Buf nt(2, 6, f), d4(4, 3, f);
        nt.fillPattern(4);
        CHECK(!passThrough(nt.im, d4.im));
        CHECK(d4.allZero(2, 0, 4, 3));
        CHECK(std::memcmp(d4.px(1, 2), nt.px(1, 2), bytesPerPixel(f)) == 0);
    }
    // unknown source format clears
    Buf d(3, 3, Format::BGRA8, 4);
    Image unk{d.im.data, 3, 3, d.im.rowBytes, Format::Unknown};
    CHECK(!passThrough(unk, d.im));
    CHECK(d.allZero(0, 0, 3, 3));
    CHECK(d.padUntouched());
    // different formats clear
    Buf a(3, 3, Format::ARGB8), d5(3, 3, Format::BGRA8);
    a.fillPattern(1);
    CHECK(!passThrough(a.im, d5.im));
    CHECK(d5.allZero(0, 0, 3, 3));
    // null src clears
    Buf d6(3, 3, Format::BGRA32f);
    Image ns = a.im; ns.data = nullptr; ns.format = Format::BGRA32f;
    CHECK(!passThrough(ns, d6.im));
    CHECK(d6.allZero(0, 0, 3, 3));
    // null dst: no-op
    Image nd = d6.im; nd.data = nullptr;
    CHECK(!passThrough(a.im, nd));
    // 1x1
    for (Format f : kFormats)
    {
        Buf one(1, 1, f), od(1, 1, f);
        one.fillPattern(7);
        CHECK(passThrough(one.im, od.im));
        CHECK(one.pixelsEqual(od));
    }
}

static void setBGRA8(Buf& b, unsigned char B, unsigned char G, unsigned char R, unsigned char A)
{
    const unsigned char v[4] = {B, G, R, A};
    b.fillPixels(v);
}

static void testTriptych()
{
    Buf p(9, 4, Format::BGRA8, 4), c(9, 4, Format::BGRA8, 4), n(9, 4, Format::BGRA8, 4), d(9, 4, Format::BGRA8, 4);
    setBGRA8(p, 10, 0, 0, 255); setBGRA8(c, 0, 20, 0, 255); setBGRA8(n, 0, 0, 30, 255);
    CHECK(drawDebug(DebugView::Triptych, c.im, &p.im, &n.im, nullptr, d.im));
    for (int y = 0; y < 4; ++y)
        for (int x = 0; x < 9; ++x)
        {
            const unsigned char* q = d.px(x, y);
            if (x < 3) CHECK(q[0] == 10 && q[1] == 0 && q[2] == 0);
            else if (x < 6) CHECK(q[0] == 0 && q[1] == 20 && q[2] == 0);
            else CHECK(q[0] == 0 && q[1] == 0 && q[2] == 30);
        }
    CHECK(d.padUntouched());
    // absent previous is magenta
    CHECK(drawDebug(DebugView::Triptych, c.im, nullptr, &n.im, nullptr, d.im));
    CHECK(d.px(0, 0)[0] == 255 && d.px(0, 0)[1] == 0 && d.px(0, 0)[2] == 255 && d.px(0, 0)[3] == 255);
    CHECK(d.px(4, 0)[1] == 20);
    // odd and tiny widths stay in bounds and fully written
    for (int w : {1, 2, 3, 4, 7})
    {
        Buf c2(w, 2, Format::BGRA32f), d2(w, 2, Format::BGRA32f, 0, false, 0x11);
        c2.fillPattern(1);
        CHECK(drawDebug(DebugView::Triptych, c2.im, nullptr, nullptr, nullptr, d2.im));
        bool any11 = false;
        for (size_t i = 0; i < d2.mem.size(); ++i) any11 |= d2.mem[i] == 0x11;
        CHECK(!any11);
    }
    // mismatch falls back to pass-through of current
    Buf small(4, 4, Format::BGRA8);
    CHECK(!drawDebug(DebugView::Triptych, c.im, &small.im, &n.im, nullptr, d.im));
    CHECK(c.pixelsEqual(d));
}

static void testPrevNext()
{
    Buf p(4, 4, Format::BGRA8), c(4, 4, Format::BGRA8), d(4, 4, Format::BGRA8);
    setBGRA8(p, 1, 2, 3, 255); setBGRA8(c, 9, 9, 9, 255);
    CHECK(drawDebug(DebugView::Previous, c.im, &p.im, nullptr, nullptr, d.im));
    CHECK(p.pixelsEqual(d));
    CHECK(drawDebug(DebugView::Next, c.im, &p.im, nullptr, nullptr, d.im));
    CHECK(d.px(2, 2)[0] == 255 && d.px(2, 2)[1] == 0 && d.px(2, 2)[2] == 255);
    Buf f(2, 2, Format::BGRA32f), fc(2, 2, Format::BGRA32f);
    fc.fillPattern(0);
    CHECK(drawDebug(DebugView::Previous, fc.im, nullptr, nullptr, nullptr, f.im));
    float v[4]; std::memcpy(v, f.px(1, 1), 16);
    CHECK(v[0] == 1.0f && v[1] == 0.0f && v[2] == 1.0f && v[3] == 1.0f);
    Buf a(2, 2, Format::ARGB8), ad(2, 2, Format::ARGB8);
    a.fillPattern(0);
    CHECK(drawDebug(DebugView::Next, a.im, nullptr, nullptr, nullptr, ad.im));
    CHECK(ad.px(0, 0)[0] == 255 && ad.px(0, 0)[1] == 255 && ad.px(0, 0)[2] == 0 && ad.px(0, 0)[3] == 255);
}

static void testDiff()
{
    for (Format f : kFormats)
    {
        Buf c(3, 3, f, 4), s(3, 3, f, 4), d(3, 3, f, 4);
        if (f == Format::BGRA32f)
        {
            const float v[4] = {0.25f, 0.5f, 0.75f, 0.5f};
            c.fillPixels(reinterpret_cast<const unsigned char*>(v));
            s.fillPixels(reinterpret_cast<const unsigned char*>(v));
        }
        else
        {
            const unsigned char v[4] = {40, 80, 120, 200};
            c.fillPixels(v); s.fillPixels(v);
        }
        CHECK(drawDebug(DebugView::Diff, c.im, nullptr, nullptr, &s.im, d.im));
        CHECK(d.padUntouched());
        if (f == Format::BGRA32f)
        {
            float o[4]; std::memcpy(o, d.px(1, 1), 16);
            CHECK(o[0] == 0 && o[1] == 0 && o[2] == 0 && o[3] == 0.5f);
            const float t[4] = {0.25f, 0.5f, 0.76f, 0.5f};
            s.fillPixels(reinterpret_cast<const unsigned char*>(t));
            CHECK(drawDebug(DebugView::Diff, c.im, nullptr, nullptr, &s.im, d.im));
            std::memcpy(o, d.px(1, 1), 16);
            CHECK(o[2] > 0.0f && o[3] == 0.5f);
        }
        else
        {
            const int ai = f == Format::ARGB8 ? 0 : 3;
            const unsigned char* q = d.px(1, 1);
            for (int i = 0; i < 4; ++i) CHECK(i == ai ? q[i] == (f == Format::ARGB8 ? 40 : 200) : q[i] == 0);
            unsigned char t[4] = {40, 80, 120, 200};
            t[ai == 3 ? 2 : 3] = static_cast<unsigned char>(t[ai == 3 ? 2 : 3] + 5); // tint a colour channel
            s.fillPixels(t);
            CHECK(drawDebug(DebugView::Diff, c.im, nullptr, nullptr, &s.im, d.im));
            q = d.px(1, 1);
            bool nonBlack = false;
            for (int i = 0; i < 4; ++i) if (i != ai && q[i] != 0) nonBlack = true;
            CHECK(nonBlack);
            CHECK(q[ai] == c.px(1, 1)[ai]);
        }
    }
    // saturation at 255 and absent "same" falls back
    Buf c(1, 1, Format::BGRA8), s(1, 1, Format::BGRA8), d(1, 1, Format::BGRA8);
    setBGRA8(c, 0, 0, 0, 255); setBGRA8(s, 100, 100, 100, 255);
    CHECK(drawDebug(DebugView::Diff, c.im, nullptr, nullptr, &s.im, d.im));
    CHECK(d.px(0, 0)[0] == 255 && d.px(0, 0)[3] == 255);
    CHECK(!drawDebug(DebugView::Diff, c.im, nullptr, nullptr, nullptr, d.im));
    CHECK(c.pixelsEqual(d));
}

static void testResizeNeighbours()
{
    // A neighbour twice as large (width and height), flat colour: three strips, exact colours.
    for (Format f : {Format::BGRA8, Format::BGRA32f, Format::ARGB8})
    {
        Buf c(9, 4, f, 4), p(18, 8, f, 8, true), n(18, 8, f, 0), d(9, 4, f, 4);
        c.fillPattern(3); p.fillPattern(50); n.fillPattern(90);
        // Without resize a size mismatch still falls back to pass-through (existing behaviour).
        CHECK(!drawDebug(DebugView::Triptych, c.im, &p.im, &n.im, nullptr, d.im));
        CHECK(c.pixelsEqual(d));
        CHECK(!drawDebug(DebugView::Triptych, c.im, &p.im, &n.im, nullptr, d.im, false));
        // With resize it is drawn.
        CHECK(drawDebug(DebugView::Triptych, c.im, &p.im, &n.im, nullptr, d.im, true));
        CHECK(d.padUntouched());
        const int bpp = bytesPerPixel(f);
        // Strip 0 (x 0..2) shows p scaled to 9x4 and squeezed 3x: dst x -> scaled x = 3x+1 (centre),
        // scaled x -> p x = sx * 18 / 9; rows: y -> y * 8 / 4.
        for (int y = 0; y < 4; ++y)
            for (int x = 0; x < 3; ++x)
            {
                const int scaledX = (x * 2 + 1) * 9 / 6;
                const int srcX = scaledX * 18 / 9, srcY = y * 8 / 4;
                CHECK(std::memcmp(d.px(x, y), p.px(srcX, srcY), bpp) == 0);
            }
        // Strip 1 is the current frame squeezed: unchanged by resize.
        for (int y = 0; y < 4; ++y)
            CHECK(std::memcmp(d.px(4, y), c.px(((1 * 2 + 1) * 9 / 6), y), bpp) == 0);
        // Strip 2 from n.
        for (int y = 0; y < 4; ++y)
        {
            const int scaledX = (1 * 2 + 1) * 9 / 6;
            CHECK(std::memcmp(d.px(6 + 1, y), n.px(scaledX * 2, y * 2), bpp) == 0);
        }
    }
    // A smaller neighbour is scaled up (negative pitch too); Previous view shows the whole frame.
    {
        Buf c(8, 6, Format::BGRA8), p(4, 3, Format::BGRA8, 4, true), d(8, 6, Format::BGRA8);
        p.fillPattern(7); c.fillPattern(1);
        CHECK(drawDebug(DebugView::Previous, c.im, &p.im, nullptr, nullptr, d.im, true));
        for (int y = 0; y < 6; ++y)
            for (int x = 0; x < 8; ++x)
                CHECK(std::memcmp(d.px(x, y), p.px(x * 4 / 8, y * 3 / 6), 4) == 0);
        // Same size: resize changes nothing (exact copy).
        Buf q(8, 6, Format::BGRA8);
        q.fillPattern(33);
        CHECK(drawDebug(DebugView::Previous, c.im, &q.im, nullptr, nullptr, d.im, true));
        CHECK(q.pixelsEqual(d));
        // Diff with a resized "same" of another size against an identical flat picture: all black.
        Buf cf(8, 6, Format::BGRA8), sf(16, 12, Format::BGRA8), df(8, 6, Format::BGRA8);
        const unsigned char v[4] = {40, 80, 120, 200};
        cf.fillPixels(v); sf.fillPixels(v);
        CHECK(drawDebug(DebugView::Diff, cf.im, nullptr, nullptr, &sf.im, df.im, true));
        CHECK(df.px(3, 3)[0] == 0 && df.px(3, 3)[1] == 0 && df.px(3, 3)[2] == 0 && df.px(3, 3)[3] == 200);
    }
    // Another format is never converted: falls back, nothing out of bounds.
    {
        Buf c(8, 6, Format::BGRA8), p(8, 6, Format::BGRA32f), d(8, 6, Format::BGRA8);
        c.fillPattern(5);
        CHECK(!drawDebug(DebugView::Triptych, c.im, &p.im, nullptr, nullptr, d.im, true));
        CHECK(c.pixelsEqual(d));
    }
    // Unusable neighbour (null data inside, zero size) is treated as absent-or-mismatch, never read.
    {
        Buf c(8, 6, Format::BGRA8), d(8, 6, Format::BGRA8);
        Image bad{reinterpret_cast<void*>(0x10), 0, 0, 0, Format::BGRA8};
        c.fillPattern(5);
        CHECK(!drawDebug(DebugView::Triptych, c.im, &bad, nullptr, nullptr, d.im, true));
        CHECK(c.pixelsEqual(d));
    }
}

int main()
{
    testCopyExact();
    testCopyMismatch();
    testPassThrough();
    testTriptych();
    testPrevNext();
    testDiff();
    testResizeNeighbours();
    std::printf("%d checks, %d failed\n", g_checks, g_fail);
    return g_fail == 0 ? 0 : 1;
}
