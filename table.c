/* table.c : OASIS layout -> queryable binary index (hierarchy kept, arrays kept unexpanded, no merge step).
 * Plain C (C99 + pthread).
 *
 *   cc -O2 -o table table.c -lz -lpthread                          normal build (system zlib for inflate, fast)
 *   cc -O2 -DNO_ZLIB -o table table.c -lpthread                    no external library at all (built-in inflate, slower)
 *   cc -O2 -DWITH_SQLITE -o table table.c -lz -lpthread -lsqlite3  adds the export command (convert to SQLite)
 *
 *   table build LAYOUT.oas OUT.odb [--boundary 108/0] [--jobs N] [--top NAME]
 *   table at    OUT.odb X Y [--um]        which cell is at this coordinate (same output as: table.py at --plain)
 *   table region OUT.odb X0 Y0 X1 Y1 [--um] [--leaf] [--count] [--limit N]    what touches this rectangle
 *   table flat  OUT.odb [--count] [--limit N]                                every lowest-level instance, box in top coordinates
 *   table build LAYOUT.oas OUT.odb --shapes 68/20,69/20                      also store one box per shape on these layers (16 at most)
 *   table shapes OUT.odb X0 Y0 X1 Y1 [--layer 68/20] [--um] [--count] [--limit N]   shapes of one layer touching this rectangle
 *                                         (same output as: table.py shapes). Only boxes are stored, not vertices; for a path with a
 *                                         slanted segment the box is an outer bound.
 *   table dump  OUT.odb                   every cell box and every placement (arrays expanded; for checking)
 *   table info  OUT.odb
 *   table export OUT.odb OUT.db           convert to SQLite (same tables as table.py --merge, so its "at"
 *                                         can query it and SQL works). Arrays are expanded to one row per element here.
 *                                         Shapes stored with --shapes are exported too (OUT.db.shapes/s_000.db plus the
 *                                         summary tables), so table.py shapes reads the result. Needs -DWITH_SQLITE.
 *
 * How it works:
 *   1 scan    walk the top level once and record every piece of every cell (a compressed block or an uncompressed
 *             range). A compressed block states its length up front, so it is skipped without inflating.
 *   2 names   CELLNAME, PROPNAME, PROPSTRING tables.
 *   3 decode  one task per cell, multi-threaded; very large cells get their compressed blocks inflated in parallel
 *             first. A regular repetition is stored as one record, not expanded.
 *   4 boxes   bottom-up: the box of a cell is the union of its boundary-layer shapes and of what it places.
 *   5 index   each cell gets its own grid index (multi-threaded), laid out straight into the output file.
 *             There is no merge step.
 *
 * Box and name rules are the same as table.py: only rectangles and polygons count on the boundary layer;
 * a cell with neither boundary shapes nor placements falls back to the box of all its rectangles and polygons;
 * the instance name is the second value of S_GDS_PROPERTY; placements with magnification other than 1 or an angle
 * that is not a multiple of 90 are left out and only counted.
 * Differences from the Python version: arrays are not expanded (one placement plus one array record); a cell that
 * is named by a placement but has no content keeps its name.
 */
#define _POSIX_C_SOURCE 200809L
#define _DARWIN_C_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#ifndef NO_ZLIB
#include <zlib.h>
#endif
#ifdef WITH_SQLITE
#include <sqlite3.h>
#endif

typedef uint8_t u8;
typedef uint32_t u32;
typedef uint64_t u64;
typedef int64_t i64;

static void die(const char *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    fprintf(stderr, "error: "); vfprintf(stderr, fmt, ap); fprintf(stderr, "\n");
    va_end(ap); exit(2);
}
static void *xmalloc(size_t n) { void *p = malloc(n ? n : 1); if (!p) die("out of memory (%zu bytes)", n); return p; }
static void *xrealloc(void *q, size_t n) { void *p = realloc(q, n ? n : 1); if (!p) die("out of memory (%zu bytes)", n); return p; }
static void *xcalloc(size_t n, size_t m) { void *p = calloc(n ? n : 1, m ? m : 1); if (!p) die("out of memory"); return p; }
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec / 1e9; }

/* ---------- reading bytes ---------- */
typedef struct { const u8 *p, *e; } R;
static void trunc_err(void) { die("unexpected end of data while decoding"); }
static inline u64 ru(R *r) {
    u64 v = 0; int s = 0;
    for (;;) {
        if (r->p >= r->e) trunc_err();
        u8 b = *r->p++;
        v |= (u64)(b & 127) << s; s += 7;
        if (b < 128) return v;
        if (s > 63) die("integer too large");
    }
}
static inline i64 rs(R *r) { u64 v = ru(r); return (v & 1) ? -(i64)(v >> 1) : (i64)(v >> 1); }
static inline u8 rb(R *r) { if (r->p >= r->e) trunc_err(); return *r->p++; }
static inline const u8 *rstr(R *r, u64 *n) {
    *n = ru(r);
    if ((u64)(r->e - r->p) < *n) trunc_err();
    const u8 *s = r->p; r->p += *n; return s;
}
static double rreal(R *r) {
    u64 t = ru(r);
    if (t < 4) { double v = (double)ru(r); if (t >= 2) v = 1.0 / v; return (t & 1) ? -v : v; }
    if (t < 6) { double a = (double)ru(r), b = (double)ru(r); return (t & 1) ? -a / b : a / b; }
    if (t == 6) { float f; if (r->e - r->p < 4) trunc_err(); memcpy(&f, r->p, 4); r->p += 4; return f; }
    if (t == 7) { double f; if (r->e - r->p < 8) trunc_err(); memcpy(&f, r->p, 8); r->p += 8; return f; }
    die("real type %llu", (unsigned long long)t); return 0;
}
static const int DIRX[8] = {1, 0, -1, 0, 1, -1, -1, 1}, DIRY[8] = {0, 1, 0, -1, 1, 1, -1, -1};
static inline void gdelta(R *r, i64 *dx, i64 *dy) {
    u64 v = ru(r);
    if (!(v & 1)) { int d = (v >> 1) & 7; i64 m = (i64)(v >> 4); *dx = DIRX[d] * m; *dy = DIRY[d] * m; return; }
    i64 x = (i64)(v >> 2); if (v & 2) x = -x;
    *dx = x; *dy = rs(r);
}

/* ---------- arrays (repetition) ---------- */
typedef struct {
    int kind;                 /* 0 unset, 1 regular (nx, ny, two vectors), 2 list */
    u64 nx, ny; i64 ax, ay, bx, by;
    i64 *xs, *ys; u64 n, cap; /* list: offset of each element from the first (including 0,0 for the first) */
    i64 lx0, ly0, lx1, ly1;   /* range of the offsets */
} Rep;
static void rep_list_reserve(Rep *c, u64 n) {
    if (n > c->cap) { c->cap = n + n / 2 + 16; c->xs = xrealloc(c->xs, c->cap * 8); c->ys = xrealloc(c->ys, c->cap * 8); }
}
static void rep_range(Rep *c) {
    if (c->kind == 1) {
        i64 x[4] = {0, (i64)(c->nx - 1) * c->ax, (i64)(c->ny - 1) * c->bx, 0}, y[4] = {0, (i64)(c->nx - 1) * c->ay, (i64)(c->ny - 1) * c->by, 0};
        x[3] = x[1] + x[2]; y[3] = y[1] + y[2];
        c->lx0 = c->lx1 = 0; c->ly0 = c->ly1 = 0;
        for (int k = 1; k < 4; k++) { if (x[k] < c->lx0) c->lx0 = x[k]; if (x[k] > c->lx1) c->lx1 = x[k]; if (y[k] < c->ly0) c->ly0 = y[k]; if (y[k] > c->ly1) c->ly1 = y[k]; }
    } else {
        c->lx0 = c->lx1 = c->ly0 = c->ly1 = 0;
        for (u64 k = 0; k < c->n; k++) { if (c->xs[k] < c->lx0) c->lx0 = c->xs[k]; if (c->xs[k] > c->lx1) c->lx1 = c->xs[k]; if (c->ys[k] < c->ly0) c->ly0 = c->ys[k]; if (c->ys[k] > c->ly1) c->ly1 = c->ys[k]; }
    }
}
/* Read one repetition. Returns 0 = reuse the previous one (cur unchanged), 1 = new (written to cur). skip = just skip it. */
static int rd_rep(R *r, Rep *cur, int skip) {
    u64 t = ru(r);
    if (t == 0) return 0;
    Rep tmp; Rep *c = skip ? &tmp : cur;
    if (skip) memset(&tmp, 0, sizeof tmp);
    if (t == 1) { u64 a = ru(r), b = ru(r); i64 sx = (i64)ru(r), sy = (i64)ru(r); c->kind = 1; c->nx = a + 2; c->ny = b + 2; c->ax = sx; c->ay = 0; c->bx = 0; c->by = sy; }
    else if (t == 2) { u64 a = ru(r); i64 sx = (i64)ru(r); c->kind = 1; c->nx = a + 2; c->ny = 1; c->ax = sx; c->ay = 0; c->bx = 0; c->by = 0; }
    else if (t == 3) { u64 a = ru(r); i64 sy = (i64)ru(r); c->kind = 1; c->nx = 1; c->ny = a + 2; c->ax = 0; c->ay = 0; c->bx = 0; c->by = sy; }
    else if (t >= 4 && t <= 7) {
        u64 a = ru(r); i64 g = 1; if (t == 5 || t == 7) g = (i64)ru(r);
        if (!skip) { rep_list_reserve(c, a + 2); c->kind = 2; c->n = a + 2; c->xs[0] = c->ys[0] = 0; }
        i64 acc = 0;
        for (u64 k = 0; k <= a; k++) { acc += (i64)ru(r) * g; if (!skip) { if (t < 6) { c->xs[k + 1] = acc; c->ys[k + 1] = 0; } else { c->xs[k + 1] = 0; c->ys[k + 1] = acc; } } }
    }
    else if (t == 8) { u64 a = ru(r), b = ru(r); i64 nx, ny, mx, my; gdelta(r, &nx, &ny); gdelta(r, &mx, &my); c->kind = 1; c->nx = a + 2; c->ny = b + 2; c->ax = nx; c->ay = ny; c->bx = mx; c->by = my; }
    else if (t == 9) { u64 a = ru(r); i64 nx, ny; gdelta(r, &nx, &ny); c->kind = 1; c->nx = a + 2; c->ny = 1; c->ax = nx; c->ay = ny; c->bx = 0; c->by = 0; }
    else if (t == 10 || t == 11) {
        u64 a = ru(r); i64 g = 1; if (t == 11) g = (i64)ru(r);
        if (!skip) { rep_list_reserve(c, a + 2); c->kind = 2; c->n = a + 2; c->xs[0] = c->ys[0] = 0; }
        i64 ax = 0, ay = 0;
        for (u64 k = 0; k <= a; k++) { i64 dx, dy; gdelta(r, &dx, &dy); ax += dx * g; ay += dy * g; if (!skip) { c->xs[k + 1] = ax; c->ys[k + 1] = ay; } }
    }
    else die("repetition type %llu", (unsigned long long)t);
    if (!skip) rep_range(c);
    return 1;
}
/* bounding box of a point list (relative to its first point) */
static void rd_plist(R *r, i64 *b) {
    u64 t = ru(r), n = ru(r);
    i64 x = 0, y = 0, x0 = 0, y0 = 0, x1 = 0, y1 = 0;
    if (t < 2) {
        int horiz = (t == 0);
        for (u64 k = 0; k < n; k++) { i64 v = rs(r); if (horiz) x += v; else y += v; horiz = !horiz; if (x < x0) x0 = x; if (x > x1) x1 = x; if (y < y0) y0 = y; if (y > y1) y1 = y; }
    } else if (t < 4) {
        for (u64 k = 0; k < n; k++) {
            u64 v = ru(r); int d; i64 m;
            if (t == 2) { d = v & 3; m = (i64)(v >> 2); } else { d = v & 7; m = (i64)(v >> 3); }
            x += DIRX[d] * m; y += DIRY[d] * m;
            if (x < x0) x0 = x; if (x > x1) x1 = x; if (y < y0) y0 = y; if (y > y1) y1 = y;
        }
    } else if (t < 6) {
        i64 ddx = 0, ddy = 0;
        for (u64 k = 0; k < n; k++) {
            i64 dx, dy; gdelta(r, &dx, &dy);
            if (t == 5) { ddx += dx; ddy += dy; dx = ddx; dy = ddy; }
            x += dx; y += dy;
            if (x < x0) x0 = x; if (x > x1) x1 = x; if (y < y0) y0 = y; if (y > y1) y1 = y;
        }
    } else die("point list type %llu", (unsigned long long)t);
    b[0] = x0; b[1] = y0; b[2] = x1; b[3] = y1;
}

/* ---------- properties ---------- */
typedef struct { int kind; u64 ref; const u8 *s; u64 n; i64 iv; double rv; } PVal;   /* kind: 0 none, 1 PROPSTRING reference, 2 string, 3 integer, 4 real */
/* Read a PROPERTY record (id 28). name_kind: 0 reuse, 1 reference number, 2 string. has_vals = 0 means reuse the last value list. v2 = second value. */
static void rd_prop(R *r, int *name_kind, u64 *name_ref, const u8 **name_s, u64 *name_n, int *has_vals, PVal *v2) {
    u8 info = rb(r);
    *name_kind = 0;
    if (info & 4) {
        if (info & 2) { *name_kind = 1; *name_ref = ru(r); }
        else { *name_kind = 2; *name_s = rstr(r, name_n); }
    }
    *has_vals = 0;
    if (!(info & 8)) {
        u64 n = info >> 4; if (n == 15) n = ru(r);
        *has_vals = 1; v2->kind = 0;
        for (u64 k = 0; k < n; k++) {
            u8 t = rb(r); PVal v; memset(&v, 0, sizeof v);
            if (t <= 7) { r->p--; v.kind = 4; v.rv = rreal(r); }
            else if (t == 8) { v.kind = 3; v.iv = (i64)ru(r); }
            else if (t == 9) { v.kind = 3; v.iv = rs(r); }
            else if (t <= 12) { v.kind = 2; v.s = rstr(r, &v.n); }
            else if (t <= 15) { v.kind = 1; v.ref = ru(r); }
            else die("property value type %d", t);
            if (k == 1) *v2 = v;
        }
    }
}

/* ---------- inflate ---------- */
#ifndef NO_ZLIB
/* Returns the number of bytes produced; outcap may be smaller than the real length (used to peek at the first bytes). */
static u64 inflate_raw(const u8 *in, u64 inlen, u8 *out, u64 outcap, int partial) {
    z_stream z; memset(&z, 0, sizeof z);
    if (inflateInit2(&z, -15) != Z_OK) die("inflateInit2 failed");
    u64 ip = 0, op = 0; int rc = Z_OK;
    while (rc != Z_STREAM_END && op < outcap) {
        u64 ci = inlen - ip, co = outcap - op;
        if (ci > (1u << 30)) ci = 1u << 30;
        if (co > (1u << 30)) co = 1u << 30;
        z.next_in = (Bytef *)(in + ip); z.avail_in = (uInt)ci; z.next_out = out + op; z.avail_out = (uInt)co;
        rc = inflate(&z, Z_NO_FLUSH);
        ip += ci - z.avail_in; op += co - z.avail_out;
        if (rc != Z_OK && rc != Z_STREAM_END) { if (partial && rc == Z_BUF_ERROR) break; die("compressed block is damaged (zlib %d)", rc); }
        if (ci == z.avail_in && co == z.avail_out) break;
    }
    inflateEnd(&z);
    if (!partial && rc != Z_STREAM_END) die("compressed block is shorter than declared");
    return op;
}
#else
/* Built-in deflate decoder (bit-by-bit Huffman decoding: simple but slow). */
typedef struct { const u8 *in; u64 inlen, ip; u32 bitbuf; int bitcnt; u8 *out; u64 outcap, op; int stop; } Inf;
typedef struct { short count[16], symbol[288]; } Huf;
static int inf_bits(Inf *s, int need) {
    u32 v = s->bitbuf;
    while (s->bitcnt < need) { if (s->ip >= s->inlen) die("compressed block is truncated"); v |= (u32)s->in[s->ip++] << s->bitcnt; s->bitcnt += 8; }
    s->bitbuf = v >> need; s->bitcnt -= need;
    return (int)(v & ((1u << need) - 1));
}
static int inf_decode(Inf *s, const Huf *h) {
    int code = 0, first = 0, index = 0;
    for (int len = 1; len <= 15; len++) {
        code |= inf_bits(s, 1);
        int count = h->count[len];
        if (code - count < first) return h->symbol[index + (code - first)];
        index += count; first += count; first <<= 1; code <<= 1;
    }
    die("compressed block is damaged (bad code)"); return -1;
}
static void inf_construct(Huf *h, const short *length, int n) {
    short offs[16];
    for (int len = 0; len <= 15; len++) h->count[len] = 0;
    for (int sym = 0; sym < n; sym++) h->count[length[sym]]++;
    offs[1] = 0;
    for (int len = 1; len < 15; len++) offs[len + 1] = offs[len] + h->count[len];
    for (int sym = 0; sym < n; sym++) if (length[sym] != 0) h->symbol[offs[length[sym]]++] = (short)sym;
}
static void inf_codes(Inf *s, const Huf *lencode, const Huf *distcode) {
    static const short lens[29] = {3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258};
    static const short lext[29] = {0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0};
    static const short dists[30] = {1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577};
    static const short dext[30] = {0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13};
    for (;;) {
        int sym = inf_decode(s, lencode);
        if (sym < 256) { if (s->op >= s->outcap) { s->stop = 1; return; } s->out[s->op++] = (u8)sym; }
        else if (sym == 256) return;
        else {
            sym -= 257; if (sym >= 29) die("compressed block is damaged (length)");
            int len = lens[sym] + inf_bits(s, lext[sym]);
            sym = inf_decode(s, distcode); if (sym >= 30) die("compressed block is damaged (distance)");
            u64 dist = (u64)dists[sym] + (u64)inf_bits(s, dext[sym]);
            if (dist > s->op) die("compressed block is damaged (distance too far)");
            while (len--) { if (s->op >= s->outcap) { s->stop = 1; return; } s->out[s->op] = s->out[s->op - dist]; s->op++; }
        }
    }
}
static u64 inflate_raw(const u8 *in, u64 inlen, u8 *out, u64 outcap, int partial) {
    static const short order[19] = {16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15};
    Inf s; memset(&s, 0, sizeof s); s.in = in; s.inlen = inlen; s.out = out; s.outcap = outcap;
    int last;
    do {
        last = inf_bits(&s, 1);
        int type = inf_bits(&s, 2);
        if (type == 0) {
            s.bitbuf = 0; s.bitcnt = 0;
            if (s.ip + 4 > s.inlen) die("compressed block is truncated");
            u32 len = s.in[s.ip] | (s.in[s.ip + 1] << 8); s.ip += 4;
            if (s.ip + len > s.inlen) die("compressed block is truncated");
            for (u32 k = 0; k < len; k++) { if (s.op >= s.outcap) { s.stop = 1; break; } s.out[s.op++] = s.in[s.ip++]; }
        } else if (type == 1 || type == 2) {
            Huf lc, dc; short lengths[320];
            if (type == 1) {
                int sym = 0;
                for (; sym < 144; sym++) lengths[sym] = 8;
                for (; sym < 256; sym++) lengths[sym] = 9;
                for (; sym < 280; sym++) lengths[sym] = 7;
                for (; sym < 288; sym++) lengths[sym] = 8;
                inf_construct(&lc, lengths, 288);
                for (sym = 0; sym < 30; sym++) lengths[sym] = 5;
                inf_construct(&dc, lengths, 30);
            } else {
                int nlen = inf_bits(&s, 5) + 257, ndist = inf_bits(&s, 5) + 1, ncode = inf_bits(&s, 4) + 4, idx;
                if (nlen > 286 || ndist > 30) die("compressed block is damaged (counts)");
                for (idx = 0; idx < ncode; idx++) lengths[order[idx]] = (short)inf_bits(&s, 3);
                for (; idx < 19; idx++) lengths[order[idx]] = 0;
                inf_construct(&lc, lengths, 19);
                idx = 0;
                while (idx < nlen + ndist) {
                    int sym = inf_decode(&s, &lc);
                    if (sym < 16) lengths[idx++] = (short)sym;
                    else {
                        int len = 0, rpt;
                        if (sym == 16) { if (idx == 0) die("compressed block is damaged (repeat)"); len = lengths[idx - 1]; rpt = 3 + inf_bits(&s, 2); }
                        else if (sym == 17) rpt = 3 + inf_bits(&s, 3);
                        else rpt = 11 + inf_bits(&s, 7);
                        if (idx + rpt > nlen + ndist) die("compressed block is damaged (too many lengths)");
                        while (rpt--) lengths[idx++] = (short)len;
                    }
                }
                inf_construct(&lc, lengths, nlen);
                inf_construct(&dc, lengths + nlen, ndist);
            }
            inf_codes(&s, &lc, &dc);
        } else die("compressed block is damaged (block type)");
        if (s.stop) break;
    } while (!last);
    if (!partial && s.stop && s.op < outcap) die("compressed block is damaged");
    return s.op;
}
#endif

/* ---------- parallel loop ---------- */
typedef void (*TaskFn)(void *ctx, u64 i, int tid);
typedef struct { TaskFn fn; void *ctx; u64 n; u64 next; pthread_mutex_t mu; int tid; } Par;
typedef struct { Par *p; int tid; } ParArg;
static void *par_worker(void *a) {
    ParArg *pa = a; Par *p = pa->p;
    for (;;) {
        pthread_mutex_lock(&p->mu); u64 i = p->next++; pthread_mutex_unlock(&p->mu);
        if (i >= p->n) break;
        p->fn(p->ctx, i, pa->tid);
    }
    return NULL;
}
static int g_jobs = 1;
static void par_for(u64 n, TaskFn fn, void *ctx) {
    if (n == 0) return;
    int nt = g_jobs; if ((u64)nt > n) nt = (int)n;
    Par p; p.fn = fn; p.ctx = ctx; p.n = n; p.next = 0; pthread_mutex_init(&p.mu, NULL);
    if (nt <= 1) { ParArg a = {&p, 0}; par_worker(&a); return; }
    pthread_t *th = xmalloc(sizeof(pthread_t) * nt); ParArg *args = xmalloc(sizeof(ParArg) * nt);
    for (int t = 0; t < nt; t++) { args[t].p = &p; args[t].tid = t; if (pthread_create(&th[t], NULL, par_worker, &args[t])) die("cannot start thread"); }
    for (int t = 0; t < nt; t++) pthread_join(th[t], NULL);
    free(th); free(args); pthread_mutex_destroy(&p.mu);
}

/* ---------- data ---------- */
#define NOCELL 0xFFFFFFFFu
typedef struct { u32 child; u8 ori; u8 pad[3]; u32 name; u32 rep; i64 x, y; } Place;   /* 32 bytes. rep, name: 0 = none, otherwise index + 1 */
typedef struct { u64 nx, ny; i64 ax, ay, bx, by; } RepRec;                              /* 48 bytes */
typedef struct { int kind; u64 off, clen, ulen; } Seg;                                  /* kind 0 uncompressed, 1 compressed block */
/* shapes: one box per shape on the layers given with --shapes */
#define MAXSHL 16
typedef struct { i64 b[4]; u32 li, pad; } ShRaw;
/* per (cell, layer): n boxes starting at s0; the first nbig are larger than 4 tiles, the rest are sorted by the bucket of their lower-left corner.
   own = box of the cell's own shapes; sub = own plus everything below; margin = how far a child's sub box sticks out of the child's cell box. */
typedef struct { u64 s0, n, nbig, goff; i64 ox, oy, tile; i64 own[4], sub[4], margin; u32 gnx, gny, has_own, has_sub; } ShCell;
typedef struct { u64 nlayer, nshape, ngoff, approx, off_lay, off_cell, off_box, off_goff; } ShHead;
/* a shape whose box is not its outline: shapes sh[sh0 .. sh0+cnt) of the cell share one outline of np polygons (first polygon p0, first vertex v0);
   vertices are relative to the record origin, and the origin of shape k is (sh[k].b[0] - bx0, sh[k].b[1] - by0). np = 0: only the box is known. */
typedef struct { u64 sh0, cnt, v0; i64 bx0, by0; u32 p0, np; } OddRec;
typedef struct { i64 x, y; u64 ref; char *s; u32 layer, type; int kind; } TextRec;
/* one row of the outline table: the box (cell coordinates) of one or more shapes that are not their box, and their outline as text
   "[[[x,y],...],...]" at soff in the string area (slen = 0: only the box is known) */
typedef struct { u64 cell, li; i64 b[4]; u64 soff, slen; } OddRow;   /* kind 1: TEXTSTRING number in ref, 2: the string itself in s */
typedef struct { int kind; u64 ref; char *s; u64 n; } NameVal;                          /* instance name: 1 PROPSTRING reference, 2 string */
typedef struct {
    int key_kind; u64 key_ref; char *name;     /* CELL record: 1 by reference number, 2 by name. name = the final name */
    Seg *segs; u32 nseg; u64 usize; int ghost;
    u8 *buf; u64 buflen; int owns;             /* inflated content */
    Place *pl; u64 npl, cpl;
    RepRec *reps; u32 nrep, crep;
    NameVal *nv; u32 nnv, cnv;
    char **strs; u32 *strlen_; u32 nstr, cstr; /* child cells referenced by name */
    u8 *ckind;                                 /* per placement: child is a reference number (0) or an index into strs (1) */
    int has_bb, has_ab; i64 bb[4], ab[4];
    u64 skipped, nflat;
    i64 ext[4]; int src;
    /* index */
    i64 gx0, gy0, tile; u32 gnx, gny; u64 *goff; u32 *gent; u64 ngent; u32 *big; u64 nbig;
    ShRaw *sh; u64 nsh, csh, approx; ShCell *shc; i64 *shb; u64 *shgo; u64 nshgo;
    OddRec *odd; u64 nodd, codd; i64 *gv; u64 ngv, cgv; u32 *gpn; u64 ngp, cgp;   /* outlines (only with want_geo) */
    TextRec *txt; u64 ntxt, ctxt;
    OddRow *orow; u64 norow; char *ostr; u64 nostr, costr;                          /* outline rows for the index file (build --shapes) */                                                   /* text records (only with want_text) */
    int state;
} Cell;
typedef struct { const u8 *s; u64 n; } Str;
typedef struct {
    const u8 *d; u64 n; double unit;
    Cell *cells; u32 ncell, ccell;
    Seg *tabs; u32 ntab, ctab;
    Str *cellname; u64 ncellname;      /* reference number -> name */
    Str *propstr; u64 npropstr;
    u8 *prop_target; u64 nprop_target;  /* is this PROPNAME reference S_GDS_PROPERTY */
    int layer, dtype;
    int nshl; u64 shl[MAXSHL][2];
    int want_geo, want_text; Str *textstr; u64 ntextstr;   /* TEXTSTRING number -> string */
    u32 *byref; u64 nbyref;             /* CELLNAME reference number -> cell index */
    u32 *hash; u64 hmask;               /* name -> cell index */
    u8 **keep; u32 nkeep, ckeep;        /* inflated name-table buffers; strings point into them, so they must stay alive */
    pthread_mutex_t mu;
} Ctx;

/* Skip one record (an uncompressed top-level record, or a record inside a cell that we do not need). */
static void skip_record(R *r, u8 rid) {
    u64 n;
    switch (rid) {
    case 0: case 15: case 16: break;
    case 3: case 5: case 7: case 9: rstr(r, &n); break;
    case 4: case 6: case 8: case 10: rstr(r, &n); ru(r); break;
    case 11: case 12:
        rstr(r, &n);
        for (int k = 0; k < 2; k++) { u64 t = ru(r); if (t >= 1 && t <= 3) ru(r); else if (t == 4) { ru(r); ru(r); } }
        break;
    case 13: ru(r); break;
    case 14: rstr(r, &n); break;
    case 30: ru(r); rstr(r, &n); break;
    case 31: ru(r); rstr(r, &n); ru(r); break;
    case 28: { int nk, hv; u64 nr, nn; const u8 *ns; PVal v; rd_prop(r, &nk, &nr, &ns, &nn, &hv, &v); break; }
    case 29: break;
    case 17: case 18: {
        u8 info = rb(r);
        if (info & 128) { if (info & 64) ru(r); else rstr(r, &n); }
        if (rid == 18) { if (info & 4) rreal(r); if (info & 2) rreal(r); }
        if (info & 32) ru(r);
        if (info & 16) ru(r);
        if (info & 8) rd_rep(r, NULL, 1);
        break; }
    case 19: {
        u8 info = rb(r);
        if (info & 64) { if (info & 32) ru(r); else rstr(r, &n); }
        if (info & 1) ru(r); if (info & 2) ru(r); if (info & 16) ru(r); if (info & 8) ru(r);
        if (info & 4) rd_rep(r, NULL, 1);
        break; }
    case 20: {
        u8 info = rb(r);
        if (info & 1) ru(r); if (info & 2) ru(r); if (info & 64) ru(r); if ((info & 32) && !(info & 128)) ru(r);
        if (info & 16) ru(r); if (info & 8) ru(r);
        if (info & 4) rd_rep(r, NULL, 1);
        break; }
    case 21: {
        u8 info = rb(r); i64 b[4];
        if (info & 1) ru(r); if (info & 2) ru(r); if (info & 32) rd_plist(r, b);
        if (info & 16) ru(r); if (info & 8) ru(r);
        if (info & 4) rd_rep(r, NULL, 1);
        break; }
    case 22: {
        u8 info = rb(r); i64 b[4];
        if (info & 1) ru(r); if (info & 2) ru(r); if (info & 64) ru(r);
        if (info & 128) { u8 e = rb(r); if ((e & 12) == 12) ru(r); if ((e & 3) == 3) ru(r); }
        if (info & 32) rd_plist(r, b);
        if (info & 16) ru(r); if (info & 8) ru(r);
        if (info & 4) rd_rep(r, NULL, 1);
        break; }
    case 23: case 24: case 25: case 26: case 27: {
        u8 info = rb(r);
        if (info & 1) ru(r); if (info & 2) ru(r);
        if (rid == 27) { if (info & 32) ru(r); }
        else {
            if (rid == 26 && (info & 128)) ru(r);
            if (info & 64) ru(r); if (info & 32) ru(r);
            if (rid == 23) { ru(r); ru(r); } else if (rid != 26) ru(r);
        }
        if (info & 16) ru(r); if (info & 8) ru(r);
        if (info & 4) rd_rep(r, NULL, 1);
        break; }
    case 32: ru(r); rstr(r, &n); break;
    case 33: {
        u8 info = rb(r); ru(r);
        if (info & 1) ru(r); if (info & 2) ru(r);
        rstr(r, &n);
        if (info & 16) ru(r); if (info & 8) ru(r);
        if (info & 4) rd_rep(r, NULL, 1);
        break; }
    default: die("unknown record %d", rid);
    }
}
static int is_table_rid(u8 rid) { return (rid >= 3 && rid <= 12) || rid == 30 || rid == 31; }

/* ---------- 1 scan ---------- */
static Cell *new_cell(Ctx *c) {
    if (c->ncell == c->ccell) { c->ccell = c->ccell ? c->ccell * 2 : 1024; c->cells = xrealloc(c->cells, sizeof(Cell) * c->ccell); }
    Cell *x = &c->cells[c->ncell++]; memset(x, 0, sizeof *x); return x;
}
static void add_seg(Seg **v, u32 *n, int kind, u64 off, u64 clen, u64 ulen) {
    if ((*n & (*n + 1)) == 0) *v = xrealloc(*v, sizeof(Seg) * ((size_t)(*n + 1) * 2));
    Seg s = {kind, off, clen, ulen}; (*v)[(*n)++] = s;
}
static void scan_top(Ctx *c) {
    R r = {c->d, c->d + c->n};
    if (c->n < 14 || memcmp(c->d, "%SEMI-OASIS\r\n", 13)) die("not an OASIS file");
    r.p += 13;
    if (rb(&r) != 1) die("START record expected");
    u64 n; rstr(&r, &n);
    c->unit = rreal(&r);
    if (ru(&r) == 0) for (int k = 0; k < 12; k++) ru(&r);
    long cur = -1; u64 run = 0; int inrun = 0; long runowner = -2;
#define FLUSH(endp) do { if (inrun && (u64)(endp) > run) { if (runowner < 0) add_seg(&c->tabs, &c->ntab, 0, run, (u64)(endp) - run, (u64)(endp) - run); \
        else { Cell *q = &c->cells[runowner]; add_seg(&q->segs, &q->nseg, 0, run, (u64)(endp) - run, (u64)(endp) - run); q->usize += (u64)(endp) - run; } } inrun = 0; } while (0)
    while (r.p < r.e) {
        u64 s = (u64)(r.p - c->d);
        u8 rid = rb(&r);
        if (rid == 34) {
            FLUSH(s);
            u64 ct = ru(&r), un = ru(&r), cn = ru(&r);
            if (ct != 0) die("CBLOCK compression type %llu not supported", (unsigned long long)ct);
            if ((u64)(r.e - r.p) < cn) trunc_err();
            long owner = cur;
            if (cur >= 0) {
                u8 first; u64 take = cn < 4096 ? cn : 4096;
                if (inflate_raw(r.p, take, &first, 1, 1) == 1 && is_table_rid(first)) owner = cur = -1;
            }
            u64 off = (u64)(r.p - c->d);
            if (owner < 0) add_seg(&c->tabs, &c->ntab, 1, off, cn, un);
            else { Cell *q = &c->cells[owner]; add_seg(&q->segs, &q->nseg, 1, off, cn, un); q->usize += un; }
            r.p += cn;
        } else if (rid == 13 || rid == 14) {
            FLUSH(s);
            Cell *q = new_cell(c);
            if (rid == 13) { q->key_kind = 1; q->key_ref = ru(&r); }
            else { u64 ln; const u8 *nm = rstr(&r, &ln); q->key_kind = 2; q->name = xmalloc(ln + 1); memcpy(q->name, nm, ln); q->name[ln] = 0; }
            cur = (long)c->ncell - 1;
        } else if (rid == 2) { FLUSH(s); break; }
        else if (rid == 1) die("unexpected START record");
        else {
            if (is_table_rid(rid) && cur >= 0) { FLUSH(s); cur = -1; }
            if (!inrun || runowner != cur) { FLUSH(s); inrun = 1; run = s; runowner = cur; }
            skip_record(&r, rid);
        }
    }
#undef FLUSH
}

/* ---------- 2 name tables ---------- */
static void grow_str(Str **v, u64 *n, u64 need) {
    if (need > *n) { u64 old = *n, nn = need + need / 2 + 64; *v = xrealloc(*v, sizeof(Str) * nn); memset(*v + old, 0, sizeof(Str) * (nn - old)); *n = nn; }
}
static void read_tables(Ctx *c) {
    u64 nx_cell = 0, nx_prop = 0, nx_pstr = 0, hi_cell = 0, hi_pstr = 0;
    u64 cap_cell = 0, cap_pstr = 0, cap_pn = 0, nx_text = 0, cap_text = 0;
    for (u32 t = 0; t < c->ntab; t++) {
        Seg *sg = &c->tabs[t]; const u8 *b; u64 bn;
        if (sg->kind == 1) {
            u8 *buf = xmalloc(sg->ulen);
            bn = inflate_raw(c->d + sg->off, sg->clen, buf, sg->ulen, 0); b = buf;
            if (c->nkeep == c->ckeep) { c->ckeep = c->ckeep ? c->ckeep * 2 : 16; c->keep = xrealloc(c->keep, sizeof(u8 *) * c->ckeep); }
            c->keep[c->nkeep++] = buf;
        } else { b = c->d + sg->off; bn = sg->clen; }
        R r = {b, b + bn};
        while (r.p < r.e) {
            u8 rid = rb(&r); u64 ln; const u8 *s;
            if (rid == 3 || rid == 4) {
                s = rstr(&r, &ln); u64 ref = (rid == 4) ? ru(&r) : nx_cell++;
                grow_str(&c->cellname, &cap_cell, ref + 1); c->cellname[ref].s = s; c->cellname[ref].n = ln; if (ref + 1 > hi_cell) hi_cell = ref + 1;
            } else if (rid == 7 || rid == 8) {
                s = rstr(&r, &ln); u64 ref = (rid == 8) ? ru(&r) : nx_prop++;
                if (ref + 1 > cap_pn) { u64 nn = ref + ref / 2 + 64; c->prop_target = xrealloc(c->prop_target, nn); memset(c->prop_target + cap_pn, 0, nn - cap_pn); cap_pn = nn; }
                c->prop_target[ref] = (ln == 14 && !memcmp(s, "S_GDS_PROPERTY", 14));
                if (ref + 1 > c->nprop_target) c->nprop_target = ref + 1;
            } else if (rid == 9 || rid == 10) {
                s = rstr(&r, &ln); u64 ref = (rid == 10) ? ru(&r) : nx_pstr++;
                grow_str(&c->propstr, &cap_pstr, ref + 1); c->propstr[ref].s = s; c->propstr[ref].n = ln; if (ref + 1 > hi_pstr) hi_pstr = ref + 1;
            } else if (rid == 5 || rid == 6) {
                s = rstr(&r, &ln); u64 ref = (rid == 6) ? ru(&r) : nx_text++;
                grow_str(&c->textstr, &cap_text, ref + 1); c->textstr[ref].s = s; c->textstr[ref].n = ln; if (ref + 1 > c->ntextstr) c->ntextstr = ref + 1;
            } else skip_record(&r, rid);
        }
    }
    c->ncellname = hi_cell; c->npropstr = hi_pstr;
}

/* ---------- 3 decode ---------- */
static void cell_reserve_pl(Cell *q, u64 need) {
    if (q->npl + need > q->cpl) {
        u64 nc = q->cpl ? q->cpl * 2 : 64; while (nc < q->npl + need) nc *= 2;
        q->pl = xrealloc(q->pl, sizeof(Place) * nc); q->ckind = xrealloc(q->ckind, nc); q->cpl = nc;
    }
}
static u32 cell_str(Cell *q, const u8 *s, u64 n) {
    for (u32 k = q->nstr; k-- > 0;) if (q->strlen_[k] == n && !memcmp(q->strs[k], s, n)) return k;
    if (q->nstr == q->cstr) { q->cstr = q->cstr ? q->cstr * 2 : 8; q->strs = xrealloc(q->strs, sizeof(char *) * q->cstr); q->strlen_ = xrealloc(q->strlen_, sizeof(u32) * q->cstr); }
    q->strs[q->nstr] = xmalloc(n + 1); memcpy(q->strs[q->nstr], s, n); q->strs[q->nstr][n] = 0; q->strlen_[q->nstr] = (u32)n;
    return q->nstr++;
}
static inline void box_add(int *has, i64 *b, i64 x0, i64 y0, i64 x1, i64 y1) {
    if (!*has) { b[0] = x0; b[1] = y0; b[2] = x1; b[3] = y1; *has = 1; }
    else { if (x0 < b[0]) b[0] = x0; if (y0 < b[1]) b[1] = y0; if (x1 > b[2]) b[2] = x1; if (y1 > b[3]) b[3] = y1; }
}
static inline int sh_li(const Ctx *c, u64 gl, u64 gd) { for (int k = 0; k < c->nshl; k++) if (c->shl[k][0] == gl && c->shl[k][1] == gd) return k; return -1; }
static inline void sh_push(Cell *q, int li, i64 x0, i64 y0, i64 x1, i64 y1) {
    if (q->nsh == q->csh) { q->csh = q->csh ? q->csh * 2 : 64; q->sh = xrealloc(q->sh, sizeof(ShRaw) * q->csh); }
    ShRaw *s = &q->sh[q->nsh++]; s->b[0] = x0; s->b[1] = y0; s->b[2] = x1; s->b[3] = y1; s->li = (u32)li; s->pad = 0;
}
/* b = box relative to the record's x, y; rp = repetition or NULL */
static void sh_emit(Cell *q, int li, const i64 *b, i64 gx, i64 gy, const Rep *rp) {
    if (!rp || rp->kind == 0) { sh_push(q, li, gx + b[0], gy + b[1], gx + b[2], gy + b[3]); return; }
    if (rp->kind == 1) {
        for (u64 j = 0; j < rp->ny; j++) for (u64 i = 0; i < rp->nx; i++) {
            i64 x = gx + (i64)i * rp->ax + (i64)j * rp->bx, y = gy + (i64)i * rp->ay + (i64)j * rp->by;
            sh_push(q, li, x + b[0], y + b[1], x + b[2], y + b[3]);
        }
    } else for (u64 k = 0; k < rp->n; k++) sh_push(q, li, gx + rp->xs[k] + b[0], gy + rp->ys[k] + b[1], gx + rp->xs[k] + b[2], gy + rp->ys[k] + b[3]);
}
/* point list -> the points themselves (relative to the first point, which is not stored) */
static void rd_plist_pts(R *r, i64 **px, i64 **py, u64 *pn, u64 *pcap) {
    u64 t = ru(r), n = ru(r); i64 x = 0, y = 0;
    if (n > (u64)(r->e - r->p)) trunc_err();
    if (n > *pcap) { *pcap = n + 16; *px = xrealloc(*px, *pcap * 8); *py = xrealloc(*py, *pcap * 8); }
    *pn = n;
    if (t < 2) {
        int horiz = (t == 0);
        for (u64 k = 0; k < n; k++) { i64 v = rs(r); if (horiz) x += v; else y += v; horiz = !horiz; (*px)[k] = x; (*py)[k] = y; }
    } else if (t < 4) {
        for (u64 k = 0; k < n; k++) {
            u64 v = ru(r); int d; i64 m;
            if (t == 2) { d = v & 3; m = (i64)(v >> 2); } else { d = v & 7; m = (i64)(v >> 3); }
            x += DIRX[d] * m; y += DIRY[d] * m; (*px)[k] = x; (*py)[k] = y;
        }
    } else if (t < 6) {
        i64 ddx = 0, ddy = 0;
        for (u64 k = 0; k < n; k++) {
            i64 dx, dy; gdelta(r, &dx, &dy);
            if (t == 5) { ddx += dx; ddy += dy; dx = ddx; dy = ddy; }
            x += dx; y += dy; (*px)[k] = x; (*py)[k] = y;
        }
    } else die("point list type %llu", (unsigned long long)t);
}
/* box of a path relative to its first point. hw = half width, es / ee = extension at the start / end.
   Returns 1 when exact (every segment horizontal or vertical); with a slanted segment the box is an outer bound and 0 is returned. */
static int path_box(const i64 *px, const i64 *py, u64 n, i64 hw, i64 es, i64 ee, i64 *o) {
    u64 nseg = 0; int slant = 0; i64 qx = 0, qy = 0;
    for (u64 k = 0; k < n; k++) { if (px[k] != qx || py[k] != qy) { nseg++; if (px[k] != qx && py[k] != qy) slant = 1; } qx = px[k]; qy = py[k]; }
    if (!nseg) { o[0] = -(hw > es ? hw : es); o[1] = -hw; o[2] = hw > ee ? hw : ee; o[3] = hw; return 1; }
    if (slant) {
        i64 m = es > ee ? es : ee; if (m < 0) m = 0; m += 3 * hw;    /* a slanted end reaches (extension + half width); the tip of a corner at multiples of 45 degrees reaches about 2.6 half widths */
        i64 x0 = 0, y0 = 0, x1 = 0, y1 = 0;
        for (u64 k = 0; k < n; k++) { if (px[k] < x0) x0 = px[k]; if (px[k] > x1) x1 = px[k]; if (py[k] < y0) y0 = py[k]; if (py[k] > y1) y1 = py[k]; }
        o[0] = x0 - m; o[1] = y0 - m; o[2] = x1 + m; o[3] = y1 + m; return 0;
    }
    int has = 0; u64 si = 0; qx = qy = 0;
    for (u64 k = 0; k < n; k++) {
        i64 x = px[k], y = py[k];
        if (x == qx && y == qy) continue;
        i64 a = si == 0 ? es : hw, b = si == nseg - 1 ? ee : hw;     /* an inner corner is a square joint: each segment reaches half a width further */
        if (y == qy) { if (x > qx) box_add(&has, o, qx - a, qy - hw, x + b, qy + hw); else box_add(&has, o, x - b, qy - hw, qx + a, qy + hw); }
        else { if (y > qy) box_add(&has, o, qx - hw, qy - a, qx + hw, y + b); else box_add(&has, o, qx - hw, y - b, qx + hw, qy + a); }
        si++; qx = x; qy = y;
    }
    return 1;
}
/* ---------- real outlines and text (used by the connectivity check) ---------- */
static void gv_push(Cell *q, i64 x, i64 y) {
    if (q->ngv + 2 > q->cgv) { q->cgv = q->cgv ? q->cgv * 2 : 64; q->gv = xrealloc(q->gv, 8 * q->cgv); }
    q->gv[q->ngv++] = x; q->gv[q->ngv++] = y;
}
/* the shapes pushed since sh0 are not their box; b = their box relative to the record origin */
static OddRec *odd_new(Cell *q, u64 sh0, const i64 *b) {
    if (q->nodd == q->codd) { q->codd = q->codd ? q->codd * 2 : 16; q->odd = xrealloc(q->odd, sizeof(OddRec) * q->codd); }
    OddRec *o = &q->odd[q->nodd++]; o->sh0 = sh0; o->cnt = q->nsh - sh0; o->v0 = q->ngv / 2; o->p0 = (u32)q->ngp; o->np = 0; o->bx0 = b[0]; o->by0 = b[1];
    return o;
}
static void odd_poly(Cell *q, OddRec *o, const i64 *vx, const i64 *vy, u32 n) {
    for (u32 k = 0; k < n; k++) gv_push(q, vx[k], vy[k]);
    if (q->ngp == q->cgp) { q->cgp = q->cgp ? q->cgp * 2 : 16; q->gpn = xrealloc(q->gpn, 4 * q->cgp); }
    q->gpn[q->ngp++] = n; o->np++;
}
/* four vertices that are exactly the four corners of the box: the box is the outline */
static int poly_is_box(const i64 *vx, const i64 *vy, u64 n, const i64 *b) {
    if (n != 4) return 0;
    int seen = 0;
    for (int k = 0; k < 4; k++) {
        int cx = vx[k] == b[0] ? 0 : vx[k] == b[2] ? 1 : -1, cy = vy[k] == b[1] ? 0 : vy[k] == b[3] ? 1 : -1;
        if (cx < 0 || cy < 0) return 0;
        seen |= 1 << (cx * 2 + cy);
        if (b[0] == b[2] || b[1] == b[3]) return 0;
    }
    return seen == 15;
}
/* polygon point list -> every vertex, starting with (0,0). The two all-manhattan forms leave out the last vertex; it is added here. */
static void rd_plist_poly(R *r, i64 **px, i64 **py, u64 *pn, u64 *pcap) {
    u64 t = r->p < r->e ? *r->p : 9;
    rd_plist_pts(r, px, py, pn, pcap);
    u64 n = *pn;
    if (n + 2 > *pcap) { *pcap = n + 16; *px = xrealloc(*px, *pcap * 8); *py = xrealloc(*py, *pcap * 8); }
    memmove(*px + 1, *px, n * 8); memmove(*py + 1, *py, n * 8); (*px)[0] = 0; (*py)[0] = 0; n++;
    if (t < 2 && n > 1) {
        int last_vertical = (((n - 1) % 2 == 0) == (t == 0));
        if (last_vertical) { (*px)[n] = 0; (*py)[n] = (*py)[n - 1]; } else { (*px)[n] = (*px)[n - 1]; (*py)[n] = 0; }
        n++;
    }
    *pn = n;
}
/* a path whose segments are all horizontal or vertical -> one rectangle per segment (same arithmetic as path_box). Nothing is added for a slanted path. */
static void path_polys(Cell *q, OddRec *o, const i64 *px, const i64 *py, u64 n, i64 hw, i64 es, i64 ee) {
    u64 nseg = 0; i64 qx = 0, qy = 0;
    for (u64 k = 0; k < n; k++) { if (px[k] != qx || py[k] != qy) { nseg++; if (px[k] != qx && py[k] != qy) return; } qx = px[k]; qy = py[k]; }
    if (!nseg) return;
    u64 si = 0; qx = qy = 0;
    for (u64 k = 0; k < n; k++) {
        i64 x = px[k], y = py[k], b[4];
        if (x == qx && y == qy) continue;
        i64 a = si == 0 ? es : hw, e = si == nseg - 1 ? ee : hw;
        if (y == qy) { if (x > qx) { b[0] = qx - a; b[2] = x + e; } else { b[0] = x - e; b[2] = qx + a; } b[1] = qy - hw; b[3] = qy + hw; }
        else { if (y > qy) { b[1] = qy - a; b[3] = y + e; } else { b[1] = y - e; b[3] = qy + a; } b[0] = qx - hw; b[2] = qx + hw; }
        i64 vx[4] = {b[0], b[2], b[2], b[0]}, vy[4] = {b[1], b[1], b[3], b[3]};
        odd_poly(q, o, vx, vy, 4);
        si++; qx = x; qy = y;
    }
}
/* vertices of a CTRAPEZOID of type t (w, h already completed); 0 when the type is a plain rectangle */
static u32 ctrap_poly(u64 t, i64 w, i64 h, i64 *vx, i64 *vy) {
    u32 n = 0;
    switch (t) {
    case 0: n = 4; vx[0] = 0; vy[0] = 0; vx[1] = 0; vy[1] = h; vx[2] = w - h; vy[2] = h; vx[3] = w; vy[3] = 0; break;
    case 1: n = 4; vx[0] = 0; vy[0] = 0; vx[1] = 0; vy[1] = h; vx[2] = w; vy[2] = h; vx[3] = w - h; vy[3] = 0; break;
    case 2: n = 4; vx[0] = 0; vy[0] = 0; vx[1] = h; vy[1] = h; vx[2] = w; vy[2] = h; vx[3] = w; vy[3] = 0; break;
    case 3: n = 4; vx[0] = h; vy[0] = 0; vx[1] = 0; vy[1] = h; vx[2] = w; vy[2] = h; vx[3] = w; vy[3] = 0; break;
    case 4: n = 4; vx[0] = 0; vy[0] = 0; vx[1] = h; vy[1] = h; vx[2] = w - h; vy[2] = h; vx[3] = w; vy[3] = 0; break;
    case 5: n = 4; vx[0] = h; vy[0] = 0; vx[1] = 0; vy[1] = h; vx[2] = w; vy[2] = h; vx[3] = w - h; vy[3] = 0; break;
    case 6: n = 4; vx[0] = 0; vy[0] = 0; vx[1] = h; vy[1] = h; vx[2] = w; vy[2] = h; vx[3] = w - h; vy[3] = 0; break;
    case 7: n = 4; vx[0] = h; vy[0] = 0; vx[1] = 0; vy[1] = h; vx[2] = w - h; vy[2] = h; vx[3] = w; vy[3] = 0; break;
    case 8: n = 4; vx[0] = 0; vy[0] = 0; vx[1] = 0; vy[1] = h; vx[2] = w; vy[2] = h - w; vx[3] = w; vy[3] = 0; break;
    case 9: n = 4; vx[0] = 0; vy[0] = 0; vx[1] = 0; vy[1] = h - w; vx[2] = w; vy[2] = h; vx[3] = w; vy[3] = 0; break;
    case 10: n = 4; vx[0] = 0; vy[0] = 0; vx[1] = 0; vy[1] = h; vx[2] = w; vy[2] = h; vx[3] = w; vy[3] = w; break;
    case 11: n = 4; vx[0] = 0; vy[0] = w; vx[1] = 0; vy[1] = h; vx[2] = w; vy[2] = h; vx[3] = w; vy[3] = 0; break;
    case 12: n = 4; vx[0] = 0; vy[0] = 0; vx[1] = 0; vy[1] = h; vx[2] = w; vy[2] = h - w; vx[3] = w; vy[3] = w; break;
    case 13: n = 4; vx[0] = 0; vy[0] = w; vx[1] = 0; vy[1] = h - w; vx[2] = w; vy[2] = h; vx[3] = w; vy[3] = 0; break;
    case 14: n = 4; vx[0] = 0; vy[0] = 0; vx[1] = 0; vy[1] = h - w; vx[2] = w; vy[2] = h; vx[3] = w; vy[3] = w; break;
    case 15: n = 4; vx[0] = 0; vy[0] = w; vx[1] = 0; vy[1] = h; vx[2] = w; vy[2] = h - w; vx[3] = w; vy[3] = 0; break;
    case 16: n = 3; vx[0] = 0; vy[0] = 0; vx[1] = 0; vy[1] = w; vx[2] = w; vy[2] = 0; break;
    case 17: n = 3; vx[0] = 0; vy[0] = 0; vx[1] = 0; vy[1] = w; vx[2] = w; vy[2] = w; break;
    case 18: n = 3; vx[0] = 0; vy[0] = 0; vx[1] = w; vy[1] = w; vx[2] = w; vy[2] = 0; break;
    case 19: n = 3; vx[0] = 0; vy[0] = w; vx[1] = w; vy[1] = w; vx[2] = w; vy[2] = 0; break;
    case 20: n = 3; vx[0] = 0; vy[0] = 0; vx[1] = h; vy[1] = h; vx[2] = 2 * h; vy[2] = 0; break;
    case 21: n = 3; vx[0] = 0; vy[0] = h; vx[1] = 2 * h; vy[1] = h; vx[2] = h; vy[2] = 0; break;
    case 22: n = 3; vx[0] = 0; vy[0] = 0; vx[1] = 0; vy[1] = 2 * w; vx[2] = w; vy[2] = w; break;
    case 23: n = 3; vx[0] = 0; vy[0] = w; vx[1] = w; vy[1] = 2 * w; vx[2] = w; vy[2] = 0; break;
    default: break;
    }
    return n;
}
/* vertices of a TRAPEZOID; da, db = the two signed offsets */
static u32 trap_poly(int vertical, i64 w, i64 h, i64 da, i64 db, i64 *vx, i64 *vy) {
    i64 a0 = da > 0 ? da : 0, a1 = da < 0 ? da : 0, b0 = db > 0 ? db : 0, b1 = db < 0 ? db : 0;
    if (vertical) { vx[0] = 0; vy[0] = a0; vx[1] = 0; vy[1] = h + b1; vx[2] = w; vy[2] = h - b0; vx[3] = w; vy[3] = -a1; }
    else { vx[0] = a0; vy[0] = h; vx[1] = w + b1; vy[1] = h; vx[2] = w - b0; vy[2] = 0; vx[3] = -a1; vy[3] = 0; }
    return 4;
}
static void txt_push(Cell *q, int kind, u64 ref, const u8 *s, u64 n, u64 l, u64 t, i64 x, i64 y) {
    if (q->ntxt == q->ctxt) { q->ctxt = q->ctxt ? q->ctxt * 2 : 8; q->txt = xrealloc(q->txt, sizeof(TextRec) * q->ctxt); }
    TextRec *e = &q->txt[q->ntxt++]; memset(e, 0, sizeof *e); e->kind = kind; e->ref = ref; e->layer = (u32)l; e->type = (u32)t; e->x = x; e->y = y;
    if (kind == 2) { e->s = xmalloc(n + 1); memcpy(e->s, s, n); e->s[n] = 0; }
}
static void txt_emit(Cell *q, int kind, u64 ref, const u8 *s, u64 n, u64 l, u64 t, i64 x, i64 y, const Rep *rp) {
    if (!rp || rp->kind == 0) { txt_push(q, kind, ref, s, n, l, t, x, y); return; }
    if (rp->kind == 1) { for (u64 j = 0; j < rp->ny; j++) for (u64 i = 0; i < rp->nx; i++) txt_push(q, kind, ref, s, n, l, t, x + (i64)i * rp->ax + (i64)j * rp->bx, y + (i64)i * rp->ay + (i64)j * rp->by); }
    else for (u64 k = 0; k < rp->n; k++) txt_push(q, kind, ref, s, n, l, t, x + rp->xs[k], y + rp->ys[k]);
}
static void parse_cell(Ctx *c, Cell *q, const u8 *buf, u64 n) {
    R r = {buf, buf + n};
    int cell_kind = -1; u64 cell_ref = 0; u32 cell_str_i = 0;   /* cell of the current placement: -1 unset, 0 reference number, 1 string */
    i64 px = 0, py = 0; int rel = 0;
    Rep cur; memset(&cur, 0, sizeof cur);
    int pname_target = 1;                 /* before any property name is seen, treat it as matching (same as the Python version) */
    PVal pval; memset(&pval, 0, sizeof pval); int pval_set = 0;
    u64 last_a = 0, last_b = 0; int have_last = 0;
    u64 gl = (u64)-1, gd = (u64)-1; i64 gx = 0, gy = 0, gw = 0, gh = 0, tx = 0, ty = 0; i64 gpl[4] = {0, 0, 0, 0}; int have_gpl = 0;
    u64 L = (u64)c->layer, Dt = (u64)c->dtype;
    i64 hw = 0, es = 0, ee = 0, rad = 0; u64 ctype = 0; i64 *ptx = NULL, *pty = NULL; u64 pn = 0, pcap = 0; int have_pts = 0;
    i64 *gpx = NULL, *gpy = NULL; u64 gpn = 0, gpcap = 0;             /* polygon vertices (want_geo) */
    int tkind = 0; u64 tref = 0, tl = 0, tt = 0, tsn = 0; u8 *tsp = NULL; /* text string (number or copy), text layer and type: each is remembered */
    while (r.p < r.e) {
        u8 rid = rb(&r);
        if (rid == 17 || rid == 18) {
            u8 info = rb(&r); u64 ln;
            if (info & 128) {
                if (info & 64) { cell_kind = 0; cell_ref = ru(&r); }
                else { const u8 *s = rstr(&r, &ln); cell_kind = 1; cell_str_i = cell_str(q, s, ln); }
            }
            int ok = 1; u8 ori;
            if (rid == 17) ori = (u8)(((info >> 1) & 3) | ((info & 1) << 2));
            else {
                double mag = 1.0, ang = 0.0;
                if (info & 4) mag = rreal(&r);
                if (info & 2) ang = rreal(&r);
                double qv = ang / 90.0; i64 qi = (i64)qv;
                ok = (mag == 1.0 && qv == (double)qi);
                ori = (u8)((((qi % 4) + 4) % 4) | ((info & 1) << 2));
            }
            if (info & 32) { i64 v = rs(&r); if (rel) px += v; else px = v; }
            if (info & 16) { i64 v = rs(&r); if (rel) py += v; else py = v; }
            u64 a = q->npl;
            u32 child = (cell_kind == 1) ? cell_str_i : (u32)cell_ref; u8 ck = (u8)(cell_kind == 1);
            if (cell_kind == 0 && cell_ref >= NOCELL) die("cell reference number too large");
            if (cell_kind < 0) { child = NOCELL; ck = 2; }
            if (info & 8) {
                rd_rep(&r, &cur, 0);
                if (cur.kind == 0) { cur.kind = 1; cur.nx = cur.ny = 1; cur.ax = cur.ay = cur.bx = cur.by = 0; rep_range(&cur); }
                if (ok) {
                    if (cur.kind == 1) {
                        cell_reserve_pl(q, 1);
                        Place *p = &q->pl[q->npl]; memset(p, 0, sizeof *p); p->child = child; p->ori = ori; p->x = px; p->y = py;
                        if (cur.nx * cur.ny > 1) {
                            if (q->nrep == q->crep) { q->crep = q->crep ? q->crep * 2 : 8; q->reps = xrealloc(q->reps, sizeof(RepRec) * q->crep); }
                            RepRec rr = {cur.nx, cur.ny, cur.ax, cur.ay, cur.bx, cur.by}; q->reps[q->nrep++] = rr; p->rep = q->nrep;
                        }
                        q->ckind[q->npl++] = ck; q->nflat += cur.nx * cur.ny;
                    } else {
                        cell_reserve_pl(q, cur.n);
                        for (u64 k = 0; k < cur.n; k++) { Place *p = &q->pl[q->npl]; memset(p, 0, sizeof *p); p->child = child; p->ori = ori; p->x = px + cur.xs[k]; p->y = py + cur.ys[k]; q->ckind[q->npl++] = ck; }
                        q->nflat += cur.n;
                    }
                }
            } else if (ok) {
                cell_reserve_pl(q, 1);
                Place *p = &q->pl[q->npl]; memset(p, 0, sizeof *p); p->child = child; p->ori = ori; p->x = px; p->y = py; q->ckind[q->npl++] = ck; q->nflat++;
            }
            if (!ok) q->skipped++;
            last_a = a; last_b = q->npl; have_last = 1;
            continue;
        }
        if (rid == 28 || rid == 29) {
            if (rid == 28) {
                int nk, hv; u64 nr = 0, nn = 0; const u8 *ns = NULL; PVal v2; memset(&v2, 0, sizeof v2);
                rd_prop(&r, &nk, &nr, &ns, &nn, &hv, &v2);
                if (nk == 1) pname_target = (nr < c->nprop_target && c->prop_target[nr]);
                else if (nk == 2) pname_target = (nn == 14 && !memcmp(ns, "S_GDS_PROPERTY", 14));
                if (hv) { pval = v2; pval_set = 1; }
            }
            if (have_last && last_b > last_a && pname_target && pval_set && pval.kind) {
                if (q->nnv == q->cnv) { q->cnv = q->cnv ? q->cnv * 2 : 64; q->nv = xrealloc(q->nv, sizeof(NameVal) * q->cnv); }
                NameVal *nv = &q->nv[q->nnv]; memset(nv, 0, sizeof *nv);
                if (pval.kind == 1) { nv->kind = 1; nv->ref = pval.ref; }
                else {
                    char tmp[64]; const char *s; u64 ln;
                    if (pval.kind == 2) { s = (const char *)pval.s; ln = pval.n; }
                    else if (pval.kind == 3) { ln = (u64)snprintf(tmp, sizeof tmp, "%lld", (long long)pval.iv); s = tmp; }
                    else { ln = (u64)snprintf(tmp, sizeof tmp, "%.17g", pval.rv); s = tmp; }
                    nv->kind = 2; nv->s = xmalloc(ln + 1); memcpy(nv->s, s, ln); nv->s[ln] = 0; nv->n = ln;
                }
                q->nnv++;
                for (u64 k = last_a; k < last_b; k++) q->pl[k].name = q->nnv;
            }
            continue;
        }
        have_last = 0;
        if (rid == 20) {
            u8 info = rb(&r);
            if (info & 1) gl = ru(&r); if (info & 2) gd = ru(&r);
            if (info & 64) gw = (i64)ru(&r);
            if (info & 128) gh = gw; else if (info & 32) gh = (i64)ru(&r);
            if (info & 16) { i64 v = rs(&r); gx = rel ? gx + v : v; }
            if (info & 8) { i64 v = rs(&r); gy = rel ? gy + v : v; }
            int hasrep = 0;
            if (info & 4) { rd_rep(&r, &cur, 0); hasrep = (cur.kind != 0); }
            box_add(&q->has_ab, q->ab, gx, gy, gx + gw, gy + gh);
            if (c->nshl) { int li = sh_li(c, gl, gd); if (li >= 0) { i64 b[4] = {0, 0, gw, gh}; sh_emit(q, li, b, gx, gy, hasrep ? &cur : NULL); } }
            if (gl == L && gd == Dt) {
                if (hasrep) box_add(&q->has_bb, q->bb, gx + cur.lx0, gy + cur.ly0, gx + cur.lx1 + gw, gy + cur.ly1 + gh);
                else box_add(&q->has_bb, q->bb, gx, gy, gx + gw, gy + gh);
            }
        } else if (rid == 21) {
            u8 info = rb(&r);
            if (info & 1) gl = ru(&r); if (info & 2) gd = ru(&r);
            if (info & 32) {
                if (c->want_geo) {
                    rd_plist_poly(&r, &gpx, &gpy, &gpn, &gpcap);
                    gpl[0] = gpl[1] = gpl[2] = gpl[3] = 0;
                    for (u64 k = 0; k < gpn; k++) { if (gpx[k] < gpl[0]) gpl[0] = gpx[k]; if (gpx[k] > gpl[2]) gpl[2] = gpx[k]; if (gpy[k] < gpl[1]) gpl[1] = gpy[k]; if (gpy[k] > gpl[3]) gpl[3] = gpy[k]; }
                } else rd_plist(&r, gpl);
                have_gpl = 1;
            }
            if (info & 16) { i64 v = rs(&r); gx = rel ? gx + v : v; }
            if (info & 8) { i64 v = rs(&r); gy = rel ? gy + v : v; }
            int hasrep = 0;
            if (info & 4) { rd_rep(&r, &cur, 0); hasrep = (cur.kind != 0); }
            if (have_gpl) {
                box_add(&q->has_ab, q->ab, gx + gpl[0], gy + gpl[1], gx + gpl[2], gy + gpl[3]);
                if (c->nshl) {
                    int li = sh_li(c, gl, gd);
                    if (li >= 0) {
                        u64 s0 = q->nsh; sh_emit(q, li, gpl, gx, gy, hasrep ? &cur : NULL);
                        if (c->want_geo && !poly_is_box(gpx, gpy, gpn, gpl)) { OddRec *o = odd_new(q, s0, gpl); odd_poly(q, o, gpx, gpy, (u32)gpn); }
                    }
                }
                if (gl == L && gd == Dt) {
                    if (hasrep) box_add(&q->has_bb, q->bb, gx + cur.lx0 + gpl[0], gy + cur.ly0 + gpl[1], gx + cur.lx1 + gpl[2], gy + cur.ly1 + gpl[3]);
                    else box_add(&q->has_bb, q->bb, gx + gpl[0], gy + gpl[1], gx + gpl[2], gy + gpl[3]);
                }
            }
        } else if (rid == 22) {
            u8 info = rb(&r); i64 b[4];
            if (info & 1) gl = ru(&r); if (info & 2) gd = ru(&r);
            if (info & 64) hw = (i64)ru(&r);
            if (info & 128) {
                u8 e = rb(&r); int ss = (e >> 2) & 3, se = e & 3;
                if (ss == 1) es = 0; else if (ss == 2) es = hw; else if (ss == 3) es = rs(&r);
                if (se == 1) ee = 0; else if (se == 2) ee = hw; else if (se == 3) ee = rs(&r);
            }
            if (info & 32) { rd_plist_pts(&r, &ptx, &pty, &pn, &pcap); have_pts = 1; }
            if (info & 16) { i64 v = rs(&r); gx = rel ? gx + v : v; }
            if (info & 8) { i64 v = rs(&r); gy = rel ? gy + v : v; }
            int hasrep = 0;
            if (info & 4) { rd_rep(&r, &cur, 0); hasrep = (cur.kind != 0); }
            if (c->nshl && have_pts) {
                int li = sh_li(c, gl, gd);
                if (li >= 0) {
                    if (!path_box(ptx, pty, pn, hw, es, ee, b)) q->approx++;
                    u64 s0 = q->nsh; sh_emit(q, li, b, gx, gy, hasrep ? &cur : NULL);
                    if (c->want_geo && pn > 1) { OddRec *o = odd_new(q, s0, b); path_polys(q, o, ptx, pty, pn, hw, es, ee); }
                }
            }
        } else if (rid >= 23 && rid <= 27) {
            u8 info = rb(&r); i64 tda = 0, tdb = 0;
            if (info & 1) gl = ru(&r); if (info & 2) gd = ru(&r);
            if (rid == 27) { if (info & 32) rad = (i64)ru(&r); }
            else {
                if (rid == 26 && (info & 128)) ctype = ru(&r);
                if (info & 64) gw = (i64)ru(&r);
                if (info & 32) gh = (i64)ru(&r);
                if (rid == 23) { tda = rs(&r); tdb = rs(&r); } else if (rid == 24) tda = rs(&r); else if (rid == 25) tdb = rs(&r);
                /* these types give one side only; the other follows from the type and also becomes the remembered width / height */
                if (rid == 26 && ctype >= 16 && ctype != 24) { if (ctype == 20 || ctype == 21) gw = 2 * gh; else if (ctype == 22 || ctype == 23) gh = 2 * gw; else gh = gw; }
            }
            if (info & 16) { i64 v = rs(&r); gx = rel ? gx + v : v; }
            if (info & 8) { i64 v = rs(&r); gy = rel ? gy + v : v; }
            int hasrep = 0;
            if (info & 4) { rd_rep(&r, &cur, 0); hasrep = (cur.kind != 0); }
            if (c->nshl && (rid != 27 || rad > 0)) {
                int li = sh_li(c, gl, gd);
                if (li >= 0) {
                    i64 b[4] = {0, 0, gw, gh}; if (rid == 27) { b[0] = b[1] = -rad; b[2] = b[3] = rad; }
                    u64 s0 = q->nsh; sh_emit(q, li, b, gx, gy, hasrep ? &cur : NULL);
                    if (c->want_geo && rid != 27) {
                        i64 vx[4], vy[4]; u32 nv = rid == 26 ? ctrap_poly(ctype, gw, gh, vx, vy) : trap_poly((info & 128) != 0, gw, gh, tda, tdb, vx, vy);
                        if (nv && !poly_is_box(vx, vy, nv, b)) { OddRec *o = odd_new(q, s0, b); odd_poly(q, o, vx, vy, nv); }
                    }
                }
            }
        } else if (rid == 19) {
            u8 info = rb(&r); u64 ln;
            if (info & 64) {
                if (info & 32) { tkind = 1; tref = ru(&r); }
                else { const u8 *ts = rstr(&r, &ln); tkind = 2; if (c->want_text) { tsp = xrealloc(tsp, ln + 1); memcpy(tsp, ts, ln); tsn = ln; } }
            }
            if (info & 1) tl = ru(&r); if (info & 2) tt = ru(&r);
            if (info & 16) { i64 v = rs(&r); tx = rel ? tx + v : v; }
            if (info & 8) { i64 v = rs(&r); ty = rel ? ty + v : v; }
            int hasrep = 0;
            if (info & 4) { rd_rep(&r, &cur, 0); hasrep = (cur.kind != 0); }
            if (c->want_text && tkind) txt_emit(q, tkind, tref, tsp, tsn, tl, tt, tx, ty, hasrep ? &cur : NULL);
        } else if (rid == 15) rel = 0;
        else if (rid == 16) rel = 1;
        else if (rid == 0) { }
        else if (rid == 32) { u64 ln; ru(&r); rstr(&r, &ln); }
        else if (rid == 33) {
            u8 info = rb(&r); u64 ln; ru(&r);
            if (info & 1) gl = ru(&r); if (info & 2) gd = ru(&r);
            rstr(&r, &ln);
            if (info & 16) { i64 v = rs(&r); gx = rel ? gx + v : v; }
            if (info & 8) { i64 v = rs(&r); gy = rel ? gy + v : v; }
            if (info & 4) rd_rep(&r, &cur, 0);
        } else die("record %d inside cell content", rid);
    }
    (void)tx; (void)ty;
    free(cur.xs); free(cur.ys); free(ptx); free(pty); free(gpx); free(gpy); free(tsp);
}
#define BIG_CELL (32u << 20)
typedef struct { Ctx *c; u32 *order; struct { u32 cell, seg; } *blk; } Work;
static u64 seg_out_off(Cell *q, u32 si) { u64 o = 0; for (u32 k = 0; k < si; k++) o += q->segs[k].ulen; return o; }
static void task_inflate(void *vp, u64 i, int tid) {
    (void)tid; Work *w = vp; Cell *q = &w->c->cells[w->blk[i].cell]; Seg *s = &q->segs[w->blk[i].seg];
    u8 *dst = q->buf + seg_out_off(q, w->blk[i].seg);
    if (s->kind == 1) { if (inflate_raw(w->c->d + s->off, s->clen, dst, s->ulen, 0) != s->ulen) die("compressed block has the wrong length"); }
    else memcpy(dst, w->c->d + s->off, s->ulen);
}
static void task_cell(void *vp, u64 i, int tid) {
    (void)tid; Work *w = vp; Ctx *c = w->c; Cell *q = &c->cells[w->order[i]];
    if (q->nseg == 0) return;
    if (!q->buf) {
        if (q->nseg == 1 && q->segs[0].kind == 0) { parse_cell(c, q, c->d + q->segs[0].off, q->segs[0].ulen); return; }
        q->buf = xmalloc(q->usize); q->owns = 1;
        u64 o = 0;
        for (u32 k = 0; k < q->nseg; k++) {
            Seg *s = &q->segs[k];
            if (s->kind == 1) { if (inflate_raw(c->d + s->off, s->clen, q->buf + o, s->ulen, 0) != s->ulen) die("compressed block has the wrong length"); }
            else memcpy(q->buf + o, c->d + s->off, s->ulen);
            o += s->ulen;
        }
    }
    parse_cell(c, q, q->buf, q->usize);
    if (q->owns) { free(q->buf); q->buf = NULL; q->owns = 0; }
}
static Ctx *g_sort_ctx;
static int cmp_cell_desc(const void *a, const void *b) {
    u64 x = g_sort_ctx->cells[*(const u32 *)a].usize, y = g_sort_ctx->cells[*(const u32 *)b].usize;
    return x < y ? 1 : x > y ? -1 : 0;
}

/* ---------- link: turn references into cell indexes ---------- */
static u64 fnv(const char *s, u64 n) { u64 h = 1469598103934665603ull; for (u64 k = 0; k < n; k++) { h ^= (u8)s[k]; h *= 1099511628211ull; } return h; }
static u32 hash_find(Ctx *c, const char *s, u64 n) {
    u64 h = fnv(s, n) & c->hmask;
    for (;;) { u32 v = c->hash[h]; if (v == NOCELL) return NOCELL; if (strlen(c->cells[v].name) == n && !memcmp(c->cells[v].name, s, n)) return v; h = (h + 1) & c->hmask; }
}
static void hash_put(Ctx *c, u32 idx) {
    const char *s = c->cells[idx].name; u64 n = strlen(s), h = fnv(s, n) & c->hmask;
    for (;;) { u32 v = c->hash[h]; if (v == NOCELL) { c->hash[h] = idx; return; } if (!strcmp(c->cells[v].name, s)) return; h = (h + 1) & c->hmask; }
}
static void hash_build(Ctx *c, u64 want) {
    u64 cap = 64; while (cap < want * 2 + 16) cap *= 2;
    free(c->hash); c->hash = xmalloc(sizeof(u32) * cap); c->hmask = cap - 1;
    for (u64 k = 0; k < cap; k++) c->hash[k] = NOCELL;
    for (u32 k = 0; k < c->ncell; k++) hash_put(c, k);
}
static u32 ghost_cell(Ctx *c, const char *s, u64 n) {
    Cell *q = new_cell(c); q->ghost = 1; q->key_kind = 2; q->name = xmalloc(n + 1); memcpy(q->name, s, n); q->name[n] = 0;
    return c->ncell - 1;
}
static void link_cells(Ctx *c) {
    u32 real = c->ncell;
    /* name of every cell */
    for (u32 k = 0; k < real; k++) {
        Cell *q = &c->cells[k];
        if (q->key_kind == 1) {
            if (q->key_ref < c->ncellname && c->cellname[q->key_ref].s) { Str s = c->cellname[q->key_ref]; q->name = xmalloc(s.n + 1); memcpy(q->name, s.s, s.n); q->name[s.n] = 0; }
            else { char tmp[32]; snprintf(tmp, sizeof tmp, "#%llu", (unsigned long long)q->key_ref); q->name = strdup(tmp); }
        }
    }
    hash_build(c, (u64)real + c->ncellname + 1024);
    /* reference number -> cell: numbers in the name table are looked up by name; cells defined by number count too */
    c->nbyref = c->ncellname;
    for (u32 k = 0; k < real; k++) if (c->cells[k].key_kind == 1 && c->cells[k].key_ref + 1 > c->nbyref) c->nbyref = c->cells[k].key_ref + 1;
    c->byref = xmalloc(sizeof(u32) * (c->nbyref ? c->nbyref : 1));
    for (u64 k = 0; k < c->nbyref; k++) c->byref[k] = NOCELL;
    for (u32 k = 0; k < real; k++) if (c->cells[k].key_kind == 1 && c->byref[c->cells[k].key_ref] == NOCELL) c->byref[c->cells[k].key_ref] = k;
    for (u64 k = 0; k < c->ncellname; k++) if (c->byref[k] == NOCELL && c->cellname[k].s) c->byref[k] = hash_find(c, (const char *)c->cellname[k].s, c->cellname[k].n);
    /* placements */
    for (u32 k = 0; k < real; k++) {
        Cell *q = &c->cells[k];
        u32 *smap = NULL;
        if (q->nstr) { smap = xmalloc(sizeof(u32) * q->nstr); for (u32 s = 0; s < q->nstr; s++) smap[s] = NOCELL - 1; }
        for (u64 p = 0; p < q->npl; p++) {
            Place *pl = &q->pl[p]; u32 tgt = NOCELL;
            if (q->ckind[p] == 0) {
                u64 ref = pl->child;
                if (ref < c->nbyref) tgt = c->byref[ref];
                if (tgt == NOCELL) {
                    /* a cell without content: keep an empty cell under its name and reuse it for the same number */
                    char tmp[32]; const char *s; u64 n;
                    if (ref < c->ncellname && c->cellname[ref].s) { s = (const char *)c->cellname[ref].s; n = c->cellname[ref].n; }
                    else { n = (u64)snprintf(tmp, sizeof tmp, "#%llu", (unsigned long long)ref); s = tmp; }
                    tgt = hash_find(c, s, n);
                    if (tgt == NOCELL) { tgt = ghost_cell(c, s, n); q = &c->cells[k]; pl = &q->pl[p]; if ((u64)c->ncell * 2 > c->hmask) hash_build(c, (u64)c->ncell * 2); else hash_put(c, tgt); }
                    if (ref < c->nbyref) c->byref[ref] = tgt;
                }
            } else if (q->ckind[p] == 1) {
                u32 si = pl->child;
                if (smap[si] == NOCELL - 1) {
                    u32 t = hash_find(c, q->strs[si], q->strlen_[si]);
                    if (t == NOCELL) { t = ghost_cell(c, q->strs[si], q->strlen_[si]); q = &c->cells[k]; pl = &q->pl[p]; if ((u64)c->ncell * 2 > c->hmask) hash_build(c, (u64)c->ncell * 2); else hash_put(c, t); }
                    smap[si] = t;
                }
                tgt = smap[si];
            }
            pl->child = tgt;
        }
        free(smap); free(q->ckind); q->ckind = NULL;
    }
}

/* ---------- 4 boxes ---------- */
static void box_fwd(const i64 *b, i64 x, i64 y, int ori, i64 *o) {
    i64 a = b[0], bb = b[1], cc = b[2], d = b[3], t;
    if (ori & 4) { t = bb; bb = -d; d = -t; }
    int r = ori & 3;
    if (r == 1) { i64 na = -d, nb = a, nc = -bb, nd = cc; a = na; bb = nb; cc = nc; d = nd; }
    else if (r == 2) { i64 na = -cc, nb = -d, nc = -a, nd = -bb; a = na; bb = nb; cc = nc; d = nd; }
    else if (r == 3) { i64 na = bb, nb = -cc, nc = d, nd = -a; a = na; bb = nb; cc = nc; d = nd; }
    o[0] = a + x; o[1] = bb + y; o[2] = cc + x; o[3] = d + y;
}
static void pt_inv(i64 px, i64 py, i64 x, i64 y, int ori, i64 *ox, i64 *oy) {
    i64 dx = px - x, dy = py - y, t; int r = ori & 3;
    if (r == 1) { t = dx; dx = dy; dy = -t; }
    else if (r == 2) { dx = -dx; dy = -dy; }
    else if (r == 3) { t = dx; dx = -dy; dy = t; }
    if (ori & 4) dy = -dy;
    *ox = dx; *oy = dy;
}
/* box of one placement (including its array) in the parent cell coordinates */
static void place_box(Ctx *c, Cell *q, Place *p, i64 *o) {
    static const i64 zero[4] = {0, 0, 0, 0};
    const i64 *cb = (p->child == NOCELL) ? zero : c->cells[p->child].ext;
    box_fwd(cb, p->x, p->y, p->ori, o);
    if (p->rep) {
        RepRec *r = &q->reps[p->rep - 1];
        i64 x1 = (i64)(r->nx - 1) * r->ax, y1 = (i64)(r->nx - 1) * r->ay, x2 = (i64)(r->ny - 1) * r->bx, y2 = (i64)(r->ny - 1) * r->by;
        i64 lx0 = 0, lx1 = 0, ly0 = 0, ly1 = 0, xs[3] = {x1, x2, x1 + x2}, ys[3] = {y1, y2, y1 + y2};
        for (int k = 0; k < 3; k++) { if (xs[k] < lx0) lx0 = xs[k]; if (xs[k] > lx1) lx1 = xs[k]; if (ys[k] < ly0) ly0 = ys[k]; if (ys[k] > ly1) ly1 = ys[k]; }
        o[0] += lx0; o[1] += ly0; o[2] += lx1; o[3] += ly1;
    }
}
/* like place_box, for any box cb given in the child's coordinates */
static void place_box_of(Cell *q, Place *p, const i64 *cb, i64 *o) {
    box_fwd(cb, p->x, p->y, p->ori, o);
    if (p->rep) {
        RepRec *r = &q->reps[p->rep - 1];
        i64 x1 = (i64)(r->nx - 1) * r->ax, y1 = (i64)(r->nx - 1) * r->ay, x2 = (i64)(r->ny - 1) * r->bx, y2 = (i64)(r->ny - 1) * r->by;
        i64 lx0 = 0, lx1 = 0, ly0 = 0, ly1 = 0, xs[3] = {x1, x2, x1 + x2}, ys[3] = {y1, y2, y1 + y2};
        for (int k = 0; k < 3; k++) { if (xs[k] < lx0) lx0 = xs[k]; if (xs[k] > lx1) lx1 = xs[k]; if (ys[k] < ly0) ly0 = ys[k]; if (ys[k] > ly1) ly1 = ys[k]; }
        o[0] += lx0; o[1] += ly0; o[2] += lx1; o[3] += ly1;
    }
}
/* one cell: sort its shape boxes by layer and bucket */
/* Outline rows of one cell, in the order the shapes were written. A shape with a plain rectangle on exactly the same box is left out
   (together they are that box); several shapes with the same box become one row. */
typedef struct { u32 li, rec; u64 seq; i64 b[4], ox, oy; } OddE;
typedef struct { u32 li; i64 b[4]; } PlainB;
static int cmp_plainb(const void *a, const void *b) {
    const PlainB *x = a, *y = b; if (x->li != y->li) return x->li < y->li ? -1 : 1;
    for (int k = 0; k < 4; k++) if (x->b[k] != y->b[k]) return x->b[k] < y->b[k] ? -1 : 1;
    return 0;
}
static int cmp_odde(const void *a, const void *b) {
    const OddE *x = a, *y = b; if (x->li != y->li) return x->li < y->li ? -1 : 1;
    for (int k = 0; k < 4; k++) if (x->b[k] != y->b[k]) return x->b[k] < y->b[k] ? -1 : 1;
    return x->seq < y->seq ? -1 : x->seq > y->seq;
}
static int cmp_oddrow_first(const void *a, const void *b) { u64 x = ((const OddRow *)a)->cell, y = ((const OddRow *)b)->cell; return x < y ? -1 : x > y; }
static void ostr_add(Cell *q, const char *t, u64 n) {
    if (q->nostr + n + 1 > q->costr) { q->costr = (q->nostr + n + 1) * 2 + 64; q->ostr = xrealloc(q->ostr, q->costr); }
    memcpy(q->ostr + q->nostr, t, n); q->nostr += n;
}
static void odd_pack(Cell *q, u64 cellidx) {
    if (!q->nodd) return;
    u64 ne = 0; for (u64 k = 0; k < q->nodd; k++) ne += q->odd[k].cnt;
    if (!ne) return;
    OddE *e = xmalloc(sizeof(OddE) * ne); u8 haslay[MAXSHL]; memset(haslay, 0, sizeof haslay); u8 *isodd = xcalloc(q->nsh, 1); u64 n = 0;
    for (u64 k = 0; k < q->nodd; k++) for (u64 j = 0; j < q->odd[k].cnt; j++) {
        ShRaw *sh = &q->sh[q->odd[k].sh0 + j]; OddE *x = &e[n];
        x->li = sh->li; x->rec = (u32)k; x->seq = n; memcpy(x->b, sh->b, sizeof x->b); x->ox = sh->b[0] - q->odd[k].bx0; x->oy = sh->b[1] - q->odd[k].by0;
        haslay[sh->li] = 1; isodd[q->odd[k].sh0 + j] = 1; n++;
    }
    u64 np = 0; for (u64 k = 0; k < q->nsh; k++) if (!isodd[k] && haslay[q->sh[k].li]) np++;
    PlainB *pb = xmalloc(sizeof(PlainB) * (np ? np : 1)); np = 0;
    for (u64 k = 0; k < q->nsh; k++) if (!isodd[k] && haslay[q->sh[k].li]) { pb[np].li = q->sh[k].li; memcpy(pb[np].b, q->sh[k].b, sizeof pb[np].b); np++; }
    qsort(pb, np, sizeof(PlainB), cmp_plainb);
    u64 m = 0;
    for (u64 k = 0; k < ne; k++) { PlainB key; key.li = e[k].li; memcpy(key.b, e[k].b, sizeof key.b); if (!bsearch(&key, pb, np, sizeof(PlainB), cmp_plainb)) e[m++] = e[k]; }
    qsort(e, m, sizeof(OddE), cmp_odde);
    q->orow = xmalloc(sizeof(OddRow) * (m ? m : 1)); q->norow = 0;
    for (u64 k = 0; k < m;) {
        u64 j = k; int known = 1;
        while (j < m && e[j].li == e[k].li && !memcmp(e[j].b, e[k].b, sizeof e[k].b)) { if (q->odd[e[j].rec].np == 0) known = 0; j++; }
        OddRow *r = &q->orow[q->norow++]; r->cell = e[k].seq; r->li = e[k].li; memcpy(r->b, e[k].b, sizeof r->b); r->soff = q->nostr; r->slen = 0;     /* cell holds the order for now */
        if (known) {
            char tmp[64]; int first = 1; ostr_add(q, "[", 1);
            for (u64 z = k; z < j; z++) {
                OddRec *o = &q->odd[e[z].rec]; u64 v = o->v0;
                for (u32 p = 0; p < o->np; p++) {
                    u32 nv = q->gpn[o->p0 + p]; ostr_add(q, first ? "[" : ",[", first ? 1 : 2); first = 0;
                    for (u32 t = 0; t < nv; t++) { int w = snprintf(tmp, sizeof tmp, "%s[%lld,%lld]", t ? "," : "", (long long)(q->gv[2 * (v + t)] + e[z].ox), (long long)(q->gv[2 * (v + t) + 1] + e[z].oy)); ostr_add(q, tmp, (u64)w); }
                    ostr_add(q, "]", 1); v += nv;
                }
            }
            ostr_add(q, "]", 1); r->slen = q->nostr - r->soff;
        }
        k = j;
    }
    qsort(q->orow, q->norow, sizeof(OddRow), cmp_oddrow_first);
    for (u64 k = 0; k < q->norow; k++) q->orow[k].cell = cellidx;
    free(e); free(pb); free(isodd);
}
static void task_shidx(void *vp, u64 i, int tid) {
    (void)tid; Ctx *c = vp; Cell *q = &c->cells[i]; int nl = c->nshl;
    q->shc = xcalloc((size_t)nl, sizeof(ShCell));
    if (!q->nsh) return;
    odd_pack(q, i);
    i64 sum[MAXSHL]; memset(sum, 0, sizeof sum);
    for (u64 k = 0; k < q->nsh; k++) {
        ShRaw *s = &q->sh[k]; ShCell *x = &q->shc[s->li]; int has = (int)x->has_own;
        box_add(&has, x->own, s->b[0], s->b[1], s->b[2], s->b[3]); x->has_own = 1; x->n++;
        i64 w = s->b[2] - s->b[0], h = s->b[3] - s->b[1]; sum[s->li] += w > h ? w : h;
    }
    u64 s0 = 0, ngo = 0; u64 *cnt[MAXSHL], bigat[MAXSHL];
    for (int l = 0; l < nl; l++) {
        ShCell *x = &q->shc[l]; cnt[l] = NULL; bigat[l] = 0;
        if (!x->n) continue;
        u64 g = 1; while (g * g * 2 < x->n && g < 4096) g++;
        i64 w = x->own[2] - x->own[0] + 1, h = x->own[3] - x->own[1] + 1, side = w > h ? w : h;
        i64 tile = side / (i64)g + 1, avg = sum[l] / (i64)x->n; if (tile < avg) tile = avg;
        x->tile = tile; x->ox = x->own[0]; x->oy = x->own[1]; x->gnx = (u32)(w / tile + 1); x->gny = (u32)(h / tile + 1);
        x->s0 = s0; s0 += x->n; x->goff = ngo; ngo += (u64)x->gnx * x->gny + 1;
        cnt[l] = xcalloc((u64)x->gnx * x->gny + 1, sizeof(u64));
    }
    for (u64 k = 0; k < q->nsh; k++) {
        ShRaw *s = &q->sh[k]; ShCell *x = &q->shc[s->li];
        if (s->b[2] - s->b[0] > 4 * x->tile || s->b[3] - s->b[1] > 4 * x->tile) { x->nbig++; continue; }
        cnt[s->li][(u64)((s->b[1] - x->oy) / x->tile) * x->gnx + (u64)((s->b[0] - x->ox) / x->tile) + 1]++;
    }
    q->shb = xmalloc(sizeof(i64) * 4 * q->nsh); q->shgo = xmalloc(sizeof(u64) * ngo); q->nshgo = ngo;
    u64 *fill[MAXSHL];
    for (int l = 0; l < nl; l++) {
        ShCell *x = &q->shc[l]; fill[l] = NULL; if (!x->n) continue;
        u64 nb = (u64)x->gnx * x->gny;
        for (u64 k = 0; k < nb; k++) cnt[l][k + 1] += cnt[l][k];
        memcpy(q->shgo + x->goff, cnt[l], sizeof(u64) * (nb + 1));
        fill[l] = xmalloc(sizeof(u64) * (nb ? nb : 1)); memcpy(fill[l], cnt[l], sizeof(u64) * nb);
    }
    for (u64 k = 0; k < q->nsh; k++) {
        ShRaw *s = &q->sh[k]; ShCell *x = &q->shc[s->li]; u64 at;
        if (s->b[2] - s->b[0] > 4 * x->tile || s->b[3] - s->b[1] > 4 * x->tile) at = x->s0 + bigat[s->li]++;
        else at = x->s0 + x->nbig + fill[s->li][(u64)((s->b[1] - x->oy) / x->tile) * x->gnx + (u64)((s->b[0] - x->ox) / x->tile)]++;
        memcpy(q->shb + 4 * at, s->b, sizeof(i64) * 4);
    }
    for (int l = 0; l < nl; l++) { free(cnt[l]); free(fill[l]); }
    free(q->sh); q->sh = NULL;
}
/* bottom-up (children first): per layer, the box of everything in and below each cell, and the margin its children need */
static void shape_sub(Ctx *c, const u32 *order) {
    for (u32 k = 0; k < c->ncell; k++) {
        Cell *q = &c->cells[order[k]];
        for (int l = 0; l < c->nshl; l++) {
            ShCell *x = &q->shc[l]; int has = 0;
            if (x->has_own) { memcpy(x->sub, x->own, sizeof x->sub); has = 1; }
            for (u64 p = 0; p < q->npl; p++) {
                Place *pl = &q->pl[p]; if (pl->child == NOCELL) continue;
                Cell *ch = &c->cells[pl->child]; ShCell *cs = &ch->shc[l]; if (!cs->has_sub) continue;
                i64 b[4]; place_box_of(q, pl, cs->sub, b); box_add(&has, x->sub, b[0], b[1], b[2], b[3]);
                i64 m = ch->ext[0] - cs->sub[0]; if (ch->ext[1] - cs->sub[1] > m) m = ch->ext[1] - cs->sub[1];
                if (cs->sub[2] - ch->ext[2] > m) m = cs->sub[2] - ch->ext[2]; if (cs->sub[3] - ch->ext[3] > m) m = cs->sub[3] - ch->ext[3];
                if (m > x->margin) x->margin = m;
            }
            x->has_sub = (u32)has;
        }
    }
}
static void cell_extent(Ctx *c, Cell *q) {
    int hk = 0; i64 kid[4] = {0, 0, 0, 0};
    for (u64 p = 0; p < q->npl; p++) { i64 b[4]; place_box(c, q, &q->pl[p], b); box_add(&hk, kid, b[0], b[1], b[2], b[3]); }
    if (q->has_bb && hk) { q->ext[0] = q->bb[0] < kid[0] ? q->bb[0] : kid[0]; q->ext[1] = q->bb[1] < kid[1] ? q->bb[1] : kid[1]; q->ext[2] = q->bb[2] > kid[2] ? q->bb[2] : kid[2]; q->ext[3] = q->bb[3] > kid[3] ? q->bb[3] : kid[3]; q->src = 1; }
    else if (q->has_bb) { memcpy(q->ext, q->bb, sizeof q->ext); q->src = 1; }
    else if (hk) { memcpy(q->ext, kid, sizeof q->ext); q->src = 2; }
    else if (q->has_ab) { memcpy(q->ext, q->ab, sizeof q->ext); q->src = 3; }
    else { memset(q->ext, 0, sizeof q->ext); q->src = 0; }
}
/* Bottom-up order (children first). A cycle is an error. */
static u32 *topo_order(Ctx *c) {
    u32 n = c->ncell, no = 0;
    u32 *order = xmalloc(sizeof(u32) * (n ? n : 1)), *stack = xmalloc(sizeof(u32) * (n ? n : 1)); u64 *pos = xcalloc(n ? n : 1, sizeof(u64));
    for (u32 k = 0; k < n; k++) c->cells[k].state = 0;
    for (u32 s0 = 0; s0 < n; s0++) {
        if (c->cells[s0].state) continue;
        u32 sp = 0; stack[sp++] = s0; c->cells[s0].state = 1;
        while (sp) {
            u32 k = stack[sp - 1]; Cell *q = &c->cells[k]; int pushed = 0;
            while (pos[k] < q->npl) {
                u32 ch = q->pl[pos[k]++].child;
                if (ch == NOCELL) continue;
                if (c->cells[ch].state == 1) die("reference cycle through cell %s", c->cells[ch].name);
                if (c->cells[ch].state == 0) { c->cells[ch].state = 1; stack[sp++] = ch; pushed = 1; break; }
            }
            if (!pushed) { q->state = 2; order[no++] = k; sp--; }
        }
    }
    free(stack); free(pos);
    return order;
}

/* ---------- 5 index ---------- */
#define GRID_MIN 16
#define SPAN_MAX 16
static inline i64 fdiv(i64 a, i64 b) { i64 q = a / b; if ((a % b != 0) && ((a < 0) != (b < 0))) q--; return q; }
static void task_index(void *vp, u64 i, int tid) {
    (void)tid; Ctx *c = vp; Cell *q = &c->cells[i];
    if (q->npl < GRID_MIN) return;
    int hk = 0; i64 kb[4] = {0, 0, 0, 0};
    i64 *bx = xmalloc(sizeof(i64) * 4 * q->npl);
    for (u64 p = 0; p < q->npl; p++) { place_box(c, q, &q->pl[p], bx + 4 * p); box_add(&hk, kb, bx[4 * p], bx[4 * p + 1], bx[4 * p + 2], bx[4 * p + 3]); }
    u64 g = 1; while (g * g * 2 < q->npl && g < 8192) g++;
    i64 w = kb[2] - kb[0] + 1, h = kb[3] - kb[1] + 1, side = w > h ? w : h;
    i64 tile = side / (i64)g + 1;
    u32 gnx = (u32)(w / tile + 1), gny = (u32)(h / tile + 1);
    u64 nb = (u64)gnx * gny;
    u64 *cnt = xcalloc(nb + 1, sizeof(u64)); u64 nbig = 0;
    for (u64 p = 0; p < q->npl; p++) {
        i64 *b = bx + 4 * p; i64 cx0 = (b[0] - kb[0]) / tile, cy0 = (b[1] - kb[1]) / tile, cx1 = (b[2] - kb[0]) / tile, cy1 = (b[3] - kb[1]) / tile;
        if ((cx1 - cx0 + 1) * (cy1 - cy0 + 1) > SPAN_MAX) { nbig++; continue; }
        for (i64 yy = cy0; yy <= cy1; yy++) for (i64 xx = cx0; xx <= cx1; xx++) cnt[(u64)yy * gnx + (u64)xx + 1]++;
    }
    for (u64 k = 0; k < nb; k++) cnt[k + 1] += cnt[k];
    u64 tot = cnt[nb];
    u32 *ent = xmalloc(sizeof(u32) * (tot ? tot : 1)); u32 *big = xmalloc(sizeof(u32) * (nbig ? nbig : 1)); u64 *fill = xmalloc(sizeof(u64) * (nb ? nb : 1));
    memcpy(fill, cnt, sizeof(u64) * nb);
    u64 bi = 0;
    for (u64 p = 0; p < q->npl; p++) {
        i64 *b = bx + 4 * p; i64 cx0 = (b[0] - kb[0]) / tile, cy0 = (b[1] - kb[1]) / tile, cx1 = (b[2] - kb[0]) / tile, cy1 = (b[3] - kb[1]) / tile;
        if ((cx1 - cx0 + 1) * (cy1 - cy0 + 1) > SPAN_MAX) { big[bi++] = (u32)p; continue; }
        for (i64 yy = cy0; yy <= cy1; yy++) for (i64 xx = cx0; xx <= cx1; xx++) ent[fill[(u64)yy * gnx + (u64)xx]++] = (u32)p;
    }
    free(fill); free(bx);
    q->gx0 = kb[0]; q->gy0 = kb[1]; q->tile = tile; q->gnx = gnx; q->gny = gny; q->goff = cnt; q->gent = ent; q->ngent = tot; q->big = big; q->nbig = nbig;
}

/* ---------- output file ---------- */
#define MAGIC "TBLIDX\0\1"
typedef struct {
    char magic[8]; double unit; u64 ncell, nplace, nrep, top, nflat, skipped;
    u64 off_cell, off_place, off_rep, off_goff, off_gent, off_big, off_str, len_str, n_goff, n_gent, n_big;
    i64 layer, dtype; u64 reserved[8];
} Header;
typedef struct {
    u64 name; i64 x0, y0, x1, y1; u64 p0, np, nflat; i64 gx0, gy0, tile; u64 goff, gent, boff, nbig, r0; u32 gnx, gny, src, flags;
} CellRec;
static void wr(FILE *f, const void *p, size_t n) { if (n && fwrite(p, 1, n, f) != n) die("write failed: %s", strerror(errno)); }

typedef struct { char *s; u64 n, cap; } SBuf;
static u64 sb_add(SBuf *b, const char *s, u64 n) {
    if (b->n + n + 1 > b->cap) { b->cap = (b->n + n + 1) * 2 + 4096; b->s = xrealloc(b->s, b->cap); }
    u64 o = b->n; memcpy(b->s + o, s, n); b->s[o + n] = 0; b->n += n + 1; return o;
}

static int cmd_build(int argc, char **argv) {
    const char *in = NULL, *out = NULL, *top = NULL; int layer = 108, dtype = 0, jobs = 0;
    u64 shl[MAXSHL][2]; int nshl = 0; memset(shl, 0, sizeof shl);
    for (int k = 0; k < argc; k++) {
        if (!strcmp(argv[k], "--boundary") && k + 1 < argc) { char *e; layer = (int)strtol(argv[++k], &e, 10); dtype = 0; if (*e == '/' || *e == '.') dtype = (int)strtol(e + 1, &e, 10); if (*e) die("--boundary must look like 108/0"); }
        else if (!strcmp(argv[k], "--jobs") && k + 1 < argc) jobs = atoi(argv[++k]);
        else if (!strcmp(argv[k], "--top") && k + 1 < argc) top = argv[++k];
        else if (!strcmp(argv[k], "--shapes") && k + 1 < argc) {
            const char *t = argv[++k];
            while (*t) {
                char *e; if (*t < '0' || *t > '9') die("--shapes must look like 68/20,69/20");
                u64 l = strtoull(t, &e, 10), d = 0; if (*e == '/' || *e == '.') { if (e[1] < '0' || e[1] > '9') die("--shapes must look like 68/20,69/20"); d = strtoull(e + 1, &e, 10); }
                if (*e && *e != ',') die("--shapes must look like 68/20,69/20");
                int dup = 0; for (int j = 0; j < nshl; j++) if (shl[j][0] == l && shl[j][1] == d) dup = 1;
                if (!dup) { if (nshl == MAXSHL) die("--shapes takes at most %d layers", MAXSHL); shl[nshl][0] = l; shl[nshl][1] = d; nshl++; }
                t = *e ? e + 1 : e;
            }
        }
        else if (argv[k][0] == '-' && argv[k][1] == '-') die("unknown option %s", argv[k]);
        else if (!in) in = argv[k]; else if (!out) out = argv[k]; else die("too many arguments");
    }
    if (!in || !out) die("usage: table build LAYOUT.oas OUT.odb [--boundary 108/0] [--jobs N] [--top NAME] [--shapes 68/20,69/20]");
    if (jobs <= 0) { long nc = sysconf(_SC_NPROCESSORS_ONLN); jobs = nc > 0 ? (int)nc : 1; }
    g_jobs = jobs;
    double t0 = now();
    int fd = open(in, O_RDONLY); if (fd < 0) die("cannot open %s: %s", in, strerror(errno));
    struct stat sb; if (fstat(fd, &sb)) die("cannot stat %s", in);
    Ctx c; memset(&c, 0, sizeof c); c.n = (u64)sb.st_size; c.layer = layer; c.dtype = dtype;
    c.nshl = nshl; memcpy(c.shl, shl, sizeof shl); c.want_geo = nshl > 0;
    c.d = mmap(NULL, c.n ? c.n : 1, PROT_READ, MAP_PRIVATE, fd, 0); if (c.d == MAP_FAILED) die("cannot map %s: %s", in, strerror(errno));
    pthread_mutex_init(&c.mu, NULL);
    printf("+-- OASIS -> index (C, hierarchy kept, arrays kept, no merge) --\n| input    : %s (%.1f MB)\n| output   : %s\n| boundary : layer %d/%d\n| threads  : %d\n+--\n", in, c.n / 1e6, out, layer, dtype, jobs); fflush(stdout);
    scan_top(&c);
    double t1 = now(); printf(" [1/5] scan    %8.2fs   %u cells\n", t1 - t0, c.ncell); fflush(stdout);
    if (c.ncell == 0) die("no cells in file");
    read_tables(&c);
    double t2 = now(); printf(" [2/5] names   %8.2fs   %llu cell names, %llu strings\n", t2 - t1, (unsigned long long)c.ncellname, (unsigned long long)c.npropstr); fflush(stdout);
    /* decode: inflate the blocks of large cells in parallel first, then one task per cell */
    Work w; w.c = &c; u32 nreal = c.ncell;
    w.order = xmalloc(sizeof(u32) * nreal); for (u32 k = 0; k < nreal; k++) w.order[k] = k;
    g_sort_ctx = &c; qsort(w.order, nreal, sizeof(u32), cmp_cell_desc);
    u64 nblk = 0, total = 0, biggest = 0;
    for (u32 k = 0; k < nreal; k++) { Cell *q = &c.cells[k]; total += q->usize; if (q->usize > biggest) biggest = q->usize; if (q->usize >= BIG_CELL && q->nseg > 1) nblk += q->nseg; }
    w.blk = xmalloc((nblk ? nblk : 1) * sizeof *w.blk); nblk = 0;
    for (u32 k = 0; k < nreal; k++) { Cell *q = &c.cells[k]; if (q->usize >= BIG_CELL && q->nseg > 1) { q->buf = xmalloc(q->usize); q->owns = 1; for (u32 s = 0; s < q->nseg; s++) { w.blk[nblk].cell = k; w.blk[nblk].seg = s; nblk++; } } }
    par_for(nblk, task_inflate, &w);
    par_for(nreal, task_cell, &w);
    u64 nrec = 0, nflat_all = 0, skipped = 0;
    for (u32 k = 0; k < nreal; k++) { nrec += c.cells[k].npl; nflat_all += c.cells[k].nflat; skipped += c.cells[k].skipped; }
    double t3 = now(); printf(" [3/5] decode  %8.2fs   %.1f MB uncompressed (largest cell %.1f MB), %llu placement records\n", t3 - t2, total / 1e6, biggest / 1e6, (unsigned long long)nrec); fflush(stdout);
    link_cells(&c);
    u32 *order = topo_order(&c);
    for (u32 k = 0; k < c.ncell; k++) cell_extent(&c, &c.cells[order[k]]);
    /* top: the largest cell that no other cell places */
    u8 *used = xcalloc(c.ncell, 1);
    for (u32 k = 0; k < c.ncell; k++) for (u64 p = 0; p < c.cells[k].npl; p++) if (c.cells[k].pl[p].child != NOCELL) used[c.cells[k].pl[p].child] = 1;
    u32 topi = NOCELL, nroot = 0;
    if (top) { for (u32 k = 0; k < c.ncell; k++) if (!strcmp(c.cells[k].name, top)) { topi = k; break; } if (topi == NOCELL) die("top cell '%s' not found", top); }
    else { for (u32 k = 0; k < c.ncell; k++) if (!used[k] && !c.cells[k].ghost) { nroot++; if (topi == NOCELL || c.cells[k].usize > c.cells[topi].usize) topi = k; } if (topi == NOCELL) die("every cell is placed by another cell"); }
    /* number of instances if flattened */
    u64 *leaf = xcalloc(c.ncell, sizeof(u64));
    for (u32 k = 0; k < c.ncell; k++) {
        Cell *q = &c.cells[order[k]]; u64 s = 0;
        if (q->npl == 0) { leaf[order[k]] = 1; continue; }
        for (u64 p = 0; p < q->npl; p++) { Place *pl = &q->pl[p]; u64 m = pl->rep ? q->reps[pl->rep - 1].nx * q->reps[pl->rep - 1].ny : 1; s += m * (pl->child == NOCELL ? 1 : leaf[pl->child]); }
        leaf[order[k]] = s;
    }
    double t4 = now(); printf(" [4/5] boxes   %8.2fs   %u cells (%u without content)\n", t4 - t3, c.ncell, c.ncell - nreal); fflush(stdout);
    par_for(c.ncell, task_index, &c);
    ShHead sh; memset(&sh, 0, sizeof sh); u64 sh_off = 0, sh_bytes = 0, odd_rows = 0, odd_str = 0; u64 sh_per[MAXSHL]; memset(sh_per, 0, sizeof sh_per); double tsh = 0;
    if (c.nshl) {
        double ta = now();
        par_for(c.ncell, task_shidx, &c);
        shape_sub(&c, order);
        sh.nlayer = (u64)c.nshl;
        for (u32 k = 0; k < c.ncell; k++) {
            Cell *q = &c.cells[k]; sh.approx += q->approx;
            for (int l = 0; l < c.nshl; l++) { ShCell *x = &q->shc[l]; sh_per[l] += x->n; x->s0 += sh.nshape; x->goff += sh.ngoff; }
            sh.nshape += q->nsh; sh.ngoff += q->nshgo;
        }
        tsh = now() - ta;
    }
    /* write the file */
    FILE *f = fopen(out, "wb"); if (!f) die("cannot write %s: %s", out, strerror(errno));
    static char iobuf[1 << 22]; setvbuf(f, iobuf, _IOFBF, sizeof iobuf);
    Header h; memset(&h, 0, sizeof h); memcpy(h.magic, MAGIC, 8); h.unit = c.unit; h.ncell = c.ncell; h.top = topi; h.layer = layer; h.dtype = dtype; h.skipped = skipped; h.nflat = leaf[topi];
    SBuf sbuf; memset(&sbuf, 0, sizeof sbuf); sb_add(&sbuf, "", 0);
    u64 *pstr_off = xcalloc(c.npropstr ? c.npropstr : 1, sizeof(u64));
    CellRec *cr = xcalloc(c.ncell, sizeof(CellRec));
    u64 np = 0, nr = 0, ngo = 0, nge = 0, nbg = 0;
    for (u32 k = 0; k < c.ncell; k++) {
        Cell *q = &c.cells[k]; CellRec *x = &cr[k];
        x->name = sb_add(&sbuf, q->name, strlen(q->name)); x->x0 = q->ext[0]; x->y0 = q->ext[1]; x->x1 = q->ext[2]; x->y1 = q->ext[3];
        x->p0 = np; x->np = q->npl; x->nflat = q->nflat; x->r0 = nr; x->src = (u32)q->src; x->flags = q->ghost ? 1 : 0;
        x->gx0 = q->gx0; x->gy0 = q->gy0; x->tile = q->tile; x->gnx = q->gnx; x->gny = q->gny; x->goff = ngo; x->gent = nge; x->boff = nbg; x->nbig = q->nbig;
        np += q->npl; nr += q->nrep; if (q->gnx) { ngo += (u64)q->gnx * q->gny + 1; nge += q->ngent; nbg += q->nbig; }
        /* turn names into string-table offsets and array numbers into global ones */
        for (u64 p = 0; p < q->npl; p++) {
            Place *pl = &q->pl[p];
            if (pl->rep) pl->rep = (u32)(x->r0 + pl->rep);
        }
        for (u32 v = 0; v < q->nnv; v++) {
            NameVal *nv = &q->nv[v]; u64 off = 0;
            if (nv->kind == 1) { if (nv->ref < c.npropstr && c.propstr[nv->ref].s) { if (!pstr_off[nv->ref]) pstr_off[nv->ref] = sb_add(&sbuf, (const char *)c.propstr[nv->ref].s, c.propstr[nv->ref].n); off = pstr_off[nv->ref]; } }
            else off = sb_add(&sbuf, nv->s, nv->n);
            nv->ref = off;
        }
        for (u64 p = 0; p < q->npl; p++) { Place *pl = &q->pl[p]; if (pl->name) { u64 off = q->nv[pl->name - 1].ref; if (off > 0xFFFFFFFFull) die("string table larger than 4 GB"); pl->name = (u32)off; } }
    }
    if (nr > 0xFFFFFFFEull) die("too many array records");
    h.nplace = np; h.nrep = nr; h.n_goff = ngo; h.n_gent = nge; h.n_big = nbg;
    h.off_cell = sizeof(Header); h.off_place = h.off_cell + sizeof(CellRec) * (u64)c.ncell; h.off_rep = h.off_place + sizeof(Place) * np;
    h.off_goff = h.off_rep + sizeof(RepRec) * nr; h.off_gent = h.off_goff + 8 * ngo; h.off_big = h.off_gent + 4 * nge; h.off_str = h.off_big + 4 * nbg; h.len_str = sbuf.n;
    if (c.nshl) {
        u64 end = h.off_str + h.len_str; sh_off = (end + 7) & ~7ull;
        sh.off_lay = sh_off + sizeof(ShHead); sh.off_cell = sh.off_lay + 16 * sh.nlayer; sh.off_box = sh.off_cell + sizeof(ShCell) * (u64)c.ncell * sh.nlayer; sh.off_goff = sh.off_box + 32 * sh.nshape;
        sh_bytes = sh.off_goff + 8 * sh.ngoff - end; h.reserved[0] = sh_off;
        for (u32 k = 0; k < c.ncell; k++) { odd_rows += c.cells[k].norow; odd_str += c.cells[k].nostr; }
        h.reserved[1] = sh.off_goff + 8 * sh.ngoff; sh_bytes += 16 + sizeof(OddRow) * odd_rows + odd_str;      /* outline rows: count, string bytes, rows, strings */
    }
    wr(f, &h, sizeof h); wr(f, cr, sizeof(CellRec) * (size_t)c.ncell);
    for (u32 k = 0; k < c.ncell; k++) wr(f, c.cells[k].pl, sizeof(Place) * c.cells[k].npl);
    for (u32 k = 0; k < c.ncell; k++) wr(f, c.cells[k].reps, sizeof(RepRec) * c.cells[k].nrep);
    for (u32 k = 0; k < c.ncell; k++) if (c.cells[k].gnx) wr(f, c.cells[k].goff, 8 * ((size_t)c.cells[k].gnx * c.cells[k].gny + 1));
    for (u32 k = 0; k < c.ncell; k++) if (c.cells[k].gnx) wr(f, c.cells[k].gent, 4 * c.cells[k].ngent);
    for (u32 k = 0; k < c.ncell; k++) if (c.cells[k].gnx) wr(f, c.cells[k].big, 4 * c.cells[k].nbig);
    wr(f, sbuf.s, sbuf.n);
    if (c.nshl) {
        static const char zero8[8] = {0}; wr(f, zero8, (size_t)(sh_off - (h.off_str + h.len_str)));
        wr(f, &sh, sizeof sh); wr(f, c.shl, 16 * (size_t)sh.nlayer);
        for (u32 k = 0; k < c.ncell; k++) wr(f, c.cells[k].shc, sizeof(ShCell) * (size_t)sh.nlayer);
        for (u32 k = 0; k < c.ncell; k++) wr(f, c.cells[k].shb, 32 * (size_t)c.cells[k].nsh);
        for (u32 k = 0; k < c.ncell; k++) wr(f, c.cells[k].shgo, 8 * (size_t)c.cells[k].nshgo);
        wr(f, &odd_rows, 8); wr(f, &odd_str, 8);
        u64 so = 0;
        for (u32 k = 0; k < c.ncell; k++) { Cell *q = &c.cells[k]; for (u64 j = 0; j < q->norow; j++) q->orow[j].soff += so; wr(f, q->orow, sizeof(OddRow) * (size_t)q->norow); so += q->nostr; }
        for (u32 k = 0; k < c.ncell; k++) wr(f, c.cells[k].ostr, (size_t)c.cells[k].nostr);
    }
    if (fclose(f)) die("write failed: %s", strerror(errno));
    double t5 = now(); u64 osz = h.off_str + h.len_str + sh_bytes;
    printf(" [5/5] index   %8.2fs   wrote %.1f MB\n", t5 - t4, osz / 1e6);
    u32 nsrc[4] = {0, 0, 0, 0}; for (u32 k = 0; k < nreal; k++) nsrc[c.cells[k].src]++;
    printf("+-- done --\n| top cell          : %s\n| cells             : %u\n| placement records : %llu  (arrays kept as one record: %llu)\n| expanded rows     : %llu\n| if flattened      : %llu instances\n| output            : %s (%.1f MB)\n| time              : %.2fs total  (scan %.2f, names %.2f, decode %.2f, boxes %.2f, index+write %.2f)\n+--\n",
           c.cells[topi].name, c.ncell, (unsigned long long)np, (unsigned long long)nr, (unsigned long long)nflat_all, (unsigned long long)leaf[topi], out, osz / 1e6, t5 - t0, t1 - t0, t2 - t1, t3 - t2, t4 - t3, t5 - t4);
    if (c.nshl) {
        printf(" shapes stored (one box per shape), %.2fs to sort them:\n", tsh);
        for (int l = 0; l < c.nshl; l++) printf("   layer %llu/%llu : %llu shapes\n", (unsigned long long)c.shl[l][0], (unsigned long long)c.shl[l][1], (unsigned long long)sh_per[l]);
        if (sh.approx) printf(" ! %llu paths have a slanted segment: their box is the outer bound, not exact\n", (unsigned long long)sh.approx);
    }
    if (nroot > 1) printf(" ! %u cells are not placed by any other cell; using %s as top (give --top to choose)\n", nroot, c.cells[topi].name);
    if (skipped) printf(" ! %llu placements with magnification or non-90-degree angle were left out\n", (unsigned long long)skipped);
    if (nsrc[3] || nsrc[0]) printf(" ! %u cells have neither a shape on layer %d/%d nor placements: %u use the box of all their rectangles and polygons, %u are a point\n", nsrc[3] + nsrc[0], layer, dtype, nsrc[3], nsrc[0]);
    if (c.ncell > nreal) printf(" ! %u cells are named by placements but have no content in this file\n", c.ncell - nreal);
    return 0;
}

/* ---------- reading the output file ---------- */
typedef struct { const u8 *d; u64 n; const Header *h; const CellRec *cell; const Place *pl; const RepRec *rep; const u64 *goff; const u32 *gent, *big; const char *str; const ShHead *sh; const u64 *shlay; const ShCell *shc; const i64 *shbox; const u64 *shgoff; } Db;
static void db_open(Db *db, const char *path) {
    int fd = open(path, O_RDONLY); if (fd < 0) die("database not found: %s (run build first)", path);
    struct stat sb; if (fstat(fd, &sb)) die("cannot stat %s", path);
    db->n = (u64)sb.st_size; if (db->n < sizeof(Header)) die("%s is not a table index", path);
    db->d = mmap(NULL, db->n, PROT_READ, MAP_PRIVATE, fd, 0); if (db->d == MAP_FAILED) die("cannot map %s", path);
    db->h = (const Header *)db->d; if (memcmp(db->h->magic, MAGIC, 8)) die("%s is not a table index (or was written by another version)", path);
    if (db->h->off_str + db->h->len_str > db->n) die("%s is truncated", path);
    db->cell = (const CellRec *)(db->d + db->h->off_cell); db->pl = (const Place *)(db->d + db->h->off_place); db->rep = (const RepRec *)(db->d + db->h->off_rep);
    db->goff = (const u64 *)(db->d + db->h->off_goff); db->gent = (const u32 *)(db->d + db->h->off_gent); db->big = (const u32 *)(db->d + db->h->off_big); db->str = (const char *)(db->d + db->h->off_str);
    db->sh = NULL;
    if (db->h->reserved[0]) {
        u64 o = db->h->reserved[0]; if (o + sizeof(ShHead) > db->n) die("%s is truncated", path);
        db->sh = (const ShHead *)(db->d + o);
        if (db->sh->off_goff + 8 * db->sh->ngoff > db->n) die("%s is truncated", path);
        db->shlay = (const u64 *)(db->d + db->sh->off_lay); db->shc = (const ShCell *)(db->d + db->sh->off_cell);
        db->shbox = (const i64 *)(db->d + db->sh->off_box); db->shgoff = (const u64 *)(db->d + db->sh->off_goff);
    }
}
typedef struct { u32 child; int ori; i64 x, y; u32 name; } Link;
typedef struct { Db *db; Link chain[80]; int depth; u64 hits, limit; int only_leaf, stop; u64 *count; int shmode; u64 li; i64 rst[81][4]; } Q;
static void q_emit(Q *q, int leaf) {
    Db *db = q->db; Link *last = &q->chain[q->depth - 1];
    if (q->only_leaf && !leaf) return;
    if (q->limit && q->hits >= q->limit) { q->stop = 1; return; }
    q->hits++;
    if (q->count) { if (last->child != NOCELL) q->count[last->child]++; return; }
    static const i64 zero[4] = {0, 0, 0, 0}; i64 b[4], t[4];
    const CellRec *cc = last->child == NOCELL ? NULL : &db->cell[last->child];
    if (cc) { b[0] = cc->x0; b[1] = cc->y0; b[2] = cc->x1; b[3] = cc->y1; } else memcpy(b, zero, sizeof b);
    for (int k = q->depth - 1; k >= 0; k--) { box_fwd(b, q->chain[k].x, q->chain[k].y, q->chain[k].ori, t); memcpy(b, t, sizeof b); }
    for (int k = 0; k < q->depth; k++) { Link *l = &q->chain[k]; const char *cn = l->child == NOCELL ? "?" : db->str + db->cell[l->child].name; if (k) putchar('/'); if (l->name) fputs(db->str + l->name, stdout); else printf("<%s>", cn); }
    putchar('\t');
    for (int k = 0; k < q->depth; k++) { Link *l = &q->chain[k]; if (k) putchar('/'); fputs(l->child == NOCELL ? "?" : db->str + db->cell[l->child].name, stdout); }
    printf("\t%s\t%lld\t%lld\t%lld\t%lld\n", leaf ? "leaf" : "not-leaf", (long long)b[0], (long long)b[1], (long long)b[2], (long long)b[3]);
}
/* Queries work on a rectangle r = {x0, y0, x1, y1} in the coordinates of the current cell; a point is a rectangle of size 0. */
static u64 q_rec(Q *q, u32 ci, const i64 *r);
static void sh_hit(Q *q, const Place *p, i64 ex, i64 ey);
static void q_hit(Q *q, const Place *p, i64 ex, i64 ey, u64 *n, const i64 *r) {
    Db *db = q->db; (*n)++;
    if (q->depth >= 79 || q->stop) return;
    if (q->shmode) { sh_hit(q, p, ex, ey); return; }
    Link *l = &q->chain[q->depth++]; l->child = p->child; l->ori = p->ori; l->x = ex; l->y = ey; l->name = p->name;
    u64 deeper = 0; int haskids = (p->child != NOCELL && db->cell[p->child].np > 0);
    if (haskids) {
        i64 ax, ay, bx, by, cr[4];
        pt_inv(r[0], r[1], ex, ey, p->ori, &ax, &ay); pt_inv(r[2], r[3], ex, ey, p->ori, &bx, &by);
        cr[0] = ax < bx ? ax : bx; cr[1] = ay < by ? ay : by; cr[2] = ax > bx ? ax : bx; cr[3] = ay > by ? ay : by;
        deeper = q_rec(q, p->child, cr);
    }
    if (!deeper) q_emit(q, !haskids);
    q->depth--;
}
static void child_obox(Db *db, const Place *p, i64 *ob) {
    static const i64 zero[4] = {0, 0, 0, 0}; i64 cb[4];
    if (p->child == NOCELL) memcpy(cb, zero, sizeof cb); else { const CellRec *cc = &db->cell[p->child]; cb[0] = cc->x0; cb[1] = cc->y0; cb[2] = cc->x1; cb[3] = cc->y1; }
    box_fwd(cb, 0, 0, p->ori, ob);
}
static void q_place(Q *q, const Place *p, const i64 *r, u64 *n) {
    Db *db = q->db; i64 ob[4];
    if (q->stop) return;
    child_obox(db, p, ob);
    if (!p->rep) { if (r[2] >= p->x + ob[0] && r[0] <= p->x + ob[2] && r[3] >= p->y + ob[1] && r[1] <= p->y + ob[3]) q_hit(q, p, p->x, p->y, n, r); return; }
    const RepRec *rp = &db->rep[p->rep - 1];
    if (rp->ay == 0 && rp->bx == 0) {
        /* the two directions are independent: compute directly which elements can touch the rectangle */
        i64 i0 = 0, i1 = (i64)rp->nx - 1, j0 = 0, j1 = (i64)rp->ny - 1;
        i64 lo = r[0] - p->x - ob[2], hi = r[2] - p->x - ob[0];
        if (rp->ax > 0) { i64 a = -fdiv(-lo, rp->ax), b = fdiv(hi, rp->ax); if (a > i0) i0 = a; if (b < i1) i1 = b; }
        else if (rp->ax < 0) { i64 a = -fdiv(-hi, rp->ax), b = fdiv(lo, rp->ax); if (a > i0) i0 = a; if (b < i1) i1 = b; }
        else if (lo > 0 || hi < 0) return;
        lo = r[1] - p->y - ob[3]; hi = r[3] - p->y - ob[1];
        if (rp->by > 0) { i64 a = -fdiv(-lo, rp->by), b = fdiv(hi, rp->by); if (a > j0) j0 = a; if (b < j1) j1 = b; }
        else if (rp->by < 0) { i64 a = -fdiv(-hi, rp->by), b = fdiv(lo, rp->by); if (a > j0) j0 = a; if (b < j1) j1 = b; }
        else if (lo > 0 || hi < 0) return;
        for (i64 j = j0; j <= j1 && !q->stop; j++) for (i64 i = i0; i <= i1 && !q->stop; i++) q_hit(q, p, p->x + i * rp->ax, p->y + j * rp->by, n, r);
    } else {
        if (rp->nx * rp->ny > 50000000ull) { fprintf(stderr, "warning: a skewed array with %llu elements was not searched\n", (unsigned long long)(rp->nx * rp->ny)); return; }
        for (u64 j = 0; j < rp->ny && !q->stop; j++) for (u64 i = 0; i < rp->nx && !q->stop; i++) {
            i64 ex = p->x + (i64)i * rp->ax + (i64)j * rp->bx, ey = p->y + (i64)i * rp->ay + (i64)j * rp->by;
            if (r[2] >= ex + ob[0] && r[0] <= ex + ob[2] && r[3] >= ey + ob[1] && r[1] <= ey + ob[3]) q_hit(q, p, ex, ey, n, r);
        }
    }
}
static u64 q_rec(Q *q, u32 ci, const i64 *r) {
    Db *db = q->db; const CellRec *c = &db->cell[ci]; const Place *base = db->pl + c->p0; u64 n = 0;
    if (!c->gnx) { for (u64 k = 0; k < c->np && !q->stop; k++) q_place(q, base + k, r, &n); return n; }
    /* bucket range touched by the rectangle */
    i64 a0 = r[0] - c->gx0, b0 = r[1] - c->gy0, a1 = r[2] - c->gx0, b1 = r[3] - c->gy0;
    i64 gx0 = a0 < 0 ? 0 : a0 / c->tile, gy0 = b0 < 0 ? 0 : b0 / c->tile, gx1 = a1 < 0 ? -1 : a1 / c->tile, gy1 = b1 < 0 ? -1 : b1 / c->tile;
    if (gx1 >= (i64)c->gnx) gx1 = (i64)c->gnx - 1;
    if (gy1 >= (i64)c->gny) gy1 = (i64)c->gny - 1;
    u64 nb = (gx1 >= gx0 && gy1 >= gy0) ? (u64)(gx1 - gx0 + 1) * (u64)(gy1 - gy0 + 1) : 0;
    if (nb > c->np / 4 + 1) { for (u64 k = 0; k < c->np && !q->stop; k++) q_place(q, base + k, r, &n); return n; }   /* most of the cell: a plain scan is cheaper */
    for (u64 k = 0; k < c->nbig && !q->stop; k++) q_place(q, base + db->big[c->boff + k], r, &n);
    for (i64 gy = gy0; gy <= gy1 && !q->stop; gy++) for (i64 gx = gx0; gx <= gx1 && !q->stop; gx++) {
        const u64 *go = db->goff + c->goff + (u64)gy * c->gnx + (u64)gx;
        for (u64 k = go[0]; k < go[1] && !q->stop; k++) {
            const Place *p = base + db->gent[c->gent + k];
            if (nb > 1) {
                /* a placement listed in several buckets is taken only in the first bucket of its overlap with the query */
                i64 ob[4], x0, y0; child_obox(db, p, ob); x0 = p->x + ob[0]; y0 = p->y + ob[1];
                if (p->rep) { const RepRec *rp = &db->rep[p->rep - 1]; i64 xs[3] = {(i64)(rp->nx - 1) * rp->ax, (i64)(rp->ny - 1) * rp->bx, 0}, ys[3] = {(i64)(rp->nx - 1) * rp->ay, (i64)(rp->ny - 1) * rp->by, 0}, lx = 0, ly = 0; xs[2] = xs[0] + xs[1]; ys[2] = ys[0] + ys[1]; for (int t = 0; t < 3; t++) { if (xs[t] < lx) lx = xs[t]; if (ys[t] < ly) ly = ys[t]; } x0 += lx; y0 += ly; }
                i64 px0 = (x0 - c->gx0) / c->tile, py0 = (y0 - c->gy0) / c->tile;
                if (gx != (px0 > gx0 ? px0 : gx0) || gy != (py0 > gy0 ? py0 : gy0)) continue;
            }
            q_place(q, p, r, &n);
        }
    }
    return n;
}
/* ---------- shapes of one layer that touch a rectangle ---------- */
static i64 to_grid(double v, double unit, int um);
static void sh_rec(Q *q, u32 ci, const i64 *r);
/* a placement whose cell box touches the widened rectangle: go down only if the child's shapes can touch the real one */
static void sh_hit(Q *q, const Place *p, i64 ex, i64 ey) {
    Db *db = q->db; if (p->child == NOCELL) return;
    const ShCell *cs = &db->shc[(u64)p->child * db->sh->nlayer + q->li]; if (!cs->has_sub) return;
    const i64 *r = q->rst[q->depth]; i64 ax, ay, bx, by, cr[4];
    pt_inv(r[0], r[1], ex, ey, p->ori, &ax, &ay); pt_inv(r[2], r[3], ex, ey, p->ori, &bx, &by);
    cr[0] = ax < bx ? ax : bx; cr[1] = ay < by ? ay : by; cr[2] = ax > bx ? ax : bx; cr[3] = ay > by ? ay : by;
    if (cr[0] > cs->sub[2] || cr[2] < cs->sub[0] || cr[1] > cs->sub[3] || cr[3] < cs->sub[1]) return;
    Link *l = &q->chain[q->depth++]; l->child = p->child; l->ori = p->ori; l->x = ex; l->y = ey; l->name = p->name;
    sh_rec(q, p->child, cr);
    q->depth--;
}
static void sh_out(Q *q, u32 ci, const i64 *bx) {
    Db *db = q->db;
    if (q->limit && q->hits >= q->limit) { q->stop = 1; return; }
    q->hits++;
    if (q->count) { q->count[ci]++; return; }
    i64 b[4], t[4]; memcpy(b, bx, sizeof b);
    for (int k = q->depth - 1; k >= 0; k--) { box_fwd(b, q->chain[k].x, q->chain[k].y, q->chain[k].ori, t); memcpy(b, t, sizeof b); }
    printf("%llu/%llu\t%lld\t%lld\t%lld\t%lld\t%s\t", (unsigned long long)db->shlay[2 * q->li], (unsigned long long)db->shlay[2 * q->li + 1], (long long)b[0], (long long)b[1], (long long)b[2], (long long)b[3], db->str + db->cell[ci].name);
    for (int k = 0; k < q->depth; k++) { Link *l = &q->chain[k]; if (k) putchar('/'); if (l->name) fputs(db->str + l->name, stdout); else printf("<%s>", db->str + db->cell[l->child].name); }
    putchar('\n');
}
static void sh_rec(Q *q, u32 ci, const i64 *r) {
    Db *db = q->db; const ShCell *s = &db->shc[(u64)ci * db->sh->nlayer + q->li];
    memcpy(q->rst[q->depth], r, sizeof(i64) * 4);
    if (s->n && !(r[0] > s->own[2] || r[2] < s->own[0] || r[1] > s->own[3] || r[3] < s->own[1])) {
        const i64 *bx = db->shbox + 4 * s->s0;
        for (u64 k = 0; k < s->nbig && !q->stop; k++) { const i64 *b = bx + 4 * k; if (b[0] <= r[2] && b[2] >= r[0] && b[1] <= r[3] && b[3] >= r[1]) sh_out(q, ci, b); }
        const i64 *sb = bx + 4 * s->nbig; const u64 *go = db->shgoff + s->goff;
        /* a bucketed box is at most 4 tiles wide and is filed under its lower-left corner: look 4 buckets further left and down */
        i64 gx0 = fdiv(r[0] - s->ox, s->tile) - 4, gy0 = fdiv(r[1] - s->oy, s->tile) - 4, gx1 = fdiv(r[2] - s->ox, s->tile), gy1 = fdiv(r[3] - s->oy, s->tile);
        if (gx0 < 0) gx0 = 0; if (gy0 < 0) gy0 = 0; if (gx1 >= (i64)s->gnx) gx1 = (i64)s->gnx - 1; if (gy1 >= (i64)s->gny) gy1 = (i64)s->gny - 1;
        for (i64 gy = gy0; gy <= gy1 && !q->stop; gy++) {
            const u64 *row = go + (u64)gy * s->gnx;
            for (u64 k = row[gx0]; k < row[gx1 + 1] && !q->stop; k++) { const i64 *b = sb + 4 * k; if (b[0] <= r[2] && b[2] >= r[0] && b[1] <= r[3] && b[3] >= r[1]) sh_out(q, ci, b); }
        }
    }
    if (!s->has_sub || q->stop || !db->cell[ci].np) return;
    i64 w[4] = {r[0] - s->margin, r[1] - s->margin, r[2] + s->margin, r[3] + s->margin};    /* a child's shapes may reach outside its cell box */
    q_rec(q, ci, w);
}
static void print_counts(Q *q);
/* shapes OUT X0 Y0 X1 Y1 [--layer L/D] [--um] [--count] [--limit N] */
static int cmd_shapes(int argc, char **argv) {
    const char *path = NULL, *lay = NULL; double v[4] = {0, 0, 0, 0}; int um = 0, na = 0, count = 0; u64 limit = 0;
    for (int k = 0; k < argc; k++) {
        if (!strcmp(argv[k], "--um")) um = 1; else if (!strcmp(argv[k], "--count")) count = 1;
        else if (!strcmp(argv[k], "--limit") && k + 1 < argc) limit = strtoull(argv[++k], NULL, 10);
        else if (!strcmp(argv[k], "--layer") && k + 1 < argc) lay = argv[++k];
        else if (!path) path = argv[k]; else if (na < 4) v[na++] = atof(argv[k]); else die("too many arguments");
    }
    if (!path || na != 4) die("usage: shapes OUT X0 Y0 X1 Y1 [--layer L/D] [--um] [--count] [--limit N]");
    Db db; db_open(&db, path);
    if (!db.sh) die("%s has no shapes: build it with --shapes LAYER/DATATYPE", path);
    u64 li = 0;
    if (lay) {
        char *e; u64 l = strtoull(lay, &e, 10), d = 0; if (*e == '/' || *e == '.') d = strtoull(e + 1, &e, 10);
        if (*e || lay[0] < '0' || lay[0] > '9') die("--layer must look like 68/20");
        for (li = 0; li < db.sh->nlayer; li++) if (db.shlay[2 * li] == l && db.shlay[2 * li + 1] == d) break;
        if (li == db.sh->nlayer) die("layer %llu/%llu was not stored in %s", (unsigned long long)l, (unsigned long long)d, path);
    } else if (db.sh->nlayer != 1) die("several layers are stored: pick one with --layer");
    static char obuf[1 << 20]; setvbuf(stdout, obuf, _IOFBF, sizeof obuf);
    i64 r[4], a = to_grid(v[0], db.h->unit, um), b = to_grid(v[1], db.h->unit, um), c = to_grid(v[2], db.h->unit, um), d = to_grid(v[3], db.h->unit, um);
    r[0] = a < c ? a : c; r[1] = b < d ? b : d; r[2] = a > c ? a : c; r[3] = b > d ? b : d;
    Q *q = xcalloc(1, sizeof(Q)); q->db = &db; q->limit = limit; q->shmode = 1; q->li = li;
    if (count) q->count = xcalloc(db.h->ncell ? db.h->ncell : 1, sizeof(u64));
    sh_rec(q, (u32)db.h->top, r);
    if (count) print_counts(q);
    return 0;
}
static i64 to_grid(double v, double unit, int um) { if (!um) return (i64)v; double a = v * unit; return (i64)(a < 0 ? a - 0.5 : a + 0.5); }
static void print_counts(Q *q) {
    Db *db = q->db; u64 tot = 0;
    for (u64 k = 0; k < db->h->ncell; k++) if (q->count[k]) { printf("%llu\t%s\n", (unsigned long long)q->count[k], db->str + db->cell[k].name); tot += q->count[k]; }
    printf("%llu\t(total)\n", (unsigned long long)tot);
}
/* at X Y; region X0 Y0 X1 Y1; flat. Options: --um, --count (counts per cell instead of one line per hit), --limit N, --leaf */
static int cmd_query(int argc, char **argv, int kind) {
    const char *path = NULL; double v[4] = {0, 0, 0, 0}; int um = 0, na = 0, count = 0, leaf = (kind == 2); u64 limit = 0; int need = kind == 0 ? 2 : kind == 1 ? 4 : 0;
    for (int k = 0; k < argc; k++) {
        if (!strcmp(argv[k], "--um")) um = 1; else if (!strcmp(argv[k], "--plain")) { } else if (!strcmp(argv[k], "--count")) count = 1; else if (!strcmp(argv[k], "--leaf")) leaf = 1;
        else if (!strcmp(argv[k], "--limit") && k + 1 < argc) limit = strtoull(argv[++k], NULL, 10);
        else if (!path) path = argv[k]; else if (na < need) v[na++] = atof(argv[k]); else die("too many arguments");
    }
    if (!path || na != need) die(kind == 0 ? "usage: table at OUT.odb X Y [--um]" : kind == 1 ? "usage: table region OUT.odb X0 Y0 X1 Y1 [--um] [--leaf] [--count] [--limit N]" : "usage: table flat OUT.odb [--count] [--limit N]");
    Db db; db_open(&db, path);
    static char obuf[1 << 20]; setvbuf(stdout, obuf, _IOFBF, sizeof obuf);
    i64 r[4]; const CellRec *t = &db.cell[db.h->top];
    if (kind == 0) { r[0] = r[2] = to_grid(v[0], db.h->unit, um); r[1] = r[3] = to_grid(v[1], db.h->unit, um); }
    else if (kind == 1) { i64 a = to_grid(v[0], db.h->unit, um), b = to_grid(v[1], db.h->unit, um), c = to_grid(v[2], db.h->unit, um), d = to_grid(v[3], db.h->unit, um); r[0] = a < c ? a : c; r[1] = b < d ? b : d; r[2] = a > c ? a : c; r[3] = b > d ? b : d; }
    else { r[0] = t->x0; r[1] = t->y0; r[2] = t->x1; r[3] = t->y1; }
    Q q; memset(&q, 0, sizeof q); q.db = &db; q.limit = limit; q.only_leaf = leaf;
    if (count) q.count = xcalloc(db.h->ncell ? db.h->ncell : 1, sizeof(u64));
    q_rec(&q, (u32)db.h->top, r);
    if (count) print_counts(&q);
    return 0;
}
static int cmd_dump(int argc, char **argv) {
    if (argc < 1) die("usage: table dump OUT.odb");
    Db db; db_open(&db, argv[0]);
    static char obuf[1 << 22]; setvbuf(stdout, obuf, _IOFBF, sizeof obuf);
    printf("TOP\t%s\n", db.str + db.cell[db.h->top].name);
    for (u64 k = 0; k < db.h->ncell; k++) {
        const CellRec *c = &db.cell[k]; const char *pn = db.str + c->name;
        printf("C\t%s\t%lld,%lld,%lld,%lld\t%u\t%llu\n", pn, (long long)c->x0, (long long)c->y0, (long long)c->x1, (long long)c->y1, c->src, (unsigned long long)c->nflat);
        for (u64 p = 0; p < c->np; p++) {
            const Place *pl = &db.pl[c->p0 + p]; const char *cn = pl->child == NOCELL ? "?" : db.str + db.cell[pl->child].name; const char *nm = pl->name ? db.str + pl->name : "";
            if (!pl->rep) printf("P\t%s\t%s\t%lld\t%lld\t%d\t%s\n", pn, cn, (long long)pl->x, (long long)pl->y, pl->ori, nm);
            else { const RepRec *r = &db.rep[pl->rep - 1]; for (u64 j = 0; j < r->ny; j++) for (u64 i = 0; i < r->nx; i++) printf("P\t%s\t%s\t%lld\t%lld\t%d\t%s\n", pn, cn, (long long)(pl->x + (i64)i * r->ax + (i64)j * r->bx), (long long)(pl->y + (i64)i * r->ay + (i64)j * r->by), pl->ori, nm); }
        }
    }
    return 0;
}
static int cmd_info(int argc, char **argv) {
    if (argc < 1) die("usage: table info OUT.odb");
    Db db; db_open(&db, argv[0]); const Header *h = db.h;
    printf("top %s\ncells %llu\nplacement_records %llu\narray_records %llu\nflat_instances %llu\nskipped %llu\ngrid_per_um %g\nboundary %lld/%lld\nbytes %llu\n", db.str + db.cell[h->top].name, (unsigned long long)h->ncell, (unsigned long long)h->nplace, (unsigned long long)h->nrep,
           (unsigned long long)h->nflat, (unsigned long long)h->skipped, h->unit, (long long)h->layer, (long long)h->dtype, (unsigned long long)db.n);
    if (db.sh) { printf("shapes"); for (u64 l = 0; l < db.sh->nlayer; l++) printf(" %llu/%llu", (unsigned long long)db.shlay[2 * l], (unsigned long long)db.shlay[2 * l + 1]); printf("\nshape_boxes %llu\n", (unsigned long long)db.sh->nshape); }
    return 0;
}
/* ---------- convert to SQLite (same tables as table.py in merge mode) ---------- */
#ifdef WITH_SQLITE
static void sq(sqlite3 *d, const char *sql) { char *e = NULL; if (sqlite3_exec(d, sql, NULL, NULL, &e) != SQLITE_OK) die("sqlite: %s", e ? e : "?"); }
static int cmp_i64(const void *a, const void *b) { i64 x = *(const i64 *)a, y = *(const i64 *)b; return x < y ? -1 : x > y ? 1 : 0; }
typedef struct { i64 dim; u32 child; } DimC;
static int cmp_dim(const void *a, const void *b) { i64 x = ((const DimC *)a)->dim, y = ((const DimC *)b)->dim; return x < y ? -1 : x > y ? 1 : 0; }
static int cmd_export(int argc, char **argv) {
    if (argc < 2) die("usage: table export OUT.odb OUT.db");
    double t0 = now();
    Db db; db_open(&db, argv[0]); const Header *h = db.h;
    remove(argv[1]);
    sqlite3 *d; if (sqlite3_open(argv[1], &d) != SQLITE_OK) die("cannot create %s", argv[1]);
    sq(d, "pragma journal_mode=off; pragma synchronous=off; pragma page_size=65536; pragma cache_size=-1000000;"
          "create table cell(id integer primary key, name text, x0 int, y0 int, x1 int, y1 int, box_src int, n_place int, tile int, ox int, oy int);"
          "create table place(id integer primary key, parent int, child int, x int, y int, ori int, name text, x0 int, y0 int, x1 int, y1 int, tile int);"
          "create table meta(key text primary key, value); begin");
    sqlite3_stmt *ic, *ip;
    if (sqlite3_prepare_v2(d, "insert into cell values(?,?,?,?,?,?,?,?,?,?,?)", -1, &ic, NULL) != SQLITE_OK) die("sqlite: %s", sqlite3_errmsg(d));
    if (sqlite3_prepare_v2(d, "insert into place(parent,child,x,y,ori,name,x0,y0,x1,y1,tile) values(?,?,?,?,?,?,?,?,?,?,?)", -1, &ip, NULL) != SQLITE_OK) die("sqlite: %s", sqlite3_errmsg(d));
    u64 nc = h->ncell, rows = 0;
    u64 *cnt = xcalloc(nc ? nc : 1, sizeof(u64)); DimC *touched = xmalloc(sizeof(DimC) * (nc ? nc : 1));
    static const i64 zero[4] = {0, 0, 0, 0};
    for (u64 k = 0; k < nc; k++) {
        const CellRec *c = &db.cell[k]; const Place *base = db.pl + c->p0;
        /* tile size and origin: same algorithm as the Python version (covers 99.9% of the rows), so its "at" can query this file directly */
        i64 T = 256, ox = 0, oy = 0;
        if (c->np) {
            u64 nt = 0, total = 0; int he = 0; i64 e[4] = {0, 0, 0, 0}, maxdim = 0;
            for (u64 p = 0; p < c->np; p++) {
                const Place *pl = &base[p]; u64 m = 1; i64 lx0 = 0, ly0 = 0, lx1 = 0, ly1 = 0;
                if (pl->rep) {
                    const RepRec *r = &db.rep[pl->rep - 1]; m = r->nx * r->ny;
                    i64 xs[3] = {(i64)(r->nx - 1) * r->ax, (i64)(r->ny - 1) * r->bx, 0}, ys[3] = {(i64)(r->nx - 1) * r->ay, (i64)(r->ny - 1) * r->by, 0}; xs[2] = xs[0] + xs[1]; ys[2] = ys[0] + ys[1];
                    for (int q = 0; q < 3; q++) { if (xs[q] < lx0) lx0 = xs[q]; if (xs[q] > lx1) lx1 = xs[q]; if (ys[q] < ly0) ly0 = ys[q]; if (ys[q] > ly1) ly1 = ys[q]; }
                }
                box_add(&he, e, pl->x + lx0, pl->y + ly0, pl->x + lx1, pl->y + ly1);
                total += m;
                if (pl->child != NOCELL) { if (!cnt[pl->child]) touched[nt++].child = pl->child; cnt[pl->child] += m; }
            }
            for (u64 q = 0; q < nt; q++) { const CellRec *cc = &db.cell[touched[q].child]; i64 w = cc->x1 - cc->x0, hh = cc->y1 - cc->y0; touched[q].dim = w > hh ? w : hh; if (touched[q].dim > maxdim) maxdim = touched[q].dim; }
            qsort(touched, nt, sizeof(DimC), cmp_dim);
            u64 acc = 0;
            for (u64 q = 0; q < nt; q++) {
                if (total && (double)acc >= 0.999 * (double)total) break;
                acc += cnt[touched[q].child];
                while (T < touched[q].dim) T *= 2;
            }
            for (u64 q = 0; q < nt; q++) cnt[touched[q].child] = 0;
            ox = e[0] - maxdim - T; oy = e[1] - maxdim - T;
        }
        sqlite3_bind_int64(ic, 1, (i64)k + 1); sqlite3_bind_text(ic, 2, db.str + c->name, -1, SQLITE_STATIC);
        sqlite3_bind_int64(ic, 3, c->x0); sqlite3_bind_int64(ic, 4, c->y0); sqlite3_bind_int64(ic, 5, c->x1); sqlite3_bind_int64(ic, 6, c->y1);
        sqlite3_bind_int64(ic, 7, c->src); sqlite3_bind_int64(ic, 8, (i64)c->nflat); sqlite3_bind_int64(ic, 9, T); sqlite3_bind_int64(ic, 10, ox); sqlite3_bind_int64(ic, 11, oy);
        if (sqlite3_step(ic) != SQLITE_DONE) die("sqlite: %s", sqlite3_errmsg(d));
        sqlite3_reset(ic);
        for (u64 p = 0; p < c->np; p++) {
            const Place *pl = &base[p]; i64 cb[4], ob[4];
            if (pl->child == NOCELL) memcpy(cb, zero, sizeof cb); else { const CellRec *cc = &db.cell[pl->child]; cb[0] = cc->x0; cb[1] = cc->y0; cb[2] = cc->x1; cb[3] = cc->y1; }
            box_fwd(cb, 0, 0, pl->ori, ob);
            i64 w = ob[2] - ob[0], hh = ob[3] - ob[1]; int big = (w > hh ? w : hh) > T;
            u64 nx = 1, ny = 1; i64 ax = 0, ay = 0, bx = 0, by = 0;
            if (pl->rep) { const RepRec *r = &db.rep[pl->rep - 1]; nx = r->nx; ny = r->ny; ax = r->ax; ay = r->ay; bx = r->bx; by = r->by; }
            sqlite3_bind_int64(ip, 1, (i64)k + 1);
            if (pl->child == NOCELL) sqlite3_bind_null(ip, 2); else sqlite3_bind_int64(ip, 2, (i64)pl->child + 1);
            sqlite3_bind_int64(ip, 5, pl->ori);
            if (pl->name) sqlite3_bind_text(ip, 6, db.str + pl->name, -1, SQLITE_STATIC); else sqlite3_bind_null(ip, 6);
            for (u64 j = 0; j < ny; j++) for (u64 i = 0; i < nx; i++) {
                i64 x = pl->x + (i64)i * ax + (i64)j * bx, y = pl->y + (i64)i * ay + (i64)j * by;
                sqlite3_bind_int64(ip, 3, x); sqlite3_bind_int64(ip, 4, y);
                sqlite3_bind_int64(ip, 7, x + ob[0]); sqlite3_bind_int64(ip, 8, y + ob[1]); sqlite3_bind_int64(ip, 9, x + ob[2]); sqlite3_bind_int64(ip, 10, y + ob[3]);
                if (big) sqlite3_bind_null(ip, 11); else sqlite3_bind_int64(ip, 11, ((x + ob[0] - ox) / T) * 16777216 + (y + ob[1] - oy) / T);
                if (sqlite3_step(ip) != SQLITE_DONE) die("sqlite: %s", sqlite3_errmsg(d));
                sqlite3_reset(ip); rows++;
            }
        }
    }
    sqlite3_finalize(ic); sqlite3_finalize(ip);
    double t1 = now();
    sq(d, "commit; create index place_pt on place(parent, tile)");
    double t2 = now();
    char *m = sqlite3_mprintf("insert into meta values('mode','hier'),('top',%Q),('top_id',%lld),('grid_per_um',%.17g),('boundary','%lld/%lld'),('cells',%lld),('placements',%lld),('flat_instances',%lld),('source','table export'),('warnings','')",
                              db.str + db.cell[h->top].name, (long long)h->top + 1, h->unit, (long long)h->layer, (long long)h->dtype, (long long)nc, (long long)rows, (long long)h->nflat);
    sq(d, m); sqlite3_free(m);
    /* shapes: the same tables and the same tile rule as the Python tool, so its "shapes" command reads this output too.
       The boxes go to OUT.db.shapes/s_000.db; shapecell, shapeext, shapeparts and three meta rows go to OUT.db. */
    u64 nshape = 0;
    {
        size_t pl = strlen(argv[1]); char *dir = xmalloc(pl + 32), *fn = xmalloc(pl + 64);
        snprintf(dir, pl + 32, "%s.shapes", argv[1]);
        for (int k = 0; k < 1024; k++) { snprintf(fn, pl + 64, "%s/s_%03d.db", dir, k); if (remove(fn) && k > 16) break; }      /* files of an earlier export */
        rmdir(dir);
        if (db.sh) {
            const ShHead *sh = db.sh; u64 nl = sh->nlayer;
            if (mkdir(dir, 0777) && errno != EEXIST) die("cannot create %s: %s", dir, strerror(errno));
            snprintf(fn, pl + 64, "%s/s_000.db", dir);
            sqlite3 *sd; if (sqlite3_open(fn, &sd) != SQLITE_OK) die("cannot create %s", fn);
            sq(sd, "pragma journal_mode=off; pragma synchronous=off; pragma page_size=65536; pragma cache_size=-200000;"
                   "create table shape(id integer primary key, cell int, layer int, dtype int, x0 int, y0 int, x1 int, y1 int, tile int); begin");
            sq(d, "create table shapecell(cell int, layer int, dtype int, n int, x0 int, y0 int, x1 int, y1 int, tile int, ox int, oy int, part int, primary key(cell, layer, dtype)) without rowid;"
                  "create table shapeext(cell int, layer int, dtype int, x0 int, y0 int, x1 int, y1 int, margin int, primary key(cell, layer, dtype)) without rowid;"
                  "create table shapeparts(id integer primary key, file text); insert into shapeparts values(0, 's_000.db'); begin");
            sqlite3_stmt *is, *isc, *ie;
            if (sqlite3_prepare_v2(sd, "insert into shape(cell,layer,dtype,x0,y0,x1,y1,tile) values(?,?,?,?,?,?,?,?)", -1, &is, NULL) != SQLITE_OK) die("sqlite: %s", sqlite3_errmsg(sd));
            if (sqlite3_prepare_v2(d, "insert into shapecell values(?,?,?,?,?,?,?,?,?,?,?,0)", -1, &isc, NULL) != SQLITE_OK) die("sqlite: %s", sqlite3_errmsg(d));
            if (sqlite3_prepare_v2(d, "insert into shapeext values(?,?,?,?,?,?,?,?)", -1, &ie, NULL) != SQLITE_OK) die("sqlite: %s", sqlite3_errmsg(d));
            i64 *dims = NULL; u64 cdims = 0;
            for (u64 k = 0; k < nc; k++) for (u64 l = 0; l < nl; l++) {
                const ShCell *x = &db.shc[k * nl + l]; i64 L = (i64)db.shlay[2 * l], D = (i64)db.shlay[2 * l + 1];
                if (x->has_sub) {
                    sqlite3_bind_int64(ie, 1, (i64)k + 1); sqlite3_bind_int64(ie, 2, L); sqlite3_bind_int64(ie, 3, D);
                    for (int q = 0; q < 4; q++) sqlite3_bind_int64(ie, 4 + q, x->sub[q]);
                    sqlite3_bind_int64(ie, 8, x->margin);
                    if (sqlite3_step(ie) != SQLITE_DONE) die("sqlite: %s", sqlite3_errmsg(d));
                    sqlite3_reset(ie);
                }
                if (!x->n) continue;
                const i64 *bx = db.shbox + 4 * x->s0;
                if (x->n > cdims) { cdims = x->n + x->n / 2 + 16; dims = xrealloc(dims, cdims * 8); }
                for (u64 q = 0; q < x->n; q++) { i64 w = bx[4 * q + 2] - bx[4 * q], hh = bx[4 * q + 3] - bx[4 * q + 1]; dims[q] = w > hh ? w : hh; }
                qsort(dims, x->n, sizeof(i64), cmp_i64);
                u64 at = x->n * 99 / 100; if (at > x->n - 1) at = x->n - 1;
                i64 T = dims[at] > 1 ? dims[at] : 1, ew = x->own[2] - x->own[0], eh = x->own[3] - x->own[1], lim = ((ew > eh ? ew : eh) >> 22) + 1;      /* tile = side of the 99th percentile shape; its number must fit in 24 bits */
                if (T < lim) T = lim;
                sqlite3_bind_int64(isc, 1, (i64)k + 1); sqlite3_bind_int64(isc, 2, L); sqlite3_bind_int64(isc, 3, D); sqlite3_bind_int64(isc, 4, (i64)x->n);
                for (int q = 0; q < 4; q++) sqlite3_bind_int64(isc, 5 + q, x->own[q]);
                sqlite3_bind_int64(isc, 9, T); sqlite3_bind_int64(isc, 10, x->own[0]); sqlite3_bind_int64(isc, 11, x->own[1]);
                if (sqlite3_step(isc) != SQLITE_DONE) die("sqlite: %s", sqlite3_errmsg(d));
                sqlite3_reset(isc);
                sqlite3_bind_int64(is, 1, (i64)k + 1); sqlite3_bind_int64(is, 2, L); sqlite3_bind_int64(is, 3, D);
                for (u64 q = 0; q < x->n; q++) {
                    const i64 *b = bx + 4 * q; i64 w = b[2] - b[0], hh = b[3] - b[1];
                    for (int t = 0; t < 4; t++) sqlite3_bind_int64(is, 4 + t, b[t]);
                    if ((w > hh ? w : hh) > T) sqlite3_bind_null(is, 8); else sqlite3_bind_int64(is, 8, ((b[0] - x->own[0]) / T) * 16777216 + (b[1] - x->own[1]) / T);
                    if (sqlite3_step(is) != SQLITE_DONE) die("sqlite: %s", sqlite3_errmsg(sd));
                    sqlite3_reset(is); nshape++;
                }
            }
            free(dims); sqlite3_finalize(is); sqlite3_finalize(isc); sqlite3_finalize(ie);
            /* shapes whose box is not their outline, with the outline: the same table as table.py writes */
            sq(sd, "create table odd(cell int, layer int, dtype int, x0 int, y0 int, x1 int, y1 int, geo text)");
            if (db.h->reserved[1]) {
                u64 oo = db.h->reserved[1]; if (oo + 16 > db.n) die("%s is truncated", argv[0]);
                u64 nrow = *(const u64 *)(db.d + oo), nstr = *(const u64 *)(db.d + oo + 8);
                if (oo + 16 + sizeof(OddRow) * nrow + nstr > db.n) die("%s is truncated", argv[0]);
                const OddRow *orow = (const OddRow *)(db.d + oo + 16); const char *ostr = (const char *)(db.d + oo + 16 + sizeof(OddRow) * nrow);
                sqlite3_stmt *io;
                if (sqlite3_prepare_v2(sd, "insert into odd values(?,?,?,?,?,?,?,?)", -1, &io, NULL) != SQLITE_OK) die("sqlite: %s", sqlite3_errmsg(sd));
                for (u64 k = 0; k < nrow; k++) {
                    const OddRow *r = &orow[k];
                    if (r->li >= nl || r->soff + r->slen > nstr) die("%s is damaged", argv[0]);
                    sqlite3_bind_int64(io, 1, (i64)r->cell + 1); sqlite3_bind_int64(io, 2, (i64)db.shlay[2 * r->li]); sqlite3_bind_int64(io, 3, (i64)db.shlay[2 * r->li + 1]);
                    for (int t = 0; t < 4; t++) sqlite3_bind_int64(io, 4 + t, r->b[t]);
                    if (r->slen) sqlite3_bind_text(io, 8, ostr + r->soff, (int)r->slen, SQLITE_STATIC); else sqlite3_bind_null(io, 8);
                    if (sqlite3_step(io) != SQLITE_DONE) die("sqlite: %s", sqlite3_errmsg(sd));
                    sqlite3_reset(io);
                }
                sqlite3_finalize(io);
            }
            sq(sd, "commit; create index shape_ct on shape(cell, layer, dtype, tile)"); sqlite3_close(sd);
            SBuf lb; memset(&lb, 0, sizeof lb);
            for (u64 l = 0; l < nl; l++) { char t[64]; int n = snprintf(t, sizeof t, "%s%llu/%llu", l ? "," : "", (unsigned long long)db.shlay[2 * l], (unsigned long long)db.shlay[2 * l + 1]); sb_add(&lb, t, (u64)n); lb.n--; }
            char *q = sqlite3_mprintf("commit; insert into meta values('shapes',%Q),('shapes_count',%lld),('shapes_approx',%lld)", lb.s ? lb.s : "", (long long)nshape, (long long)sh->approx);
            sq(d, q); sqlite3_free(q); free(lb.s);
            printf("exported %llu shape boxes to %s\n", (unsigned long long)nshape, fn);
        }
        free(dir); free(fn);
    }
    sqlite3_close(d);
    struct stat sb; stat(argv[1], &sb);
    printf("exported %llu cells, %llu placement rows to %s (%.1f MB): rows %.2fs, index %.2fs, total %.2fs\n", (unsigned long long)nc, (unsigned long long)rows, argv[1], sb.st_size / 1e6, t1 - t0, t2 - t1, now() - t0);
    return 0;
}
#else
static int cmd_export(int argc, char **argv) { (void)argc; (void)argv; die("this build has no SQLite support: compile with -DWITH_SQLITE and -lsqlite3"); return 2; }
#endif

#ifndef TABLE_NO_MAIN
int main(int argc, char **argv) {
    if (argc < 2) { fprintf(stderr, "usage: table build|at|region|flat|shapes|dump|info|export ...\n"); return 2; }
    if (!strcmp(argv[1], "build")) return cmd_build(argc - 2, argv + 2);
    if (!strcmp(argv[1], "at")) return cmd_query(argc - 2, argv + 2, 0);
    if (!strcmp(argv[1], "region")) return cmd_query(argc - 2, argv + 2, 1);
    if (!strcmp(argv[1], "flat")) return cmd_query(argc - 2, argv + 2, 2);
    if (!strcmp(argv[1], "shapes")) return cmd_shapes(argc - 2, argv + 2);
    if (!strcmp(argv[1], "dump")) return cmd_dump(argc - 2, argv + 2);
    if (!strcmp(argv[1], "info")) return cmd_info(argc - 2, argv + 2);
    if (!strcmp(argv[1], "export")) return cmd_export(argc - 2, argv + 2);
    die("unknown command %s", argv[1]); return 2;
}
#endif
