/* check.c : open / short screening on a layout, in C. Same rules, options and output as "check.py check".
 *
 *   cc -O2 -o netcheck check.c -lz -lpthread            (table.c must sit next to this file)
 *   cc -O2 -DNO_ZLIB -o netcheck check.c -lpthread      (no external library)
 *
 *   netcheck LAYOUT --metal M1=68/20 --metal M2=69/20 --via VIA1=68/44:M1:M2 --label 68/5=M1 --label 69/5=M2
 *            [--exact] [--drop-odd] [--label-depth N] [--net NAME]... [--brief] [--top NAME] [--jobs N]
 *
 * Rules:
 *   same metal layer : two shapes are connected when they overlap or share a piece of edge (longer than a point).
 *   via              : connected to the metal below and above when it overlaps each of them with area; touching an edge is not enough.
 *   label            : belongs to the shape of its metal layer that contains the point (edges included).
 *   short = one group carries two or more different names; open = one name sits on two or more groups.
 *
 * How:
 *   1 read      every cell is decoded once (threads): boxes of the shapes on the wanted layers, real outlines of the shapes
 *               that are not rectangles, text records, placements.
 *   2 flatten   the hierarchy is walked once; every shape becomes four 32-bit numbers in top coordinates.
 *   3 connect   per layer the shapes go into grids, one per size class (cell size = a power of two not smaller than the shape);
 *               a shape only looks at the nine cells around it in its own and in the coarser grids, so every pair is seen
 *               from its smaller member. Contacts are merged with a lock-free union-find (threads).
 *   4 outlines  with --exact a contact found on boxes is confirmed on the real outline when either shape is not a rectangle.
 *               Outlines are cut into trapezoids; all tests use integers only (128-bit products), there is no rounding.
 *   5 labels    each label looks up the shape under it; groups, shorts and opens follow from the union-find.
 *
 * Limits: at most 16 layers; coordinates must fit 32 bits; at most about 4 billion flattened shapes.
 * Without --exact polygons, trapezoids and bent paths are treated as their box (may report contacts that are not real).
 * Slanted paths (a width swept along a non-manhattan line) are always their box; they are counted and printed.
 */
#define TABLE_NO_MAIN
#include "table.c"

typedef int32_t i32;
typedef __int128 i128;

/* ---------- layers ---------- */
typedef struct { char name[48]; int isvia, lo, hi; } NLay;      /* index = index into Ctx.shl */
static NLay g_lay[MAXSHL]; static int g_nlay;
typedef struct { u64 l, t; int metal; } LabLay;
static LabLay g_lab[MAXSHL]; static int g_nlab;

static void parse_ld(const char *t, u64 *l, u64 *d, const char *what) {
    char *e; if (*t < '0' || *t > '9') die("%s: layer must look like 68/20", what);
    *l = strtoull(t, &e, 10); *d = 0;
    if (*e == '/' || *e == '.') { if (e[1] < '0' || e[1] > '9') die("%s: layer must look like 68/20", what); *d = strtoull(e + 1, &e, 10); }
    if (*e) die("%s: layer must look like 68/20", what);
}
static int lay_find(const char *name, u64 n) { for (int k = 0; k < g_nlay; k++) if (strlen(g_lay[k].name) == n && !memcmp(g_lay[k].name, name, n)) return k; return -1; }

/* ---------- flattened shapes ---------- */
typedef struct { i64 x, y; int ori; } Tr;
typedef struct { u32 node, cell, rec; i64 ox, oy; Tr tr; u64 t0; u32 nt; int boxed; } FOdd;    /* one flattened shape that is not its box */
typedef struct { i64 yb, yt, l[4], r[4]; } Trap;                 /* between yb and yt, from the line l to the line r; each line (x1,y1,x2,y2) goes upward */
typedef struct { const char *name; int metal; i64 x, y; u32 node; int hit; } FLabel;

static Ctx *g_c;
static u64 *g_cnt;              /* per cell, per layer: flattened shapes below and including it */
static u8 *g_need;              /* cell has something to visit below it */
static u64 g_off[MAXSHL + 1];   /* first node of each layer */
static u64 g_cur[MAXSHL];
static i32 *g_box;              /* 4 per node */
static u32 *g_par;
static u8 *g_oddbit;
static FOdd *g_fo; static u64 g_nfo, g_cfo;
static Trap *g_trap; static u64 g_ntrap, g_ctrap;
static FLabel *g_lb; static u64 g_nlb, g_clb;
static int g_exact, g_drop_odd; static long g_label_depth = -1;
static u64 g_nodd_flat, g_boxed, g_exact_tests, g_toobig;

static Tr tr_mul(Tr p, i64 cx, i64 cy, int co) {
    i64 b[4] = {cx, cy, cx, cy}, o[4]; box_fwd(b, p.x, p.y, p.ori, o);
    Tr t; t.x = o[0]; t.y = o[1];
    if (p.ori & 4) t.ori = ((p.ori - co) & 3) | ((co ^ 4) & 4); else t.ori = ((p.ori + co) & 3) | (co & 4);
    return t;
}
static inline void pt_fwd(i64 x, i64 y, Tr t, i64 *ox, i64 *oy) { i64 b[4] = {x, y, x, y}, o[4]; box_fwd(b, t.x, t.y, t.ori, o); *ox = o[0]; *oy = o[1]; }
static inline i32 to32(i64 v) { if (v < INT32_MIN || v > INT32_MAX) die("coordinate %lld does not fit 32 bits", (long long)v); return (i32)v; }

/* own shapes of a cell per layer (odd ones left out with --drop-odd) */
static void own_counts(Cell *q, u64 *out) {
    u64 oi = 0;
    for (u64 k = 0; k < q->nsh; k++) {
        while (oi < q->nodd && k >= q->odd[oi].sh0 + q->odd[oi].cnt) oi++;
        int isodd = oi < q->nodd && k >= q->odd[oi].sh0;
        if (!(g_drop_odd && isodd)) out[q->sh[k].li]++;
    }
}
static const char *text_name(Ctx *c, TextRec *t) {
    if (t->kind == 2) return t->s;
    if (t->ref < c->ntextstr && c->textstr[t->ref].s) { Str s = c->textstr[t->ref]; char *o = xmalloc(s.n + 1); memcpy(o, s.s, s.n); o[s.n] = 0; return o; }
    char tmp[32]; snprintf(tmp, sizeof tmp, "#%llu", (unsigned long long)t->ref); return strdup(tmp);
}
static void flat(u32 ci, Tr tr, int top, long depth) {
    Ctx *c = g_c; Cell *q = &c->cells[ci]; u64 oi = 0;
    for (u64 k = 0; k < q->nsh; k++) {
        while (oi < q->nodd && k >= q->odd[oi].sh0 + q->odd[oi].cnt) oi++;
        int isodd = oi < q->nodd && k >= q->odd[oi].sh0;
        if (g_drop_odd && isodd) continue;
        ShRaw *s = &q->sh[k]; i64 o[4];
        if (top) memcpy(o, s->b, sizeof o); else box_fwd(s->b, tr.x, tr.y, tr.ori, o);
        u64 node = g_cur[s->li]++; i32 *b = g_box + 4 * node;
        b[0] = to32(o[0]); b[1] = to32(o[1]); b[2] = to32(o[2]); b[3] = to32(o[3]);
        if (isodd) {
            if (g_nfo == g_cfo) { g_cfo = g_cfo ? g_cfo * 2 : 1024; g_fo = xrealloc(g_fo, sizeof(FOdd) * g_cfo); }
            FOdd *f = &g_fo[g_nfo++]; memset(f, 0, sizeof *f);
            f->node = (u32)node; f->cell = ci; f->rec = (u32)oi; f->ox = s->b[0] - q->odd[oi].bx0; f->oy = s->b[1] - q->odd[oi].by0; f->tr = tr; f->tr.ori = top ? -1 : tr.ori;
        }
    }
    if (g_label_depth < 0 || depth <= g_label_depth)
        for (u64 k = 0; k < q->ntxt; k++) {
            TextRec *t = &q->txt[k]; int m = -1;
            for (int j = 0; j < g_nlab; j++) if (g_lab[j].l == t->layer && g_lab[j].t == t->type) m = g_lab[j].metal;
            if (m < 0) continue;
            if (g_nlb == g_clb) { g_clb = g_clb ? g_clb * 2 : 64; g_lb = xrealloc(g_lb, sizeof(FLabel) * g_clb); }
            FLabel *l = &g_lb[g_nlb++]; memset(l, 0, sizeof *l); l->name = text_name(c, t); l->metal = m;
            if (top) { l->x = t->x; l->y = t->y; } else pt_fwd(t->x, t->y, tr, &l->x, &l->y);
        }
    if (depth >= 64) return;
    for (u64 p = 0; p < q->npl; p++) {
        Place *pl = &q->pl[p];
        if (pl->child == NOCELL || !g_need[pl->child]) continue;
        u64 nx = 1, ny = 1; i64 ax = 0, ay = 0, bx = 0, by = 0;
        if (pl->rep) { RepRec *r = &q->reps[pl->rep - 1]; nx = r->nx; ny = r->ny; ax = r->ax; ay = r->ay; bx = r->bx; by = r->by; }
        for (u64 j = 0; j < ny; j++) for (u64 i = 0; i < nx; i++) {
            i64 x = pl->x + (i64)i * ax + (i64)j * bx, y = pl->y + (i64)i * ay + (i64)j * by;
            Tr t; if (top) { t.x = x; t.y = y; t.ori = pl->ori; } else t = tr_mul(tr, x, y, pl->ori);
            flat(pl->child, t, 0, depth + 1);
        }
    }
}

/* ---------- outlines: polygons -> trapezoids ---------- */
static void trap_push(const Trap *t) {
    if (g_ntrap == g_ctrap) { g_ctrap = g_ctrap ? g_ctrap * 2 : 4096; g_trap = xrealloc(g_trap, sizeof(Trap) * g_ctrap); }
    g_trap[g_ntrap++] = *t;
}
/* x of an upward line at height y2/2, as a fraction: num / den with den > 0 */
static inline void line_x2(const i64 *e, i64 y2, i128 *num, i128 *den) {
    i128 dy = e[3] - e[1], dx = e[2] - e[0];
    *num = (i128)e[0] * 2 * dy + ((i128)y2 - 2 * (i128)e[1]) * dx; *den = 2 * dy;
}
static int line_cmp_at(const i64 *a, const i64 *b, i64 y2) {
    i128 na, da, nb, db; line_x2(a, y2, &na, &da); line_x2(b, y2, &nb, &db);
    i128 l = na * db, r = nb * da; return l < r ? -1 : l > r ? 1 : 0;
}
static int cmp_i64v(const void *a, const void *b) { i64 x = *(const i64 *)a, y = *(const i64 *)b; return x < y ? -1 : x > y; }
/* one polygon (n vertices in top coordinates) -> trapezoids, by cutting at the height of every vertex (even-odd rule) */
static void poly_traps(const i64 *vx, const i64 *vy, u32 n) {
    if (n < 3) return;
    i64 *ys = xmalloc(8 * n); i64 (*ed)[4] = xmalloc(sizeof(i64[4]) * n); u32 ne = 0;
    for (u32 k = 0; k < n; k++) {
        ys[k] = vy[k];
        u32 j = (k + 1) % n;
        if (vy[k] == vy[j]) continue;
        if (vy[k] < vy[j]) { ed[ne][0] = vx[k]; ed[ne][1] = vy[k]; ed[ne][2] = vx[j]; ed[ne][3] = vy[j]; }
        else { ed[ne][0] = vx[j]; ed[ne][1] = vy[j]; ed[ne][2] = vx[k]; ed[ne][3] = vy[k]; }
        ne++;
    }
    qsort(ys, n, 8, cmp_i64v);
    u32 ny = 0; for (u32 k = 0; k < n; k++) if (!ny || ys[k] != ys[ny - 1]) ys[ny++] = ys[k];
    u32 *act = xmalloc(4 * (ne ? ne : 1));
    for (u32 s = 0; s + 1 < ny; s++) {
        i64 ya = ys[s], yb = ys[s + 1], y2 = ya + yb; u32 na = 0;
        for (u32 k = 0; k < ne; k++) if (ed[k][1] <= ya && ed[k][3] >= yb) act[na++] = k;
        for (u32 i = 1; i < na; i++) { u32 v = act[i]; u32 j = i; while (j > 0 && line_cmp_at(ed[act[j - 1]], ed[v], y2) > 0) { act[j] = act[j - 1]; j--; } act[j] = v; }
        for (u32 i = 0; i + 1 < na; i += 2) {
            Trap t; t.yb = ya; t.yt = yb; memcpy(t.l, ed[act[i]], sizeof t.l); memcpy(t.r, ed[act[i + 1]], sizeof t.r);
            if (line_cmp_at(t.l, t.r, y2) == 0 && line_cmp_at(t.l, t.r, 2 * ya) == 0) continue;      /* no width at all */
            trap_push(&t);
        }
    }
    free(ys); free(ed); free(act);
}
static void build_traps(void) {
    for (u64 k = 0; k < g_nfo; k++) {
        FOdd *f = &g_fo[k]; Cell *q = &g_c->cells[f->cell]; OddRec *o = &q->odd[f->rec];
        f->t0 = g_ntrap; f->nt = 0; f->boxed = (o->np == 0);
        if (!g_exact) continue;
        if (f->boxed) { g_boxed++; continue; }
        u64 v = o->v0;
        for (u32 p = 0; p < o->np; p++) {
            u32 n = q->gpn[o->p0 + p];
            i64 *vx = xmalloc(8 * n), *vy = xmalloc(8 * n);
            for (u32 j = 0; j < n; j++) {
                i64 x = q->gv[2 * (v + j)] + f->ox, y = q->gv[2 * (v + j) + 1] + f->oy;
                if (f->tr.ori < 0) { vx[j] = x; vy[j] = y; } else pt_fwd(x, y, f->tr, &vx[j], &vy[j]);
            }
            poly_traps(vx, vy, n); v += n; free(vx); free(vy);
        }
        f->nt = (u32)(g_ntrap - f->t0);
    }
}
static FOdd *odd_of(u32 node) {
    u64 lo = 0, hi = g_nfo;
    while (lo < hi) { u64 m = (lo + hi) / 2; if (g_fo[m].node < node) lo = m + 1; else hi = m; }
    return (lo < g_nfo && g_fo[lo].node == node) ? &g_fo[lo] : NULL;
}
static int cmp_fodd(const void *a, const void *b) { u32 x = ((const FOdd *)a)->node, y = ((const FOdd *)b)->node; return x < y ? -1 : x > y; }

/* Do two trapezoids touch?  need_area: the overlap must have area (via rule). Otherwise a shared piece of boundary longer than a point is enough.
   Everything is moved next to the origin first so that the products below fit 128 bits; returns -1 when the pair is too large for that. */
#define LOCAL_MAX ((i64)1 << 23)
static int trap_touch(const Trap *a, const Trap *b, int need_area) {
    i64 ya = a->yb > b->yb ? a->yb : b->yb, yb = a->yt < b->yt ? a->yt : b->yt;
    if (ya > yb) return 0;
    if (ya == yb && need_area) return 0;
    i64 ox = a->l[0], oy = ya;
    const i64 *src[4] = {a->l, a->r, b->l, b->r}; i64 ln[4][4];
    for (int k = 0; k < 4; k++) for (int j = 0; j < 4; j++) {
        i64 v = src[k][j] - ((j & 1) ? oy : ox);
        if (v > LOCAL_MAX || v < -LOCAL_MAX) return -1;
        ln[k][j] = v;
    }
    i64 Y = yb - ya;
    /* left line i stays left of right line j at height y  <=>  B - A*y > 0 */
    static const int pl[4] = {0, 2, 0, 2}, pr[4] = {1, 3, 3, 1};
    i128 A[4], B[4];
    for (int k = 0; k < 4; k++) {
        const i64 *L = ln[pl[k]], *Rr = ln[pr[k]];
        i128 dxi = L[2] - L[0], dyi = L[3] - L[1], dxj = Rr[2] - Rr[0], dyj = Rr[3] - Rr[1];
        A[k] = dxi * dyj - dxj * dyi;
        B[k] = dyi * dyj * ((i128)Rr[0] - L[0]) + (i128)L[1] * dxi * dyj - (i128)Rr[1] * dxj * dyi;
    }
    if (Y == 0) { for (int k = 0; k < 4; k++) if (B[k] <= 0) return 0; return 1; }    /* they meet along one horizontal line: every width there must be positive */
    int ok = 1;
    for (int k = 0; k < 4 && ok; k++) {
        if (A[k] == 0) { if (B[k] <= 0) ok = 0; }
        else if (A[k] > 0) { if (B[k] <= 0) ok = 0; }                   /* y < B/A : must leave room above y = 0 */
        else { if (B[k] - A[k] * Y <= 0) ok = 0; }                      /* y > B/A : must leave room below y = Y */
    }
    for (int i = 0; i < 4 && ok; i++) if (A[i] > 0) for (int j = 0; j < 4 && ok; j++) if (A[j] < 0) { if (!(B[j] * A[i] > B[i] * A[j])) ok = 0; }   /* lower bound < upper bound */
    if (ok) return 1;
    if (need_area) return 0;
    if ((A[2] == 0 && B[2] == 0) || (A[3] == 0 && B[3] == 0)) return 1;   /* a side of one lies on a side of the other over this height range */
    return 0;
}
static inline void box_trap(const i32 *b, Trap *t) {
    t->yb = b[1]; t->yt = b[3]; t->l[0] = b[0]; t->l[1] = b[1]; t->l[2] = b[0]; t->l[3] = b[3]; t->r[0] = b[2]; t->r[1] = b[1]; t->r[2] = b[2]; t->r[3] = b[3];
}
/* the box test said yes and at least one of the two is not a rectangle: confirm on the real outlines */
static int geo_touch(u32 na, u32 nb, int need_area) {
    FOdd *fa = (g_oddbit[na >> 3] >> (na & 7)) & 1 ? odd_of(na) : NULL, *fb = (g_oddbit[nb >> 3] >> (nb & 7)) & 1 ? odd_of(nb) : NULL;
    if (fa && fa->boxed) fa = NULL;
    if (fb && fb->boxed) fb = NULL;
    if (!fa && !fb) return 1;
    __sync_fetch_and_add(&g_exact_tests, 1);
    Trap ta, tb; const Trap *pa = &ta, *pb = &tb; u32 ca = 1, cb = 1;
    if (fa) { pa = g_trap + fa->t0; ca = fa->nt; } else { const i32 *b = g_box + 4 * (u64)na; if (b[0] == b[2] || b[1] == b[3]) return 0; box_trap(b, &ta); }
    if (fb) { pb = g_trap + fb->t0; cb = fb->nt; } else { const i32 *b = g_box + 4 * (u64)nb; if (b[0] == b[2] || b[1] == b[3]) return 0; box_trap(b, &tb); }
    int big = 0;
    for (u32 i = 0; i < ca; i++) for (u32 j = 0; j < cb; j++) { int r = trap_touch(&pa[i], &pb[j], need_area); if (r > 0) return 1; if (r < 0) big = 1; }
    if (big) { __sync_fetch_and_add(&g_toobig, 1); return 1; }     /* could not be decided exactly: keep the box answer and say so */
    return 0;
}
static int point_on(u32 node, i64 x, i64 y) {
    FOdd *f = (g_oddbit[node >> 3] >> (node & 7)) & 1 ? odd_of(node) : NULL;
    if (!f || f->boxed) return 1;
    for (u32 k = 0; k < f->nt; k++) {
        const Trap *t = &g_trap[f->t0 + k];
        if (y < t->yb || y > t->yt) continue;
        i128 l = ((i128)x - t->l[0]) * (t->l[3] - t->l[1]) - ((i128)y - t->l[1]) * (t->l[2] - t->l[0]);
        i128 r = ((i128)x - t->r[0]) * (t->r[3] - t->r[1]) - ((i128)y - t->r[1]) * (t->r[2] - t->r[0]);
        if (l >= 0 && r <= 0) return 1;
    }
    return 0;
}

/* ---------- union-find, safe from several threads ---------- */
static inline u32 uf_find(u32 x) {
    for (;;) {
        u32 p = __atomic_load_n(&g_par[x], __ATOMIC_RELAXED); if (p == x) return x;
        u32 g = __atomic_load_n(&g_par[p], __ATOMIC_RELAXED);
        if (g != p) __sync_bool_compare_and_swap(&g_par[x], p, g);
        x = p;
    }
}
static void uf_union(u32 a, u32 b) {
    for (;;) {
        a = uf_find(a); b = uf_find(b);
        if (a == b) return;
        if (a < b) { u32 t = a; a = b; b = t; }
        if (__sync_bool_compare_and_swap(&g_par[a], a, b)) return;     /* the larger number hangs under the smaller: a root is the smallest node of its group */
    }
}

/* ---------- grids ---------- */
#define NLEV 34
typedef struct { u64 key; u32 node, lev; } GEnt;
typedef struct { u64 s, e; u32 *tab; u64 mask; } GLev;
typedef struct { GEnt *ent; u64 n; GLev lv[NLEV]; } Grid;
static inline int box_lev(const i32 *b) {
    u64 m = (u64)((i64)b[2] - b[0]) > (u64)((i64)b[3] - b[1]) ? (u64)((i64)b[2] - b[0]) : (u64)((i64)b[3] - b[1]);
    int l = 0; while (((u64)1 << l) < m) l++;
    return l;
}
static inline u64 cell_key(i64 cx, i64 cy) { return ((u64)(u32)(i32)cx << 32) | (u32)(i32)cy; }
static inline u64 mix(u64 k) { k ^= k >> 33; k *= 0xff51afd7ed558ccdull; k ^= k >> 33; k *= 0xc4ceb9fe1a85ec53ull; k ^= k >> 33; return k; }
static int cmp_gent(const void *a, const void *b) {
    const GEnt *x = a, *y = b;
    if (x->lev != y->lev) return x->lev < y->lev ? -1 : 1;
    if (x->key != y->key) return x->key < y->key ? -1 : 1;
    return x->node < y->node ? -1 : x->node > y->node;
}
typedef struct { Grid *g; u64 first; } GFill;
static void task_gfill(void *vp, u64 i, int tid) {
    (void)tid; GFill *f = vp; u64 a = i * 65536, b = a + 65536; if (b > f->g->n) b = f->g->n;
    for (u64 k = a; k < b; k++) {
        u32 node = (u32)(f->first + k); const i32 *bx = g_box + 4 * (u64)node; int l = box_lev(bx);
        GEnt *e = &f->g->ent[k]; e->node = node; e->lev = (u32)l; e->key = cell_key((i64)bx[0] >> l, (i64)bx[1] >> l);
    }
}
/* merge sort with threads at the top levels */
typedef struct { GEnt *a, *tmp; u64 n; int depth; } MS;
static void msort(GEnt *a, GEnt *tmp, u64 n, int depth);
static void *msort_thr(void *p) { MS *m = p; msort(m->a, m->tmp, m->n, m->depth); return NULL; }
static void msort(GEnt *a, GEnt *tmp, u64 n, int depth) {
    if (n < 4096 || depth <= 0) { qsort(a, n, sizeof(GEnt), cmp_gent); return; }
    u64 h = n / 2; MS m = {a, tmp, h, depth - 1}; pthread_t th;
    int started = !pthread_create(&th, NULL, msort_thr, &m);
    if (!started) msort(a, tmp, h, depth - 1);
    msort(a + h, tmp + h, n - h, depth - 1);
    if (started) pthread_join(th, NULL);
    u64 i = 0, j = h, k = 0;
    while (i < h && j < n) tmp[k++] = cmp_gent(&a[j], &a[i]) < 0 ? a[j++] : a[i++];
    while (i < h) tmp[k++] = a[i++];
    while (j < n) tmp[k++] = a[j++];
    memcpy(a, tmp, sizeof(GEnt) * n);
}
static void grid_build(Grid *g, u64 first, u64 n) {
    memset(g, 0, sizeof *g); g->n = n; g->ent = xmalloc(sizeof(GEnt) * (n ? n : 1));
    GFill f = {g, first}; par_for((n + 65535) / 65536, task_gfill, &f);
    int depth = 0; while ((1 << depth) < g_jobs) depth++;
    GEnt *tmp = xmalloc(sizeof(GEnt) * (n ? n : 1)); msort(g->ent, tmp, n, depth); free(tmp);
    u64 k = 0;
    while (k < n) {
        u32 l = g->ent[k].lev; if (l >= NLEV) die("shape too large for the grid");
        u64 e = k, distinct = 0;
        while (e < n && g->ent[e].lev == l) { if (e == k || g->ent[e].key != g->ent[e - 1].key) distinct++; e++; }
        GLev *lv = &g->lv[l]; lv->s = k; lv->e = e;
        u64 cap = 16; while (cap < distinct * 2) cap *= 2;
        lv->tab = xcalloc(cap, 4); lv->mask = cap - 1;
        for (u64 j = k; j < e; j++) if (j == k || g->ent[j].key != g->ent[j - 1].key) {
            u64 h = mix(g->ent[j].key) & lv->mask; while (lv->tab[h]) h = (h + 1) & lv->mask;
            lv->tab[h] = (u32)(j - k) + 1;
        }
        k = e;
    }
}
static void grid_free(Grid *g) { for (int l = 0; l < NLEV; l++) free(g->lv[l].tab); free(g->ent); memset(g, 0, sizeof *g); }
/* first entry of a cell in a level, or NULL; *end = end of the level */
static inline const GEnt *grid_cell(const Grid *g, int l, u64 key, const GEnt **end) {
    const GLev *lv = &g->lv[l]; u64 h = mix(key) & lv->mask;
    for (;;) {
        u32 v = lv->tab[h]; if (!v) return NULL;
        const GEnt *e = &g->ent[lv->s + v - 1];
        if (e->key == key) { *end = &g->ent[lv->e]; return e; }
        h = (h + 1) & lv->mask;
    }
}
static inline int touch_same(const i32 *a, const i32 *b) {
    i64 w = (i64)(a[2] < b[2] ? a[2] : b[2]) - (a[0] > b[0] ? a[0] : b[0]), h = (i64)(a[3] < b[3] ? a[3] : b[3]) - (a[1] > b[1] ? a[1] : b[1]);
    return w >= 0 && h >= 0 && (w > 0 || h > 0);
}
static inline int touch_via(const i32 *a, const i32 *b) {
    i64 w = (i64)(a[2] < b[2] ? a[2] : b[2]) - (a[0] > b[0] ? a[0] : b[0]), h = (i64)(a[3] < b[3] ? a[3] : b[3]) - (a[1] > b[1] ? a[1] : b[1]);
    return w > 0 && h > 0;
}
/* Every entry of `from` looks into `into`: its own level (when same, or with_own) and every coarser level. */
typedef struct { const Grid *from, *into; int same, need_area, with_own; } PairJob;
static void task_pairs(void *vp, u64 i, int tid) {
    (void)tid; PairJob *j = vp; const Grid *F = j->from, *G = j->into;
    u64 a0 = i * 16384, a1 = a0 + 16384; if (a1 > F->n) a1 = F->n;
    for (u64 k = a0; k < a1; k++) {
        const GEnt *ea = &F->ent[k]; u32 na = ea->node; const i32 *ba = g_box + 4 * (u64)na; int aodd = g_exact && ((g_oddbit[na >> 3] >> (na & 7)) & 1);
        for (int l = (int)ea->lev + (j->with_own ? 0 : 1); l < NLEV; l++) {
            if (G->lv[l].e == G->lv[l].s) continue;
            i64 cx0 = ((i64)ba[0] >> l) - 1, cx1 = (i64)ba[2] >> l, cy0 = ((i64)ba[1] >> l) - 1, cy1 = (i64)ba[3] >> l;
            for (i64 cx = cx0; cx <= cx1; cx++) for (i64 cy = cy0; cy <= cy1; cy++) {
                u64 key = cell_key(cx, cy); const GEnt *end, *e = grid_cell(G, l, key, &end);
                for (; e && e < end && e->key == key; e++) {
                    u32 nb = e->node;
                    if (j->same && (nb == na || (l == (int)ea->lev && nb < na))) continue;
                    const i32 *bb = g_box + 4 * (u64)nb;
                    if (!(j->need_area ? touch_via(ba, bb) : touch_same(ba, bb))) continue;
                    if ((aodd || (g_exact && ((g_oddbit[nb >> 3] >> (nb & 7)) & 1))) && !geo_touch(na, nb, j->need_area)) continue;
                    uf_union(na, nb);
                }
            }
        }
    }
}
static void pairs(const Grid *from, const Grid *into, int same, int need_area, int with_own) {
    PairJob j = {from, into, same, need_area, with_own}; par_for((from->n + 16383) / 16384, task_pairs, &j);
}

/* ---------- report ---------- */
typedef struct { u32 root; u64 lab0, nlab; i64 box[4]; u64 per[MAXSHL]; int nnames; const char **names; int id; } Group;
static int cmp_label(const void *a, const void *b) {
    const FLabel *x = a, *y = b; int c = strcmp(x->name, y->name); if (c) return c;
    c = strcmp(g_lay[x->metal].name, g_lay[y->metal].name); if (c) return c;
    if (x->x != y->x) return x->x < y->x ? -1 : 1;
    return x->y < y->y ? -1 : x->y > y->y;
}
static int cmp_label_root(const void *a, const void *b) {
    const FLabel *x = a, *y = b;
    if (x->hit != y->hit) return y->hit - x->hit;
    if (x->node != y->node) return x->node < y->node ? -1 : 1;
    return cmp_label(a, b);
}
static int cmp_str(const void *a, const void *b) { return strcmp(*(const char *const *)a, *(const char *const *)b); }
static int cmp_group(const void *a, const void *b) {
    const Group *x = a, *y = b;
    for (int k = 0; k < x->nnames && k < y->nnames; k++) { int c = strcmp(x->names[k], y->names[k]); if (c) return c; }
    if (x->nnames != y->nnames) return x->nnames - y->nnames;
    for (int k = 0; k < 4; k++) if (x->box[k] != y->box[k]) return x->box[k] < y->box[k] ? -1 : 1;
    return x->root < y->root ? -1 : x->root > y->root;
}
static int wanted(const char **nets, int n, const char *nm) { if (!n) return 1; for (int k = 0; k < n; k++) if (!strcmp(nets[k], nm)) return 1; return 0; }
static void print_shapes(const u64 *per) {
    int order[MAXSHL], n = 0;
    for (int k = 0; k < g_nlay; k++) if (per[k]) order[n++] = k;
    for (int i = 1; i < n; i++) { int v = order[i], j = i; while (j > 0 && strcmp(g_lay[order[j - 1]].name, g_lay[v].name) > 0) { order[j] = order[j - 1]; j--; } order[j] = v; }
    for (int i = 0; i < n; i++) printf("%s%s %llu", i ? ", " : "", g_lay[order[i]].name, (unsigned long long)per[order[i]]);
}

int main(int argc, char **argv) {
    const char *in = NULL, *top = NULL; int jobs = 0, brief = 0; const char *nets[256]; int nnets = 0;
    const char *vias[MAXSHL], *labs[MAXSHL]; int nvia = 0, nlabarg = 0;
    Ctx c; memset(&c, 0, sizeof c); c.layer = -1; c.dtype = -1;
    for (int k = 1; k < argc; k++) {
        const char *a = argv[k];
        if (!strcmp(a, "--metal") && k + 1 < argc) {
            const char *t = argv[++k], *eq = strchr(t, '='); if (!eq || eq == t || eq - t >= 48) die("--metal must look like M1=68/20");
            if (g_nlay == MAXSHL) die("at most %d layers", MAXSHL);
            NLay *l = &g_lay[g_nlay]; memset(l, 0, sizeof *l); memcpy(l->name, t, (size_t)(eq - t));
            parse_ld(eq + 1, &c.shl[g_nlay][0], &c.shl[g_nlay][1], "--metal"); g_nlay++;
        }
        else if (!strcmp(a, "--via") && k + 1 < argc) { if (nvia == MAXSHL) die("too many --via"); vias[nvia++] = argv[++k]; }
        else if (!strcmp(a, "--label") && k + 1 < argc) { if (nlabarg == MAXSHL) die("too many --label"); labs[nlabarg++] = argv[++k]; }
        else if (!strcmp(a, "--net") && k + 1 < argc) { if (nnets == 256) die("too many --net"); nets[nnets++] = argv[++k]; }
        else if (!strcmp(a, "--label-depth") && k + 1 < argc) g_label_depth = atol(argv[++k]);
        else if (!strcmp(a, "--jobs") && k + 1 < argc) jobs = atoi(argv[++k]);
        else if (!strcmp(a, "--top") && k + 1 < argc) top = argv[++k];
        else if (!strcmp(a, "--exact")) g_exact = 1;
        else if (!strcmp(a, "--drop-odd")) g_drop_odd = 1;
        else if (!strcmp(a, "--brief")) brief = 1;
        else if (a[0] == '-' && a[1] == '-') die("unknown option %s", a);
        else if (!in) in = a; else die("too many arguments");
    }
    for (int k = 0; k < nvia; k++) {
        const char *t = vias[k], *eq = strchr(t, '='), *c1 = eq ? strchr(eq, ':') : NULL, *c2 = c1 ? strchr(c1 + 1, ':') : NULL;
        if (!eq || eq == t || eq - t >= 48 || !c2) die("--via must look like VIA1=68/44:M1:M2");
        if (g_nlay == MAXSHL) die("at most %d layers", MAXSHL);
        NLay *l = &g_lay[g_nlay]; memset(l, 0, sizeof *l); memcpy(l->name, t, (size_t)(eq - t)); l->isvia = 1;
        char ld[64]; if (c1 - eq - 1 >= 64) die("--via must look like VIA1=68/44:M1:M2"); memcpy(ld, eq + 1, (size_t)(c1 - eq - 1)); ld[c1 - eq - 1] = 0;
        parse_ld(ld, &c.shl[g_nlay][0], &c.shl[g_nlay][1], "--via");
        l->lo = lay_find(c1 + 1, (u64)(c2 - c1 - 1)); l->hi = lay_find(c2 + 1, strlen(c2 + 1));
        if (l->lo < 0 || l->hi < 0 || g_lay[l->lo].isvia || g_lay[l->hi].isvia) die("--via %s names a metal that was not given with --metal", t);
        g_nlay++;
    }
    for (int k = 0; k < nlabarg; k++) {
        const char *t = labs[k], *eq = strchr(t, '='); char ld[64];
        if (!eq || eq - t >= 64) die("--label must look like 68/5=M1");
        memcpy(ld, t, (size_t)(eq - t)); ld[eq - t] = 0; parse_ld(ld, &g_lab[g_nlab].l, &g_lab[g_nlab].t, "--label");
        int m = lay_find(eq + 1, strlen(eq + 1)); if (m < 0 || g_lay[m].isvia) die("--label %s names a metal that was not given with --metal", t);
        g_lab[g_nlab++].metal = m;
    }
    if (!in || !g_nlay) die("usage: netcheck LAYOUT --metal NAME=L/D ... --via NAME=L/D:LOWER:UPPER ... --label L/T=METAL ... [--exact] [--drop-odd] [--label-depth N] [--net NAME] [--brief] [--top NAME] [--jobs N]");
    for (int a = 0; a < g_nlay; a++) for (int b = a + 1; b < g_nlay; b++) if (c.shl[a][0] == c.shl[b][0] && c.shl[a][1] == c.shl[b][1]) die("layer %llu/%llu is given twice", (unsigned long long)c.shl[a][0], (unsigned long long)c.shl[a][1]);
    if (jobs <= 0) { long nc = sysconf(_SC_NPROCESSORS_ONLN); jobs = nc > 0 ? (int)nc : 1; }
    g_jobs = jobs; g_c = &c; c.nshl = g_nlay; c.want_geo = 1; c.want_text = 1;
    double t0 = now();

    /* 1 read */
    int fd = open(in, O_RDONLY); if (fd < 0) die("cannot open %s: %s", in, strerror(errno));
    struct stat sb; if (fstat(fd, &sb)) die("cannot stat %s", in);
    c.n = (u64)sb.st_size; c.d = mmap(NULL, c.n ? c.n : 1, PROT_READ, MAP_PRIVATE, fd, 0); if (c.d == MAP_FAILED) die("cannot map %s: %s", in, strerror(errno));
    pthread_mutex_init(&c.mu, NULL);
    scan_top(&c); if (c.ncell == 0) die("no cells in file");
    read_tables(&c);
    Work w; w.c = &c; u32 nreal = c.ncell;
    w.order = xmalloc(sizeof(u32) * nreal); for (u32 k = 0; k < nreal; k++) w.order[k] = k;
    g_sort_ctx = &c; qsort(w.order, nreal, sizeof(u32), cmp_cell_desc);
    u64 nblk = 0;
    for (u32 k = 0; k < nreal; k++) { Cell *q = &c.cells[k]; if (q->usize >= BIG_CELL && q->nseg > 1) nblk += q->nseg; }
    w.blk = xmalloc((nblk ? nblk : 1) * sizeof *w.blk); nblk = 0;
    for (u32 k = 0; k < nreal; k++) { Cell *q = &c.cells[k]; if (q->usize >= BIG_CELL && q->nseg > 1) { q->buf = xmalloc(q->usize); q->owns = 1; for (u32 s = 0; s < q->nseg; s++) { w.blk[nblk].cell = k; w.blk[nblk].seg = s; nblk++; } } }
    par_for(nblk, task_inflate, &w);
    par_for(nreal, task_cell, &w);
    link_cells(&c);
    u32 *order = topo_order(&c);
    u8 *used = xcalloc(c.ncell, 1);
    for (u32 k = 0; k < c.ncell; k++) for (u64 p = 0; p < c.cells[k].npl; p++) if (c.cells[k].pl[p].child != NOCELL) used[c.cells[k].pl[p].child] = 1;
    u32 topi = NOCELL;
    if (top) { for (u32 k = 0; k < c.ncell; k++) if (!strcmp(c.cells[k].name, top)) { topi = k; break; } if (topi == NOCELL) die("top cell '%s' not found", top); }
    else { for (u32 k = 0; k < c.ncell; k++) if (!used[k] && !c.cells[k].ghost) { if (topi == NOCELL || c.cells[k].usize > c.cells[topi].usize) topi = k; } if (topi == NOCELL) die("every cell is placed by another cell"); }
    double t1 = now();

    /* 2 flatten */
    int nl = g_nlay; u64 approx = 0;
    g_cnt = xcalloc((u64)c.ncell * nl, 8); g_need = xcalloc(c.ncell, 1);
    for (u32 k = 0; k < c.ncell; k++) {
        u32 ci = order[k]; Cell *q = &c.cells[ci]; u64 *cn = g_cnt + (u64)ci * nl; int need = 0;
        own_counts(q, cn);
        for (u64 t = 0; t < q->ntxt && !need; t++) for (int j = 0; j < g_nlab; j++) if (g_lab[j].l == q->txt[t].layer && g_lab[j].t == q->txt[t].type) need = 1;
        for (u64 p = 0; p < q->npl; p++) {
            Place *pl = &q->pl[p]; if (pl->child == NOCELL) continue;
            u64 m = pl->rep ? q->reps[pl->rep - 1].nx * q->reps[pl->rep - 1].ny : 1; const u64 *ch = g_cnt + (u64)pl->child * nl;
            for (int l = 0; l < nl; l++) cn[l] += m * ch[l];
            if (g_need[pl->child]) need = 1;
        }
        for (int l = 0; l < nl; l++) if (cn[l]) need = 1;
        g_need[ci] = (u8)need;
    }
    u64 N = 0; for (int l = 0; l < nl; l++) { g_off[l] = N; g_cur[l] = N; N += g_cnt[(u64)topi * nl + l]; } g_off[nl] = N;
    if (N >= 0xFFFFFFF0ull) die("too many shapes after flattening (%llu)", (unsigned long long)N);
    g_box = xmalloc(16 * (N ? N : 1)); g_par = xmalloc(4 * (N ? N : 1)); g_oddbit = xcalloc(N / 8 + 1, 1);
    for (u64 k = 0; k < N; k++) g_par[k] = (u32)k;
    Tr id = {0, 0, 0}; flat(topi, id, 1, 0);
    for (int l = 0; l < nl; l++) if (g_cur[l] != g_off[l + 1]) die("internal: layer %s got %llu shapes, expected %llu", g_lay[l].name, (unsigned long long)(g_cur[l] - g_off[l]), (unsigned long long)(g_off[l + 1] - g_off[l]));
    for (u32 k = 0; k < c.ncell; k++) approx += c.cells[k].approx;       /* slanted paths, counted per cell as written */
    qsort(g_fo, g_nfo, sizeof(FOdd), cmp_fodd);
    for (u64 k = 0; k < g_nfo; k++) g_oddbit[g_fo[k].node >> 3] |= (u8)(1 << (g_fo[k].node & 7));
    g_nodd_flat = g_nfo;
    build_traps();
    double t2 = now();

    /* 3 + 4 connect */
    Grid *mg = xcalloc((size_t)nl, sizeof(Grid));
    for (int l = 0; l < nl; l++) if (!g_lay[l].isvia) { grid_build(&mg[l], g_off[l], g_off[l + 1] - g_off[l]); pairs(&mg[l], &mg[l], 1, 0, 1); }
    for (int l = 0; l < nl; l++) if (g_lay[l].isvia) {
        Grid vg; grid_build(&vg, g_off[l], g_off[l + 1] - g_off[l]);
        int ms[2] = {g_lay[l].lo, g_lay[l].hi};
        for (int s = 0; s < 2; s++) { pairs(&vg, &mg[ms[s]], 0, 1, 1); pairs(&mg[ms[s]], &vg, 0, 1, 0); }
        grid_free(&vg);
    }
    double t3 = now();

    /* 5 labels */
    u64 nfloat = 0;
    for (u64 k = 0; k < g_nlb; k++) {
        FLabel *lb = &g_lb[k]; const Grid *G = &mg[lb->metal]; u32 best = 0xFFFFFFFFu;
        for (int l = 0; l < NLEV; l++) {
            if (G->lv[l].e == G->lv[l].s) continue;
            i64 cx1 = lb->x >> l, cy1 = lb->y >> l;
            for (i64 cx = cx1 - 1; cx <= cx1; cx++) for (i64 cy = cy1 - 1; cy <= cy1; cy++) {
                u64 key = cell_key(cx, cy); const GEnt *end, *e = grid_cell(G, l, key, &end);
                for (; e && e < end && e->key == key; e++) {
                    const i32 *b = g_box + 4 * (u64)e->node;
                    if (b[0] <= lb->x && lb->x <= b[2] && b[1] <= lb->y && lb->y <= b[3] && e->node < best && (!g_exact || point_on(e->node, lb->x, lb->y))) best = e->node;
                }
            }
        }
        if (best == 0xFFFFFFFFu) { lb->hit = 0; nfloat++; } else { lb->hit = 1; lb->node = uf_find(best); }
    }
    qsort(g_lb, g_nlb, sizeof(FLabel), cmp_label_root);
    u64 nhit = g_nlb - nfloat; Group *gr = xcalloc(nhit ? nhit : 1, sizeof(Group)); u64 ng = 0;
    for (u64 k = 0; k < nhit; k++) {
        if (!ng || gr[ng - 1].root != g_lb[k].node) { gr[ng].root = g_lb[k].node; gr[ng].lab0 = k; gr[ng].nlab = 0; ng++; }
        gr[ng - 1].nlab++;
    }
    u64 all_groups = 0;
    for (u64 n = 0; n < N; n++) {
        u32 r = uf_find((u32)n); if (r == n) all_groups++;
        u64 lo = 0, hi = ng; while (lo < hi) { u64 m = (lo + hi) / 2; if (gr[m].root < r) lo = m + 1; else hi = m; }
        if (lo == ng || gr[lo].root != r) continue;
        Group *g = &gr[lo]; const i32 *b = g_box + 4 * n; int l = 0; while (n >= g_off[l + 1]) l++;
        int has = 0; for (int j = 0; j < nl; j++) if (g->per[j]) has = 1;
        if (!has) { g->box[0] = b[0]; g->box[1] = b[1]; g->box[2] = b[2]; g->box[3] = b[3]; }
        else { if (b[0] < g->box[0]) g->box[0] = b[0]; if (b[1] < g->box[1]) g->box[1] = b[1]; if (b[2] > g->box[2]) g->box[2] = b[2]; if (b[3] > g->box[3]) g->box[3] = b[3]; }
        g->per[l]++;
    }
    for (u64 k = 0; k < ng; k++) {
        Group *g = &gr[k]; g->names = xmalloc(sizeof(char *) * g->nlab);
        for (u64 j = 0; j < g->nlab; j++) g->names[j] = g_lb[g->lab0 + j].name;
        qsort(g->names, g->nlab, sizeof(char *), cmp_str);
        int m = 0; for (u64 j = 0; j < g->nlab; j++) if (!m || strcmp(g->names[m - 1], g->names[j])) g->names[m++] = g->names[j];
        g->nnames = m;
    }
    /* labels of a group keep their place in g_lb, so sort groups through an index of copies */
    FLabel *lbc = xmalloc(sizeof(FLabel) * (g_nlb ? g_nlb : 1)); memcpy(lbc, g_lb, sizeof(FLabel) * g_nlb);
    qsort(gr, ng, sizeof(Group), cmp_group);
    for (u64 k = 0; k < ng; k++) { gr[k].id = (int)k + 1; qsort(lbc + gr[k].lab0, gr[k].nlab, sizeof(FLabel), cmp_label); }
    qsort(lbc + nhit, nfloat, sizeof(FLabel), cmp_label);
    double t4 = now();

    /* names: shorts, opens */
    u64 nshort = 0, nopen = 0;
    for (u64 k = 0; k < ng; k++) if (gr[k].nnames > 1) nshort++;
    typedef struct { const char *name; int gid; } NG;
    u64 nng = 0; for (u64 k = 0; k < ng; k++) nng += (u64)gr[k].nnames;
    NG *nmap = xmalloc(sizeof(NG) * (nng ? nng : 1)); nng = 0;
    for (u64 k = 0; k < ng; k++) for (int j = 0; j < gr[k].nnames; j++) { nmap[nng].name = gr[k].names[j]; nmap[nng].gid = gr[k].id; nng++; }
    for (u64 i = 1; i < nng; i++) { NG v = nmap[i]; u64 j = i; while (j > 0 && (strcmp(nmap[j - 1].name, v.name) > 0 || (!strcmp(nmap[j - 1].name, v.name) && nmap[j - 1].gid > v.gid))) { nmap[j] = nmap[j - 1]; j--; } nmap[j] = v; }
    for (u64 i = 0; i < nng;) { u64 j = i; while (j < nng && !strcmp(nmap[j].name, nmap[i].name)) j++; if (j - i > 1) nopen++; i = j; }

    if (g_toobig) fprintf(stderr, "warning: %llu contacts involve outlines too large for the exact test; the box answer was kept for them\n", (unsigned long long)g_toobig);
    if (brief) {
        printf("shapes: ");
        for (int l = 0; l < nl; l++) printf("%s%s %llu", l ? ", " : "", g_lay[l].name, (unsigned long long)(g_off[l + 1] - g_off[l]));
        printf("   labels used: %llu   groups: %llu (with a label: %llu)\n", (unsigned long long)g_nlb, (unsigned long long)all_groups, (unsigned long long)ng);
        printf("found: %llu short, %llu open, %llu floating label, %llu slanted paths; shapes whose box is not their outline: %llu", (unsigned long long)nshort, (unsigned long long)nopen, (unsigned long long)nfloat, (unsigned long long)approx, (unsigned long long)g_nodd_flat);
        if (g_drop_odd) printf(" (left out)"); else if (g_exact) printf(" (real outline used: %llu checks; still only a box: %llu)", (unsigned long long)g_exact_tests, (unsigned long long)g_boxed);
        printf("\ntime: read %.1fs, flatten %.1fs, connect %.1fs, labels %.1fs, total %.1fs\n", t1 - t0, t2 - t1, t3 - t2, t4 - t3, t4 - t0);
        return (nshort || nopen) ? 1 : 0;
    }
    if (nnets) {
        const char **miss = xmalloc(sizeof(char *) * (size_t)nnets); int nmiss = 0;
        for (int k = 0; k < nnets; k++) {
            int known = 0; for (u64 j = 0; j < g_nlb && !known; j++) if (!strcmp(lbc[j].name, nets[k])) known = 1;
            for (int j = 0; j < nmiss; j++) if (!strcmp(miss[j], nets[k])) known = 1;
            if (!known) miss[nmiss++] = nets[k];
        }
        if (nmiss) {
            const char **all = xmalloc(sizeof(char *) * (g_nlb ? g_nlb : 1));
            for (u64 j = 0; j < g_nlb; j++) all[j] = lbc[j].name;
            qsort(miss, (size_t)nmiss, sizeof(char *), cmp_str); qsort(all, g_nlb, sizeof(char *), cmp_str);
            printf("no label named ");
            for (int j = 0; j < nmiss; j++) printf("%s%s", j ? ", " : "", miss[j]);
            printf(" in this layout (labels found: ");
            int first = 1;
            for (u64 j = 0; j < g_nlb; j++) if (!j || strcmp(all[j], all[j - 1])) { printf("%s%s", first ? "" : ", ", all[j]); first = 0; }
            printf(")\n");
            return 2;
        }
    }
#define WANTED(nm) wanted(nets, nnets, (nm))
    u64 shown = 0, shown_short = 0, shown_open = 0, shown_float = 0;
    u8 *show = xcalloc(ng ? ng : 1, 1);
    for (u64 k = 0; k < ng; k++) { for (int j = 0; j < gr[k].nnames; j++) if (WANTED(gr[k].names[j])) show[k] = 1; if (show[k]) { shown++; if (gr[k].nnames > 1) shown_short++; } }
    printf("top cell: %s   shapes: ", c.cells[topi].name);
    for (int l = 0; l < nl; l++) printf("%s%s %llu", l ? ", " : "", g_lay[l].name, (unsigned long long)(g_off[l + 1] - g_off[l]));
    printf("   groups with a label: %llu, without: %llu\n", (unsigned long long)shown, (unsigned long long)(all_groups - ng));
    if (approx) printf("! %llu paths have a slanted segment: their box is an outer bound, so contacts found through them may be false\n", (unsigned long long)approx);
    for (u64 k = 0; k < ng; k++) {
        if (!show[k]) continue;
        Group *g = &gr[k]; char nm[1024]; size_t o = 0; nm[0] = 0;
        for (int j = 0; j < g->nnames; j++) { int w_ = snprintf(nm + o, sizeof nm - o, "%s%s", j ? "+" : "", g->names[j]); if (w_ < 0 || (size_t)w_ >= sizeof nm - o) break; o += (size_t)w_; }
        printf("%s group %-2d %-12s box (%lld,%lld)-(%lld,%lld)  ", g->nnames > 1 ? "SHORT" : "ok   ", g->id, nm, (long long)g->box[0], (long long)g->box[1], (long long)g->box[2], (long long)g->box[3]);
        print_shapes(g->per); printf("\n");
        for (u64 j = 0; j < g->nlab; j++) { FLabel *l = &lbc[g->lab0 + j]; printf("        label %-6s on %-4s at (%lld, %lld)\n", l->name, g_lay[l->metal].name, (long long)l->x, (long long)l->y); }
    }
    for (u64 i = 0; i < nng;) {
        u64 j = i; while (j < nng && !strcmp(nmap[j].name, nmap[i].name)) j++;
        if (j - i > 1 && WANTED(nmap[i].name)) {
            shown_open++;
            printf("OPEN  %s is on %llu separate groups: ", nmap[i].name, (unsigned long long)(j - i));
            for (u64 z = i; z < j; z++) printf("%s%d", z > i ? ", " : "", nmap[z].gid);
            printf("\n");
        }
        i = j;
    }
    for (u64 k = nhit; k < g_nlb; k++) if (WANTED(lbc[k].name)) { shown_float++; printf("FLOAT label %s for %s at (%lld, %lld) is not on any %s shape\n", lbc[k].name, g_lay[lbc[k].metal].name, (long long)lbc[k].x, (long long)lbc[k].y, g_lay[lbc[k].metal].name); }
    printf("summary: %llu short, %llu open, %llu floating label\n", (unsigned long long)shown_short, (unsigned long long)shown_open, (unsigned long long)shown_float);
    return (shown_short || shown_open) ? 1 : 0;
}
