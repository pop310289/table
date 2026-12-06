#!/usr/bin/env python3
"""Open / short screening on a layout: metal shapes that touch are grouped, and the groups are matched with text labels.
Standard library only; table.py must sit next to this file.

    python3 check.py layers LAYOUT
    python3 check.py check  LAYOUT --metal M1=68/20 --metal M2=69/20 --via VIA1=68/44:M1:M2 --label 68/5=M1 --label 69/5=M2
                            [--exact] [--drop-odd] [--label-depth N] [--net NAME]... [--list] [--brief] [--why NAME_A NAME_B]
    python3 check.py trace  LAYOUT DB --metal ... --via ... --label ... --net NAME [--exact] [--drop-odd] [--limit N] [--list]

Rules:
  same metal layer: two shapes are connected when they overlap or share a piece of edge (longer than a point). Meeting at one corner point is not a connection.
  via: connected to the metal below and above when it overlaps each of them with area; touching an edge is not enough. Two metals crossing without a via are not connected.
  label: belongs to the shape of its metal layer that contains the point (edges included); a label on no shape is a floating label.
  short = one group carries two or more different names; open = one name sits on two or more groups.

check flattens the whole design in memory: fine for a block, slow and large for a full chip (check.c does the same work in C).
trace follows one named net outward from its label through range queries on a database built by table.py: little memory, but slow for large nets.
Without --exact every shape is its box: polygons, trapezoids and bent paths may then be reported as touching when they are not (their number is printed).
With --exact their real outline is used. Slanted paths are always their box. Zero-width spikes of a polygon are not metal. Self-crossing polygons are not supported.
Only TEXT records are read as labels, not properties.
"""
import argparse
import collections
import os
import shutil
import sqlite3
import sys
import tempfile
import time
from fractions import Fraction

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import table as E  # noqa: E402


class _All(object):
    def __contains__(self, key):
        return True


def read_cells(path, want=None):
    """Returns (top name, {cell name: {'shapes': {(layer, datatype): [box...]}, 'texts': [(string, layer, type, x, y)...], 'kids': [(child name, x, y, orientation)...]}}, number of inexact shapes)."""
    tmp = tempfile.mkdtemp(prefix='check_')
    try:
        db = os.path.join(tmp, 'h.db')
        E.hbuild(path, db, quiet=True)
        c = sqlite3.connect(db)
        names = dict(c.execute('select id, name from cell'))
        top = dict(c.execute('select key, value from meta'))['top']
        cells = {n: {'shapes': {}, 'texts': [], 'kids': []} for n in names.values()}
        for parent, child, x, y, ori in c.execute('select parent, child, x, y, ori from place'):
            if child in names:
                cells[names[parent]]['kids'].append((names[child], x, y, ori))
        c.close()
        unit, items, plist, segs, size = E.plan(path)
        E._init(path, tmp, frozenset(), None)
        tabs = {5: []}
        for k, seg in enumerate(segs[None]):
            tabs[5] += E.job_table((k, seg))[1][5]
        tname = E.resolve_names(tabs[5])
        approx = 0
        for n, (k, _) in enumerate(plist, 1):
            texts = []; odd = []
            got, ap = E.scan_shapes(b''.join(E.load(s) for s in segs[k]), _All() if want is None else want, texts, odd)
            approx += ap
            cell = cells[names[n]]
            for ld, arr in got.items():
                cell['shapes'][ld] = [tuple(arr[i:i + 4]) for i in range(0, len(arr), 4)]
            cell['odd'] = {(l, d, q): geo for l, d, q, geo in odd}      # (layer, datatype, index of the box) -> real outline (vertices of one or more polygons); None = only known that the box is not exact
            cell['texts'] = [(tname.get(s, '#%d' % s) if isinstance(s, int) else s, l, t, x, y) for s, l, t, x, y in texts]
        E._G.pop('f').close()
        return top, cells, approx
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def clean_poly(poly):
    """Drop repeated points and zero-width spikes (a vertex where the outline goes out and comes back along the same line): that part has no area and is not metal. Left as it is when fewer than three points would remain."""
    p = list(poly)
    while len(p) >= 3:
        for i in range(len(p)):
            a, b, c = p[i - 1], p[i], p[(i + 1) % len(p)]
            ux, uy, vx, vy = b[0] - a[0], b[1] - a[1], c[0] - b[0], c[1] - b[1]
            if (ux == 0 and uy == 0) or (ux * vy == uy * vx and ux * vx + uy * vy < 0):
                del p[i]
                break
        else:
            return p
    return list(poly)


def geo_top(geo, tr):
    """Outline in cell coordinates -> top coordinates, spikes removed."""
    return [clean_poly(pg if tr is None else [E.box_fwd((vx, vy, vx, vy), *tr)[:2] for vx, vy in pg]) for pg in geo]


def flatten(top, cells, want_layers, want_text, label_depth=None, drop_odd=False, exact=False):
    """Flatten the whole design to top coordinates. Returns ([(layer key, box, cell, path, odd, outline)...], [(string, layer key, x, y, path)...])."""
    shapes = []; texts = []

    def rec(name, tr, path, depth):
        cell = cells[name]
        for ld, boxes in cell['shapes'].items():
            if ld in want_layers:
                odd = cell.get('odd', ())
                for q, b in enumerate(boxes):
                    isodd = (ld[0], ld[1], q) in odd
                    if not (drop_odd and isodd):
                        geo = odd[(ld[0], ld[1], q)] if exact and isodd else None       # the real outline, moved to top coordinates
                        if geo:
                            geo = geo_top(geo, tr)
                        shapes.append((ld, b if tr is None else E.box_fwd(b, *tr), name, path, isodd, geo))
        for s, l, t, x, y in cell['texts']:
            if (l, t) in want_text and (label_depth is None or depth <= label_depth):      # label_depth: only labels this many levels below the top (0 = the top cell only). Names in deeper cells are local names and repeat from cell to cell
                if tr is not None:
                    x, y = E.box_fwd((x, y, x, y), *tr)[:2]
                texts.append((s, (l, t), x, y, path))
        if depth < 64:
            for k, (child, x, y, ori) in enumerate(cell['kids']):
                rec(child, (x, y, ori) if tr is None else E.tr_mul(tr, (x, y, ori)), path + '/' + child if path else child, depth + 1)
    rec(top, None, '', 0)
    return shapes, texts


def _levels(boxes, T0):
    """Grids in levels: each box goes to the level whose cell is not smaller than the box, so it covers at most 2x2 cells there. Returns (level of each box, {level: {(gx, gy): [index...]}})."""
    lev = []; grids = {}
    for j, b in enumerate(boxes):
        d = max(b[2] - b[0], b[3] - b[1], 1); L = 0; T = T0
        while T < d:
            T *= 4; L += 1
        lev.append(L)
        g = grids.setdefault(L, {})
        for gx in range(b[0] // T, b[2] // T + 1):
            for gy in range(b[1] // T, b[3] // T + 1):
                g.setdefault((gx, gy), []).append(j)
    return lev, grids


def _query(a, La, grids, T0, strict):
    """Box a (level La) looks into the cells of the other list at levels >= La (> La when strict): there a covers only a few cells as well."""
    for L, g in grids.items():
        if L < La or (strict and L == La):
            continue
        T = T0 * 4 ** L
        for gx in range(a[0] // T, a[2] // T + 1):
            for gy in range(a[1] // T, a[3] // T + 1):
                for j in g.get((gx, gy), ()):
                    yield j


def _pairs(a_boxes, b_boxes, same):
    """Yield the pairs (i, j) that may touch; the caller decides. same = both sides are the same list (each pair once).
    With boxes of very different sizes (short vias and power straps across the whole chip) a grid of one cell size would register a large box in thousands of cells; hence the levels."""
    if not a_boxes or not b_boxes:
        return
    dims = sorted(max(b[2] - b[0], b[3] - b[1]) for b in a_boxes)
    T0 = max(1, dims[len(dims) // 2])
    lb, gb = _levels(b_boxes, T0)
    if same:
        for i, a in enumerate(a_boxes):
            seen = set()
            for j in _query(a, lb[i], gb, T0, False):      # the other side is at my level or coarser; at the same level only i<j is kept so no pair comes twice
                if j != i and j not in seen and (lb[j] > lb[i] or j > i):
                    seen.add(j)
                    yield (i, j) if i < j else (j, i)
        return
    la, ga = _levels(a_boxes, T0)
    for i, a in enumerate(a_boxes):
        seen = set()
        for j in _query(a, la[i], gb, T0, False):
            if j not in seen:
                seen.add(j)
                yield i, j
    for j, b in enumerate(b_boxes):
        seen = set()
        for i in _query(b, lb[j], ga, T0, True):
            if i not in seen:
                seen.add(i)
                yield i, j


def touch_same_layer(a, b):
    w = min(a[2], b[2]) - max(a[0], b[0]); h = min(a[3], b[3]) - max(a[1], b[1])
    return w >= 0 and h >= 0 and (w > 0 or h > 0)       # overlap or a shared piece of edge; one corner point does not count


# ---------- real outlines (polygons) against rectangles and polygons: integers and fractions only, no rounding ----------
def clip_area2(poly, r):
    """Twice the signed area of polygon ^ rectangle r (only whether it is 0 matters). Clipped edge by edge; fine for concave polygons (the extra back-and-forth edges cancel)."""
    pts = [(Fraction(x), Fraction(y)) for x, y in poly]
    for axis, lim, keep_ge in ((0, r[0], True), (0, r[2], False), (1, r[1], True), (1, r[3], False)):
        out = []
        n = len(pts)
        for k in range(n):
            a = pts[k]; b = pts[(k + 1) % n]
            ina = a[axis] >= lim if keep_ge else a[axis] <= lim
            inb = b[axis] >= lim if keep_ge else b[axis] <= lim
            if ina:
                out.append(a)
            if ina != inb:
                t = (lim - a[axis]) / (b[axis] - a[axis])
                out.append((a[0] + t * (b[0] - a[0]), a[1] + t * (b[1] - a[1])))
        pts = out
        if len(pts) < 3:
            return 0
    return sum(pts[k][0] * pts[(k + 1) % len(pts)][1] - pts[(k + 1) % len(pts)][0] * pts[k][1] for k in range(len(pts)))


def _edges(poly):
    return [(poly[k], poly[(k + 1) % len(poly)]) for k in range(len(poly)) if poly[k] != poly[(k + 1) % len(poly)]]


def _share_edge(A, B):
    """Do two polygons share a piece of edge longer than a point (on the same line and overlapping)?"""
    for (a, b) in _edges(A):
        dx, dy = b[0] - a[0], b[1] - a[1]
        for (c, d) in _edges(B):
            ex, ey = d[0] - c[0], d[1] - c[1]
            if dx * ey - dy * ex != 0 or dx * (c[1] - a[1]) - dy * (c[0] - a[0]) != 0:
                continue          # not parallel, or parallel on different lines
            # project onto this line: a = 0, b = len2; does the projection of [c, d] overlap [0, len2] with positive length
            len2 = dx * dx + dy * dy
            tc = (c[0] - a[0]) * dx + (c[1] - a[1]) * dy; td = (d[0] - a[0]) * dx + (d[1] - a[1]) * dy
            if min(max(tc, td), len2) - max(min(tc, td), 0) > 0:
                return True
    return False


def _spans(poly, ym):
    """The spans [(x in, x out)...] where the horizontal line y = ym (through no vertex) cuts the polygon."""
    xs = []
    for a, b in _edges(poly):
        if (a[1] < ym) != (b[1] < ym):
            xs.append(a[0] + Fraction(ym - a[1]) * (b[0] - a[0]) / (b[1] - a[1]))
    xs.sort()
    return [(xs[k], xs[k + 1]) for k in range(0, len(xs) - 1, 2)]


def polys_overlap_area(A, B):
    """Do two polygons (concave allowed) overlap with area? The y of every vertex and edge crossing cuts the plane into bands; inside a band edges do not cross, so the spans on its middle line are compared."""
    ys = set(Fraction(p[1]) for p in A) | set(Fraction(p[1]) for p in B)
    for a, b in _edges(A):
        for c, d in _edges(B):
            den = (b[0] - a[0]) * (d[1] - c[1]) - (b[1] - a[1]) * (d[0] - c[0])
            if den:
                t = Fraction((c[0] - a[0]) * (d[1] - c[1]) - (c[1] - a[1]) * (d[0] - c[0]), den)
                if 0 <= t <= 1:
                    ys.add(a[1] + t * (b[1] - a[1]))
    ys = sorted(ys)
    for k in range(len(ys) - 1):
        ym = (ys[k] + ys[k + 1]) / 2
        sa = _spans(A, ym)
        if not sa:
            continue
        for b0, b1 in _spans(B, ym):
            for a0, a1 in sa:
                if min(a1, b1) > max(a0, b0):
                    return True
    return False


def _as_polys(box, geo):
    return geo if geo else [[(box[0], box[1]), (box[2], box[1]), (box[2], box[3]), (box[0], box[3])]]


def geo_touch(a_box, a_geo, b_box, b_geo, need_area):
    """Contact on the real outlines. geo = vertices of one or more polygons, or None (the box itself). need_area=True is the via rule (overlap with area), False the same-layer rule (overlap or a shared piece of edge)."""
    if not a_geo and not b_geo:
        return touch_via(a_box, b_box) if need_area else touch_same_layer(a_box, b_box)
    for pa in _as_polys(a_box, a_geo):
        for pb in _as_polys(b_box, b_geo):
            if not b_geo:
                hit = clip_area2(pa, b_box) != 0
            elif not a_geo:
                hit = clip_area2(pb, a_box) != 0
            else:
                hit = polys_overlap_area(pa, pb)
            if hit or (not need_area and _share_edge(pa, pb)):
                return True
    return False


def point_in_geo(x, y, geo):
    """Is the point on the shape (edges included)?"""
    for poly in geo:
        inside = False
        for a, b in _edges(poly):
            if (b[0] - a[0]) * (y - a[1]) == (b[1] - a[1]) * (x - a[0]) and min(a[0], b[0]) <= x <= max(a[0], b[0]) and min(a[1], b[1]) <= y <= max(a[1], b[1]):
                return True       # on an edge
            if (a[1] > y) != (b[1] > y) and (x - a[0]) * (b[1] - a[1]) * (1 if b[1] > a[1] else -1) < (b[0] - a[0]) * (y - a[1]) * (1 if b[1] > a[1] else -1):
                inside = not inside
        if inside:
            return True
    return False


def touch_via(a, b):
    return min(a[2], b[2]) - max(a[0], b[0]) > 0 and min(a[3], b[3]) - max(a[1], b[1]) > 0      # must overlap with area


def check(path, metals, vias, labels, pairs=_pairs, label_depth=None, drop_odd=False, edges=None, exact=False):
    """metals = {name: (layer, datatype)}; vias = {name: ((layer, datatype), lower metal name, upper metal name)}; labels = {(layer, texttype): metal name}.
    Returns {'groups', 'shorts', 'opens', 'floating', 'counts', 'approx', ...}."""
    t0 = time.time()
    lay = dict(metals); lay.update({v: d[0] for v, d in vias.items()})
    byld = {ld: n for n, ld in lay.items()}
    top, cells, approx = read_cells(path, frozenset(byld))
    t1 = time.time()
    shapes, texts = flatten(top, cells, set(byld), set(labels), label_depth, drop_odd, exact)
    t2 = time.time()
    idx = collections.defaultdict(list)          # layer name -> node numbers on that layer
    for n, (ld, box, cell, cpath, isodd, geo_) in enumerate(shapes):
        idx[byld[ld]].append(n)
    parent = list(range(len(shapes)))

    def find(x):
        while parent[x] != x:
            parent[x] = parent[parent[x]]
            x = parent[x]
        return x

    def union(a, b):
        a, b = find(a), find(b)
        if a != b:
            parent[max(a, b)] = min(a, b)
    box = lambda n: shapes[n][1]
    geo = lambda n: shapes[n][5]
    nexact = [0]

    def really(i, j, need_area):       # after the boxes say they may touch: when either is not a rectangle, confirm on the real outline
        if not (geo(i) or geo(j)):
            return True
        nexact[0] += 1
        return geo_touch(box(i), geo(i), box(j), geo(j), need_area)
    for m in metals:
        ids = idx[m]; bx = [box(n) for n in ids]
        for i, j in pairs(bx, bx, True):
            if touch_same_layer(bx[i], bx[j]) and really(ids[i], ids[j], False):
                union(ids[i], ids[j])
                if edges is not None:
                    edges.append((ids[i], ids[j]))
    for v, (_, lo, hi) in vias.items():
        vids = idx[v]; vb = [box(n) for n in vids]
        for m in (lo, hi):
            ids = idx[m]; bx = [box(n) for n in ids]
            for i, j in pairs(vb, bx, False):
                if touch_via(vb[i], bx[j]) and really(vids[i], ids[j], True):
                    union(vids[i], ids[j])
                    if edges is not None:
                        edges.append((vids[i], ids[j]))
    t3 = time.time()
    names = collections.defaultdict(list); floating = []; label_shape = {}
    lgrid = {}        # one grid per metal layer; a label is compared only with the boxes in its cell
    for m in set(labels.values()):
        bxs = [box(n) for n in idx[m]]
        T = max(1, sorted(max(b[2] - b[0], b[3] - b[1]) for b in bxs)[len(bxs) // 2]) if bxs else 1
        g = collections.defaultdict(list)
        for n, b in zip(idx[m], bxs):
            if (b[2] // T - b[0] // T + 1) * (b[3] // T - b[1] // T + 1) > 4096:
                g[None].append(n)       # very large boxes are not registered cell by cell; every label is compared with them directly
                continue
            for gx in range(b[0] // T, b[2] // T + 1):
                for gy in range(b[1] // T, b[3] // T + 1):
                    g[(gx, gy)].append(n)
        lgrid[m] = (T, g)
    for s, ld, x, y, tpath in texts:
        m = labels[ld]; hit = None
        T, g = lgrid[m]
        for n in g.get((x // T, y // T), []) + g.get(None, []):
            b = box(n)
            if b[0] <= x <= b[2] and b[1] <= y <= b[3] and (not geo(n) or point_in_geo(x, y, geo(n))):
                hit = n
                break
        if hit is None:
            floating.append((s, m, x, y))
        else:
            names[find(hit)].append((s, m, x, y))
            label_shape.setdefault(s, hit)
    members = collections.defaultdict(list)
    for n in range(len(shapes)):
        members[find(n)].append(n)
    groups = []
    for root, lab in sorted(names.items()):
        mem = members[root]
        bb = (min(box(n)[0] for n in mem), min(box(n)[1] for n in mem), max(box(n)[2] for n in mem), max(box(n)[3] for n in mem))
        per = collections.Counter(byld[shapes[n][0]] for n in mem)
        groups.append({'id': len(groups) + 1, 'names': sorted(set(l[0] for l in lab)), 'labels': sorted(lab), 'box': bb, 'shapes': dict(per)})
    shorts = [g for g in groups if len(g['names']) > 1]
    where = collections.defaultdict(list)
    for g in groups:
        for nm in g['names']:
            where[nm].append(g['id'])
    opens = {nm: ids for nm, ids in sorted(where.items()) if len(ids) > 1}
    gid = {}
    for g, (root, _) in zip(groups, sorted(names.items())):
        gid[root] = g['id']
    drawn = [(byld[shapes[n][0]], box(n), gid.get(find(n), 0)) for n in range(len(shapes))]      # every shape: layer name, box, its group (0 = a group without a label)
    t4 = time.time()
    dbg = {'raw': shapes, 'label_shape': label_shape, 'byld': byld} if edges is not None else None
    return {'dbg': dbg, 'odd': sum(1 for sh in shapes if sh[4]), 'exact_tests': nexact[0], 'boxed': sum(1 for sh in shapes if sh[4] and not sh[5]), 'sec': {'read': t1 - t0, 'flatten': t2 - t1, 'connect': t3 - t2, 'labels': t4 - t3}, 'texts': len(texts), 'all_groups': len(members), 'top': top, 'groups': groups, 'shorts': shorts, 'opens': opens, 'floating': sorted(floating), 'approx': approx, 'shapes': drawn,
            'counts': {m: len(idx[m]) for m in lay}, 'unlabelled': len(members) - len(names)}


def explain(path, metals, vias, labels, a, b, label_depth=None):
    """Why are the names a and b in one group: the shortest chain of shapes from the shape under a's label to the one under b's. Returns [(layer name, box, cell, path, box is not the outline)...], or None when they are not connected."""
    edges = []
    r = check(path, metals, vias, labels, label_depth=label_depth, edges=edges)
    d = r['dbg']
    if a not in d['label_shape'] or b not in d['label_shape']:
        raise ValueError('no label named %s' % (a if a not in d['label_shape'] else b))
    adj = collections.defaultdict(list)
    for u, v in edges:
        adj[u].append(v); adj[v].append(u)
    src, dst = d['label_shape'][a], d['label_shape'][b]
    prev = {src: None}; q = collections.deque([src])
    while q:
        u = q.popleft()
        if u == dst:
            break
        for v in adj[u]:
            if v not in prev:
                prev[v] = u; q.append(v)
    if dst not in prev:
        return None
    out = []; u = dst
    while u is not None:
        ld, box, cell, cpath, isodd = d['raw'][u][:5]
        out.append((d['byld'][ld], box, cell, cpath, isodd)); u = prev[u]
    return out[::-1]


# ---------- follow one net: outward from its label, without flattening the design ----------
def _has_geo(db):
    """Do the shape files of this database hold real outlines (older ones hold boxes only)?"""
    import glob
    files = glob.glob(E.shapes_dir(db) + '/s_*.db')
    for f in files:
        c = sqlite3.connect(f)
        try:
            if 'geo' not in [r[1] for r in c.execute('pragma table_info(odd)')]:
                return False
        finally:
            c.close()
    return bool(files)


def net_db(path, db, layers_needed, quiet=True):
    """Make sure the database exists, holds the shapes of these layers and holds real outlines (built when not). Returns whether it was rebuilt."""
    if os.path.isfile(db):
        try:
            if set(layers_needed) <= set(E.shape_layers(db)) and _has_geo(db):
                return False
        except (ValueError, sqlite3.Error):
            pass
    E.hbuild(path, db, quiet=quiet, parts=True, shapes=sorted(layers_needed))
    return True


def labels_near_top(path, db, label_layers, depth):
    """Labels in the cells at most depth levels below the top, in top coordinates: [(string, (layer, type), x, y)...]. Only those cells are decoded, not the whole file."""
    c, meta, cellrow = E._hopen(db)
    fetch, close = E._place_fetch(db, c, meta)
    todo = [(meta['top_id'], None, 0)]; inst = []
    while todo:
        cid, tr, d = todo.pop()
        inst.append((cid, tr))
        if d < depth:
            for child, x, y, ori in fetch(cid, 'select child, x, y, ori from place where parent=:p', {'p': cid}):
                if child in cellrow:
                    todo.append((child, (x, y, ori) if tr is None else E.tr_mul(tr, (x, y, ori)), d + 1))
    close()
    unit, items, plist, segs, size = E.plan(path)
    tmp = tempfile.mkdtemp(prefix='check_')
    try:
        E._init(path, tmp, frozenset(), None)
        tabs = []
        for k, seg in enumerate(segs[None]):
            tabs += E.job_table((k, seg))[1][5]
        tname = E.resolve_names(tabs)
        cache = {}; out = []
        for cid, tr in inst:
            if cid not in cache:
                texts = []
                E.scan_shapes(b''.join(E.load(sg) for sg in segs[plist[cid - 1][0]]), frozenset(), texts)
                cache[cid] = [(tname.get(t[0], '#%d' % t[0]) if isinstance(t[0], int) else t[0], (t[1], t[2]), t[3], t[4]) for t in texts if (t[1], t[2]) in label_layers]
            for nm, ld, x, y in cache[cid]:
                if tr is not None:
                    x, y = E.box_fwd((x, y, x, y), *tr)[:2]
                out.append((nm, ld, x, y))
        E._G.pop('f').close()
        return out
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def odd_boxes(db):
    """{(cell name, layer, datatype, box in cell coordinates): real outline}: the shapes whose box is not their outline.
    Outline = vertices of one or more polygons (cell coordinates); None = only known that the box is not exact (slanted path, or a database built by an older version)."""
    import glob
    import json
    c = sqlite3.connect(db); names = dict(c.execute('select id, name from cell')); c.close()
    out = {}
    for f in glob.glob(E.shapes_dir(db) + '/s_*.db'):
        c = sqlite3.connect(f)
        if c.execute("select count(*) from sqlite_master where name='odd'").fetchone()[0]:
            has = 'geo' in [r[1] for r in c.execute('pragma table_info(odd)')]
            for row in c.execute('select cell, layer, dtype, x0, y0, x1, y1%s from odd' % (', geo' if has else '')):
                g = json.loads(row[7]) if has and row[7] else None
                out[(names[row[0]], row[1], row[2], tuple(row[3:7]))] = None if g is None else [[tuple(v) for v in pg] for pg in g]
        c.close()
    return out


def trace(path, db, metals, vias, labels, name, label_depth=1, drop_odd=False, limit=0, exact=False):
    """Follow the net called name: start at the shape under its label and collect the shapes that touch, ring by ring (range queries on the database, no flattening).
    Returns {'pieces': [{'labels', 'shapes': {layer name: count}, 'box', 'others': other names found on this piece, 'odd': shapes on it whose box is not their outline, 'members'}...],
                'open': the name is on two or more pieces, 'short': another name is on it, 'floating', 'queries', 'sec', 'cut': stopped early because of limit}."""
    t0 = time.time()
    lay = dict(metals); lay.update({v: d[0] for v, d in vias.items()})
    nbr = {m: [(m, touch_same_layer)] for m in metals}
    for v, (_, lo, hi) in vias.items():
        nbr[v] = [(lo, touch_via), (hi, touch_via)]
        nbr[lo].append((v, touch_via)); nbr[hi].append((v, touch_via))
    labs = labels_near_top(path, db, set(labels), label_depth)
    odd = odd_boxes(db)
    queries = [0]; keep = {}

    def at(layer_name, box):
        queries[0] += 1
        l, d = lay[layer_name]
        for tb, cname, cpath, lb, tr in E.hshapes(db, box[0], box[1], box[2], box[3], (l, d), local=True, keep=keep):
            ok = (cname, l, d, tuple(lb))
            isodd = ok in odd
            if not (drop_odd and isodd):
                k = (layer_name, tuple(tb), cname, cpath)
                if exact and isodd and k not in geos:
                    g = odd[ok]
                    if g is None:
                        boxed.add(k)
                    else:
                        geos[k] = geo_top(g, tr)      # the real outline, moved to top coordinates
                yield k, isodd
    geos = {}; boxed = set(); nexact = [0]

    def touch(rule, a, b):       # after the boxes say they touch: when either is not a rectangle, confirm on the real outline
        if not rule(a[1], b[1]):
            return False
        ga, gb = geos.get(a), geos.get(b)
        if not (ga or gb):
            return True
        nexact[0] += 1
        return geo_touch(a[1], ga, b[1], gb, rule is touch_via)

    def on(k, x, y):             # is the label point on this shape
        return k not in geos or point_in_geo(x, y, geos[k])
    seen = {}; pieces = []; floating = []; cut = False
    for nm, ld, x, y in sorted(labs):
        if nm != name:
            continue
        m = labels[ld]
        start = [(k, o) for k, o in at(m, (x, y, x, y)) if on(k, x, y)]
        if not start:
            floating.append((nm, m, x, y))
            continue
        if start[0][0] in seen:
            pieces[seen[start[0][0]]]['labels'].append((nm, m, x, y))
            continue
        pid = len(pieces)
        piece = {'labels': [(nm, m, x, y)], 'shapes': collections.Counter(), 'odd': 0, 'members': [], 'others': []}
        pieces.append(piece)
        queue = collections.deque()
        for k, o in start:
            if k not in seen:
                seen[k] = pid; queue.append(k); piece['odd'] += o
        while queue:
            k = queue.popleft()
            piece['shapes'][k[0]] += 1; piece['members'].append(k)
            if limit and len(piece['members']) >= limit:
                cut = True
                break
            for other, rule in nbr[k[0]]:
                for k2, o in at(other, k[1]):
                    if k2 not in seen and touch(rule, k, k2):
                        seen[k2] = pid; queue.append(k2); piece['odd'] += o
        mem = piece['members']
        piece['box'] = (min(k[1][0] for k in mem), min(k[1][1] for k in mem), max(k[1][2] for k in mem), max(k[1][3] for k in mem))
        piece['shapes'] = dict(piece['shapes'])
    for nm, ld, x, y in sorted(labs):       # does another name sit on this net
        if nm == name:
            continue
        m = labels[ld]
        for k, o in at(m, (x, y, x, y)):
            if k in seen and on(k, x, y):
                pieces[seen[k]]['others'].append((nm, m, x, y))
                break
    E.hshapes_close(keep)
    return {'name': name, 'pieces': pieces, 'open': len(pieces) > 1, 'short': any(p['others'] for p in pieces), 'floating': floating,
            'queries': queries[0], 'sec': time.time() - t0, 'cut': cut, 'labels_seen': len(labs),
            'exact_tests': nexact[0], 'boxed': len(boxed)}


def layers(path):
    """Shapes and texts per layer (as written in each cell, not flattened), with examples of the texts."""
    top, cells, _ = read_cells(path)
    ns = collections.Counter(); nt = collections.Counter(); ex = collections.defaultdict(list)
    for c in cells.values():
        for ld, boxes in c['shapes'].items():
            ns[ld] += len(boxes)
        for s, l, t, x, y in c['texts']:
            nt[(l, t)] += 1
            if len(ex[(l, t)]) < 4 and s not in ex[(l, t)]:
                ex[(l, t)].append(s)
    return top, [(ld, ns.get(ld, 0), nt.get(ld, 0), ex.get(ld, [])) for ld in sorted(set(ns) | set(nt))]


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    sub = ap.add_subparsers(dest='cmd'); sub.required = True
    p = sub.add_parser('layers'); p.add_argument('oas')
    p = sub.add_parser('check'); p.add_argument('oas')
    p.add_argument('--metal', action='append', default=[], help='NAME=LAYER/DATATYPE')
    p.add_argument('--via', action='append', default=[], help='NAME=LAYER/DATATYPE:LOWER:UPPER')
    p.add_argument('--label', action='append', default=[], help='LAYER/TEXTTYPE=METAL_NAME')
    p.add_argument('--net', action='append', default=[], help='only report this net name (may be repeated)')
    p.add_argument('--label-depth', type=int, help='use only labels this many levels below the top as net names (0 = the top cell only)')
    p.add_argument('--brief', action='store_true', help='print only the counts and the time per step')
    p.add_argument('--why', nargs=2, metavar=('NAME_A', 'NAME_B'), help='print the chain of shapes that joins two names')
    p.add_argument('--drop-odd', action='store_true', help='leave out shapes whose box is not their real outline (polygon records, bent paths)')
    p.add_argument('--exact', action='store_true', help='use the real outline of polygons and bent paths instead of their box')
    p.add_argument('--list', action='store_true', help='also list every shape of the reported groups')
    p = sub.add_parser('trace', help='follow one named net outward from its label, without flattening the layout'); p.add_argument('oas'); p.add_argument('db')
    p.add_argument('--metal', action='append', default=[]); p.add_argument('--via', action='append', default=[]); p.add_argument('--label', action='append', default=[])
    p.add_argument('--net', required=True); p.add_argument('--label-depth', type=int, default=1)
    p.add_argument('--drop-odd', action='store_true'); p.add_argument('--limit', type=int, default=0, help='stop after this many shapes'); p.add_argument('--list', action='store_true')
    p.add_argument('--exact', action='store_true', help='use the real outline of polygons and bent paths instead of their box')
    a = ap.parse_args(argv)
    if a.cmd == 'layers':
        top, rows = layers(a.oas)
        print('top cell: %s' % top)
        print('%-10s %8s %8s  %s' % ('layer', 'shapes', 'texts', 'text examples'))
        for ld, s, t, ex in rows:
            print('%-10s %8d %8d  %s' % ('%d/%d' % ld, s, t, ', '.join(ex)))
        return 0
    one = lambda t: E.parse_layers(t)[0]
    metals = {}; vias = {}; labels = {}
    for m in a.metal:
        n, _, l = m.partition('='); metals[n] = one(l)
    for v in a.via:
        n, _, r = v.partition('='); l, lo, hi = r.split(':')
        if lo not in metals or hi not in metals:
            ap.error('--via %s names a metal that was not given with --metal' % v)
        vias[n] = (one(l), lo, hi)
    for lb in a.label:
        l, _, m = lb.partition('=')
        if m not in metals:
            ap.error('--label %s names a metal that was not given with --metal' % lb)
        labels[one(l)] = m
    if a.cmd == 'trace':
        t = time.time()
        built = net_db(a.oas, a.db, set(metals.values()) | set(v[0] for v in vias.values()))
        tb = time.time() - t
        r = trace(a.oas, a.db, metals, vias, labels, a.net, a.label_depth, a.drop_odd, a.limit, a.exact)
        if not r['pieces'] and not r['floating']:
            print('no label named %s within %d level(s) of the top (labels looked at: %d)' % (a.net, a.label_depth, r['labels_seen']))
            return 2
        for n, pc in enumerate(r['pieces'], 1):
            print('piece %d of %s: %s   box (%d,%d)-(%d,%d)%s' % (n, a.net, ', '.join('%s %d' % kv for kv in sorted(pc['shapes'].items())), pc['box'][0], pc['box'][1], pc['box'][2], pc['box'][3],
                                                             '   passes through %d shapes whose box is not their outline' % pc['odd'] if pc['odd'] else ''))
            for s_, m, x, y in pc['labels']:
                print('        label %-12s on %-4s at (%d, %d)' % (s_, m, x, y))
            for s_, m, x, y in pc['others']:
                print('  SHORT other name %-12s on %-4s at (%d, %d)' % (s_, m, x, y))
            if a.list:
                for k in sorted(pc['members']):
                    print('        shape %-5s (%d,%d)-(%d,%d)  %s' % (k[0], k[1][0], k[1][1], k[1][2], k[1][3], k[2]))
        for s_, m, x, y in r['floating']:
            print('FLOAT label %s for %s at (%d, %d) is not on any %s shape' % (s_, m, x, y, m))
        if r['cut']:
            print('! stopped at --limit %d shapes: the net is larger than this' % a.limit)
        if a.exact:
            print('real outline used: %d checks; shapes still only a box: %d' % (r['exact_tests'], r['boxed']))
        print('summary: %s is %s, %s; %d range queries, %.1fs%s' % (a.net, 'OPEN (%d pieces)' % len(r['pieces']) if r['open'] else 'one piece', 'SHORT to another name' if r['short'] else 'no other name on it',
                                                                  r['queries'], r['sec'], ' (plus %.1fs to build the database)' % tb if built else ''))
        return 1 if r['open'] or r['short'] else 0
    if a.why:
        chain = explain(a.oas, metals, vias, labels, a.why[0], a.why[1], a.label_depth)
        if chain is None:
            print('%s and %s are not connected' % tuple(a.why))
            return 0
        print('%s reaches %s through %d shapes ("odd" = its box is not its real outline):' % (a.why[0], a.why[1], len(chain)))
        for lay, bx, cell, cpath, isodd in chain:
            print('  %-5s %-4s (%d,%d)-(%d,%d)  %d x %d   cell %s' % (lay, 'odd' if isodd else '', bx[0], bx[1], bx[2], bx[3], bx[2] - bx[0], bx[3] - bx[1], cell))
        return 1
    r = check(a.oas, metals, vias, labels, label_depth=a.label_depth, drop_odd=a.drop_odd, exact=a.exact)
    if a.brief:
        print('shapes: %s   labels used: %d   groups: %d (with a label: %d)' % (', '.join('%s %d' % kv for kv in r['counts'].items()), r['texts'], r['all_groups'], len(r['groups'])))
        print('found: %d short, %d open, %d floating label, %d slanted paths; shapes whose box is not their outline: %d%s' % (len(r['shorts']), len(r['opens']), len(r['floating']), r['approx'], r['odd'], ' (left out)' if a.drop_odd else ' (real outline used: %d checks; still only a box: %d)' % (r['exact_tests'], r['boxed']) if a.exact else ''))
        print('time: ' + ', '.join('%s %.1fs' % kv for kv in r['sec'].items()) + ', total %.1fs' % sum(r['sec'].values()))
        return 1 if r['shorts'] or r['opens'] else 0
    if a.net:
        # only the given names: keep the groups that carry them (other names shorted to them are printed too), their opens and floating labels
        want = set(a.net)
        known = set(nm for g in r['groups'] for nm in g['names']) | set(f[0] for f in r['floating'])
        missing = sorted(want - known)
        if missing:
            print('no label named %s in this layout (labels found: %s)' % (', '.join(missing), ', '.join(sorted(known))))
            return 2
        r['groups'] = [g for g in r['groups'] if want & set(g['names'])]
        r['shorts'] = [g for g in r['shorts'] if want & set(g['names'])]
        r['opens'] = {nm: ids for nm, ids in r['opens'].items() if nm in want}
        r['floating'] = [f for f in r['floating'] if f[0] in want]
    print('top cell: %s   shapes: %s   groups with a label: %d, without: %d' % (r['top'], ', '.join('%s %d' % kv for kv in r['counts'].items()), len(r['groups']), r['unlabelled']))
    if r['approx']:
        print('! %d paths have a slanted segment: their box is an outer bound, so contacts found through them may be false' % r['approx'])
    for g in r['groups']:
        tag = 'SHORT' if len(g['names']) > 1 else 'ok   '
        print('%s group %-2d %-12s box (%d,%d)-(%d,%d)  %s' % (tag, g['id'], '+'.join(g['names']), g['box'][0], g['box'][1], g['box'][2], g['box'][3], ', '.join('%s %d' % kv for kv in sorted(g['shapes'].items()))))
        for s, m, x, y in g['labels']:
            print('        label %-6s on %-4s at (%d, %d)' % (s, m, x, y))
        if a.list:
            for lay, b, gid in sorted(r['shapes']):
                if gid == g['id']:
                    print('        shape %-5s (%d,%d)-(%d,%d)' % (lay, b[0], b[1], b[2], b[3]))
    for nm, ids in r['opens'].items():
        print('OPEN  %s is on %d separate groups: %s' % (nm, len(ids), ', '.join(str(i) for i in ids)))
    for s, m, x, y in r['floating']:
        print('FLOAT label %s for %s at (%d, %d) is not on any %s shape' % (s, m, x, y, m))
    print('summary: %d short, %d open, %d floating label' % (len(r['shorts']), len(r['opens']), len(r['floating'])))
    return 1 if r['shorts'] or r['opens'] else 0


if __name__ == '__main__':
    sys.exit(main())
