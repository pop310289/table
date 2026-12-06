#!/usr/bin/env python3
"""OASIS layout -> SQLite: which cell is at a given coordinate. Standard library only.

    python3 table.py plan  LAYOUT.oas                       # how the work would be split (cell contents are not decoded)
    python3 table.py build LAYOUT.oas OUT.db [--boundary 108/0] [--jobs N] [--top NAME] [--merge] [--top-only]
    python3 table.py at    OUT.db X Y [--um]                # what covers this coordinate
    python3 table.py region OUT.db X0 Y0 X1 Y1 [--um] [--leaf] [--count] [--limit N]   # what touches this rectangle
    python3 table.py flat  OUT.db [--count] [--limit N]     # every lowest-level instance with its box in top coordinates
    python3 table.py build LAYOUT.oas OUT.db --shapes 68/20,69/20      # also store one box per shape on these layers
    python3 table.py shapes OUT.db X0 Y0 X1 Y1 [--layer 68/20] [--um] [--count] [--limit N]   # shapes of one layer touching this rectangle

Two table layouts:
  default          cell(id, name, box, box_src, n_place, tile, ox, oy) hierarchy kept: one row per placement record
                   place(parent, child, x, y, ori, name, box in the parent coordinates, tile)
                   The box of a cell is the union of its boundary-layer shapes and of everything it places
                   (box_src: 1 boundary layer, 2 only what it places, 3 fallback to all rectangles and polygons, 0 none).
                   A query starts at the top cell, finds the placements covering the point, converts the point to the
                   child coordinates and descends until the lowest level; "at" returns the full path.
  --top-only       master(id, name, x0,y0,x1,y1, has_bbox)             one row per cell; box = shapes on --boundary
                   inst(id, master, x0,y0,x1,y1, ori, name, tile)      one row per instance placed directly by the top
                                                                       cell, box in top coordinates; ori = angle/90 + 4*flip
                   Only for one-level files: if cells below the top place anything, the command stops with an error
                   (those placements would be missing from the table). --hier is still accepted and is the default.
  meta(key, value) tile size, origin, unit, source, warnings.
tile = grid cell number; an instance larger than a tile has tile NULL and is checked separately.
Coordinates are in file grid units (meta grid_per_um).

How it runs in parallel:
  The content of a cell is usually written as many compressed blocks (CBLOCK). Each block states its compressed length
  up front, so the blocks can be listed without inflating them, and each block is inflated and decoded on its own.
  Fields omitted at the start of a block because they repeat the previous record (cell, x, y, property name) are noted
  as pending and filled in afterwards from the end state of the previous block. Blocks that cannot be patched this way
  (they start by reusing the previous repetition or property values, or follow a block that ended in relative mode)
  are decoded again with the true starting state.
  Process count = min(available cores or --jobs, total work / largest single piece), work = uncompressed bytes.

Output (the command line does not merge by default; --merge writes one database file):
  not merged  every process writes its own final file with its index (OUT.db.parts/part_NNN.db); OUT.db only holds the
              master/cell table, meta and the list of part files. This removes the single-core merge and index steps.
              "at" reads the part files by itself. With the hierarchy kept, the cell boxes are derived bottom-up from per-worker
              statistics (origin range per child cell and orientation) instead of from a finished placement table.
  merged      everything in OUT.db, readable by any SQLite tool. Calling build()/hbuild() directly merges by default
              (parts=False).
  The same job in C is table.c (its own binary index, arrays kept unexpanded).

Files with very many cells:
  - If the file carries an offset table (END or START gives the name-table positions and every CELLNAME has
    S_CELL_OFFSET), the file is not scanned; each cell is reached directly. If anything in the table does not check
    out (a missing offset, an offset pointing at another cell or at another table) the full scan is used instead.
    TABLE_NO_OFFSETS=1 turns this off.
  - Small cells are packed together before dispatch and share one temporary file; the merge works level by level
    (cells of one level do not depend on each other, so one SQL statement writes them all). Fixed costs are paid per
    pack and per level, not per cell.

Screen: the three commands print ASCII boxes and one progress line per stage (scan, names, decode, merge/index or
write) with live CPU and memory; on a terminal the line updates in place, otherwise it prints every 10% or 5 seconds.
--plain gives plain text ("at --plain" is tab separated, for programs).

Shapes (--shapes): after the main tables a second pass stores one box per shape on the given layers (rectangles,
polygons, paths, trapezoids, circles; no text). A shape stays in its own cell, in that cell's coordinates (nothing is
flattened), in OUT.db.shapes/s_NNN.db; OUT.db gets three more tables:
  shapecell(cell, layer, count, box, tile, part file), shapeext(cell, layer, reach of the shapes in and below the cell,
  margin), shapeparts.
"shapes" walks down from the top cell and prints every shape touching the rectangle in top coordinates, one per line:
layer, x0 y0 x1 y1, owning cell, instance path. Shapes of a child may reach outside its boundary box (margin says how
far), so the rectangle is widened by the margin when looking for children.
Only boxes are stored, not vertices. For a path with a slanted segment the box is an outer bound (the count is printed).
A cell is read into memory whole for this pass; it is not split into pieces.

Limits (each prints a warning and is recorded in meta):
  - --top-only keeps only the direct placements of the top cell (see above).
  - A cell without boundary-layer shapes gives its instances a point box (has_bbox=0).
  - Placements with an angle that is not a multiple of 90 or with magnification are left out and only counted.
  - A top cell without compressed blocks is decoded on one core.
  - Arrays are expanded to one row per element.
"""
import argparse
import collections
import json
import os
import shutil
import sqlite3
import struct
import sys
import tempfile
import time
import zlib
from array import array
from multiprocessing import Pool

MAGIC = b'%SEMI-OASIS\r\n'
UNK = 'UNK'
GDS_PROP = 'S_GDS_PROPERTY'
TABLE_IDS = frozenset((3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 30, 31))
DIRS = ((1, 0), (0, 1), (-1, 0), (0, -1), (1, 1), (-1, 1), (-1, -1), (1, -1))
QUIET = [False]
SEG_MIN = int(os.environ.get('TABLE_SEG_MIN', str(4 << 20)))   # hier mode: only cells larger than this and made of several blocks are decoded piece by piece
REP_KEEP = int(os.environ.get('TABLE_REP_KEEP', '100000'))   # list repetitions longer than this are not passed between processes; they are decoded again when needed


# ---------- primitives ----------
def u(d, i):
    v = 0
    s = 0
    while True:
        b = d[i]
        i += 1
        v |= (b & 127) << s
        s += 7
        if b < 128:
            return v, i


def sg(d, i):
    v, i = u(d, i)
    return (-(v >> 1) if v & 1 else v >> 1), i


def st(d, i):
    n, i = u(d, i)
    return d[i:i + n], i + n


def real(d, i):
    t, i = u(d, i)
    if t < 4:
        v, i = u(d, i)
        r = float(v) if t < 2 else 1.0 / v
        return (-r if t & 1 else r), i
    if t < 6:
        a, i = u(d, i)
        b, i = u(d, i)
        return (-a / b if t & 1 else a / b), i
    if t == 6:
        return struct.unpack('<f', d[i:i + 4])[0], i + 4
    return struct.unpack('<d', d[i:i + 8])[0], i + 8


def gdelta(d, i):
    v, i = u(d, i)
    if not v & 1:
        dx, dy = DIRS[(v >> 1) & 7]
        m = v >> 4
        return dx * m, dy * m, i
    dx = v >> 2
    if v & 2:
        dx = -dx
    dy, i = sg(d, i)
    return dx, dy, i


def rep(d, i):
    """Return (spec, i); spec None means reuse the previous repetition."""
    t, i = u(d, i)
    if t == 0:
        return None, i
    if t == 1:
        a, i = u(d, i); b, i = u(d, i); sx, i = u(d, i); sy, i = u(d, i)
        return ('v', a + 2, b + 2, sx, 0, 0, sy), i
    if t == 2:
        a, i = u(d, i); sx, i = u(d, i)
        return ('v', a + 2, 1, sx, 0, 0, 0), i
    if t == 3:
        a, i = u(d, i); sy, i = u(d, i)
        return ('v', 1, a + 2, 0, 0, 0, sy), i
    if t in (4, 5, 6, 7):
        a, i = u(d, i)
        g = 1
        if t in (5, 7):
            g, i = u(d, i)
        acc = 0
        out = array('q', [0])
        for _ in range(a + 1):
            v, i = u(d, i)
            acc += v * g
            out.append(acc)
        zero = array('q', bytes(8 * len(out)))
        return (('l', out, zero) if t < 6 else ('l', zero, out)), i
    if t == 8:
        a, i = u(d, i); b, i = u(d, i)
        nx, ny, i = gdelta(d, i)
        mx, my, i = gdelta(d, i)
        return ('v', a + 2, b + 2, nx, ny, mx, my), i
    if t == 9:
        a, i = u(d, i)
        nx, ny, i = gdelta(d, i)
        return ('v', a + 2, 1, nx, ny, 0, 0), i
    if t in (10, 11):
        a, i = u(d, i)
        g = 1
        if t == 11:
            g, i = u(d, i)
        xs = array('q', [0]); ys = array('q', [0])
        ax = ay = 0
        for _ in range(a + 1):
            dx, dy, i = gdelta(d, i)
            ax += dx * g; ay += dy * g
            xs.append(ax); ys.append(ay)
        return ('l', xs, ys), i
    raise ValueError('repetition type %d' % t)


def rep_xy(spec, x, y):
    """Expand to two array('q'): x and y of every element."""
    if spec[0] == 'l':
        return array('q', [x + v for v in spec[1]]), array('q', [y + v for v in spec[2]])
    _, n, m, nx, ny, mx, my = spec
    xs = array('q'); ys = array('q')
    for j in range(m):
        bx = x + j * mx; by = y + j * my
        xs.extend([bx + k * nx for k in range(n)])
        ys.extend([by + k * ny for k in range(n)])
    return xs, ys


def rep_small(spec):
    return spec if spec is None or spec == UNK or spec[0] in ('v', 'BIG') or len(spec[1]) <= REP_KEEP else ('BIG',)


def plist_bbox(d, i):
    """Bounding box of a point list (relative to its first point)."""
    t, i = u(d, i)
    n, i = u(d, i)
    x = y = x0 = y0 = x1 = y1 = 0
    if t < 2:
        horiz = t == 0
        for _ in range(n):
            v, i = sg(d, i)
            if horiz:
                x += v
            else:
                y += v
            horiz = not horiz
            x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
    elif t < 4:
        for _ in range(n):
            v, i = u(d, i)
            if t == 2:
                dx, dy = DIRS[v & 3]; m = v >> 2
            else:
                dx, dy = DIRS[v & 7]; m = v >> 3
            x += dx * m; y += dy * m
            x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
    else:
        ddx = ddy = 0
        for _ in range(n):
            dx, dy, i = gdelta(d, i)
            if t == 5:
                ddx += dx; ddy += dy
                dx, dy = ddx, ddy
            x += dx; y += dy
            x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
    return (x0, y0, x1, y1), i


def prop(d, i, rid):
    """Return (name key or None = reuse, value list or None = reuse, i). Values: int, bytes, or ('r', reference)."""
    if rid == 29:
        return None, None, i
    info = d[i]
    i += 1
    key = None
    if info & 4:
        if info & 2:
            key, i = u(d, i)
        else:
            s, i = st(d, i)
            key = s.decode('latin1')
    vals = None
    if not info & 8:
        n = info >> 4
        if n == 15:
            n, i = u(d, i)
        vals = []
        for _ in range(n):
            t = d[i]
            i += 1
            if t <= 7:
                v, i = real(d, i - 1)
            elif t == 8:
                v, i = u(d, i)
            elif t == 9:
                v, i = sg(d, i)
            elif t <= 12:
                v, i = st(d, i)
            elif t <= 15:
                r, i = u(d, i)
                v = ('r', r)
            else:
                raise ValueError('property value type %d' % t)
            vals.append(v)
    return key, vals, i


# ---------- decode a piece of cell content ----------
def new_state():
    return {'cell': UNK, 'px': 0, 'py': 0, 'pxk': False, 'pyk': False, 'rel': False, 'rep': UNK,
            'pname': UNK, 'pval': UNK}


def scan(d, init, target, want_layer=None, keep_rep=False):
    """Decode a piece of (inflated) cell content. init None = unknown starting state (optimistic decode, fields pending).
    target = keys of the property that holds instance names. want_layer = (layer, datatype): also compute that layer's box."""
    S = dict(init) if init else new_state()
    known = init is not None
    cell = S['cell']; px = S['px']; py = S['py']; pxk = S['pxk']; pyk = S['pyk']; rel = S['rel']
    cur_rep = S['rep']; pname = S['pname']; pval = S['pval']
    cells = array('q'); xs = array('q'); ys = array('q'); oris = array('b'); names = array('q')
    strs = []; stridx = {}; inline = {}
    if isinstance(cell, str) and cell != UNK:
        strs.append(cell); stridx[cell] = 0
        cell = -2
    n_cell = n_x = n_y = n_pend = 0
    dep_rep = dep_pval = mode_set = mode_used = False
    cell_set = rep_set = pname_set = pval_set = False
    skipped = 0
    last = None          # (first, last) row numbers when the previous element was a placement
    seen = False         # has an element appeared in this piece yet
    lead = []            # properties before any element: they belong to the last element of the previous piece
    # shared modal state of shapes (only meaningful with want_layer)
    gl = gd = None; gx = gy = gw = gh = 0; gpl = None; gct = 0
    tx = ty = 0
    bb = None
    ab = None            # box of all rectangles and polygons (fallback when there is no boundary layer)
    n = len(d)
    i = 0
    while i < n:
        rid = d[i]
        i += 1
        if rid == 17 or rid == 18:
            info = d[i]
            i += 1
            if info & 128:
                if info & 64:
                    cell, i = u(d, i)
                else:
                    s, i = st(d, i)
                    s = s.decode('latin1')
                    k = stridx.get(s)
                    if k is None:
                        k = stridx[s] = len(strs)
                        strs.append(s)
                    cell = -(k + 2)
                cell_set = True
            ok = True
            if rid == 17:
                ori = ((info >> 1) & 3) | ((info & 1) << 2)
            else:
                mag = 1.0; ang = 0.0
                if info & 4:
                    mag, i = real(d, i)
                if info & 2:
                    ang, i = real(d, i)
                q = ang / 90.0
                ok = mag == 1.0 and q == int(q)
                ori = (int(q) % 4) | ((info & 1) << 2)
            if info & 32:
                v, i = sg(d, i)
                if not mode_set:
                    mode_used = True
                if rel:
                    px += v
                else:
                    px = v; pxk = True
            if info & 16:
                v, i = sg(d, i)
                if not mode_set:
                    mode_used = True
                if rel:
                    py += v
                else:
                    py = v; pyk = True
            a = len(cells)
            if info & 8:
                spec, i = rep(d, i)
                if spec is None:
                    if cur_rep == UNK:
                        dep_rep = True
                        spec = ('v', 1, 1, 0, 0, 0, 0)
                    else:
                        spec = cur_rep
                else:
                    cur_rep = spec; rep_set = True
                if ok:
                    ex, ey = rep_xy(spec, px, py)
                    k = len(ex)
                    xs.extend(ex); ys.extend(ey)
                    cells.extend([cell if cell != UNK else -1] * k)
                    oris.extend([ori] * k)
                    names.extend([-1] * k)
            elif ok:
                cells.append(cell if cell != UNK else -1); xs.append(px); ys.append(py); oris.append(ori); names.append(-1)
            if not ok:
                skipped += 1
            b = len(cells)
            if not known:
                if cell == UNK:
                    n_cell = b
                if not pxk:
                    n_x = b
                if not pyk:
                    n_y = b
            last = (a, b)
            seen = True
            continue
        if rid == 28 or rid == 29:
            key, vals, i = prop(d, i, rid)
            if not seen:
                lead.append((key, vals))
            if key is not None:
                pname = key; pname_set = True
            if vals is not None:
                pval = vals; pval_set = True
            elif pval == UNK:
                dep_pval = True
            if last and last[1] > last[0] and (pname == UNK or pname in target):
                v = pval if pval != UNK else []
                nm = v[1] if len(v) >= 2 else None
                if nm is not None:
                    a, b = last
                    if isinstance(nm, tuple):
                        for r in range(a, b):
                            names[r] = nm[1]
                    else:
                        t = nm.decode('latin1').rstrip('\x00') if isinstance(nm, bytes) else str(nm)   # strings converted from GDS often carry a trailing 0
                        for r in range(a, b):
                            inline[r] = t
                    if pname == UNK:
                        n_pend = b
            continue
        last = None
        seen = True
        if rid == 20:
            info = d[i]; i += 1
            if info & 1: gl, i = u(d, i)
            if info & 2: gd, i = u(d, i)
            if info & 64: gw, i = u(d, i)
            if info & 128: gh = gw
            elif info & 32: gh, i = u(d, i)
            if info & 16:
                v, i = sg(d, i); gx = gx + v if rel else v
            if info & 8:
                v, i = sg(d, i); gy = gy + v if rel else v
            ex = ey = None
            if info & 4:
                spec, i = rep(d, i)
                if spec is None:
                    spec = cur_rep
                else:
                    cur_rep = spec; rep_set = True
                if want_layer and (gl, gd) == want_layer and spec != UNK:
                    ex, ey = rep_xy(spec, gx, gy)
            if want_layer:
                box = (gx, gy, gx + gw, gy + gh)
                ab = box if ab is None else (min(ab[0], box[0]), min(ab[1], box[1]), max(ab[2], box[2]), max(ab[3], box[3]))
            if want_layer and (gl, gd) == want_layer:
                box = (gx, gy, gx + gw, gy + gh) if ex is None else (min(ex), min(ey), max(ex) + gw, max(ey) + gh)
                bb = box if bb is None else (min(bb[0], box[0]), min(bb[1], box[1]), max(bb[2], box[2]), max(bb[3], box[3]))
        elif rid == 21:
            info = d[i]; i += 1
            if info & 1: gl, i = u(d, i)
            if info & 2: gd, i = u(d, i)
            if info & 32: gpl, i = plist_bbox(d, i)
            if info & 16:
                v, i = sg(d, i); gx = gx + v if rel else v
            if info & 8:
                v, i = sg(d, i); gy = gy + v if rel else v
            ex = ey = None
            if info & 4:
                spec, i = rep(d, i)
                if spec is None:
                    spec = cur_rep
                else:
                    cur_rep = spec; rep_set = True
                if want_layer and (gl, gd) == want_layer and spec != UNK:
                    ex, ey = rep_xy(spec, gx, gy)
            if want_layer and gpl:
                box = (gx + gpl[0], gy + gpl[1], gx + gpl[2], gy + gpl[3])
                ab = box if ab is None else (min(ab[0], box[0]), min(ab[1], box[1]), max(ab[2], box[2]), max(ab[3], box[3]))
            if want_layer and (gl, gd) == want_layer and gpl:
                if ex is None:
                    box = (gx + gpl[0], gy + gpl[1], gx + gpl[2], gy + gpl[3])
                else:
                    box = (min(ex) + gpl[0], min(ey) + gpl[1], max(ex) + gpl[2], max(ey) + gpl[3])
                bb = box if bb is None else (min(bb[0], box[0]), min(bb[1], box[1]), max(bb[2], box[2]), max(bb[3], box[3]))
        elif rid == 22:
            info = d[i]; i += 1
            if info & 1: gl, i = u(d, i)
            if info & 2: gd, i = u(d, i)
            if info & 64: _, i = u(d, i)
            if info & 128:
                e = d[i]; i += 1
                if e & 12 == 12: _, i = u(d, i)
                if e & 3 == 3: _, i = u(d, i)
            if info & 32: _, i = plist_bbox(d, i)
            if info & 16:
                v, i = sg(d, i); gx = gx + v if rel else v
            if info & 8:
                v, i = sg(d, i); gy = gy + v if rel else v
            if info & 4:
                spec, i = rep(d, i)
                if spec is not None:
                    cur_rep = spec; rep_set = True
        elif 23 <= rid <= 27:
            info = d[i]; i += 1
            if info & 1: gl, i = u(d, i)
            if info & 2: gd, i = u(d, i)
            if rid == 27:
                if info & 32: _, i = u(d, i)
            else:
                if rid == 26 and info & 128: gct, i = u(d, i)
                if info & 64: gw, i = u(d, i)
                if info & 32: gh, i = u(d, i)
                if rid == 23: _, i = u(d, i); _, i = u(d, i)
                elif rid != 26: _, i = u(d, i)
                if rid == 26 and gct >= 16 and gct != 24:
                    if gct in (20, 21): gw = 2 * gh
                    elif gct in (22, 23): gh = 2 * gw
                    else: gh = gw
            if info & 16:
                v, i = sg(d, i); gx = gx + v if rel else v
            if info & 8:
                v, i = sg(d, i); gy = gy + v if rel else v
            if info & 4:
                spec, i = rep(d, i)
                if spec is not None:
                    cur_rep = spec; rep_set = True
        elif rid == 19:
            info = d[i]; i += 1
            if info & 64:
                if info & 32: _, i = u(d, i)
                else: _, i = st(d, i)
            if info & 1: _, i = u(d, i)
            if info & 2: _, i = u(d, i)
            if info & 16:
                v, i = sg(d, i); tx = tx + v if rel else v
            if info & 8:
                v, i = sg(d, i); ty = ty + v if rel else v
            if info & 4:
                spec, i = rep(d, i)
                if spec is not None:
                    cur_rep = spec; rep_set = True
        elif rid == 15:
            rel = False; mode_set = True
        elif rid == 16:
            rel = True; mode_set = True
        elif rid == 0:
            pass
        elif rid == 32:
            _, i = u(d, i); _, i = st(d, i)
        elif rid == 33:
            info = d[i]; i += 1
            _, i = u(d, i)
            if info & 1: gl, i = u(d, i)
            if info & 2: gd, i = u(d, i)
            _, i = st(d, i)
            if info & 16:
                v, i = sg(d, i); gx = gx + v if rel else v
            if info & 8:
                v, i = sg(d, i); gy = gy + v if rel else v
            if info & 4:
                spec, i = rep(d, i)
                if spec is not None:
                    cur_rep = spec; rep_set = True
        else:
            raise ValueError('record %d at %d inside cell content' % (rid, i - 1))
    if i != n:
        raise ValueError('segment does not end on a record boundary (%d != %d)' % (i, n))
    fin = {'cell': cell, 'cell_set': cell_set or known, 'px': px, 'py': py, 'pxk': pxk, 'pyk': pyk,
           'rel': rel, 'mode_set': mode_set or known, 'rep': cur_rep if keep_rep else rep_small(cur_rep), 'rep_set': rep_set or known, 'rep_own': rep_set,
           'pname': pname, 'pname_set': pname_set or known, 'pval': pval, 'pval_set': pval_set or known}
    meta = {'rows': len(cells), 'n_cell': n_cell, 'n_x': n_x, 'n_y': n_y, 'n_pend': n_pend,
            'dep_rep': dep_rep, 'dep_pval': dep_pval, 'mode_used': mode_used, 'skipped': skipped,
            'fin': fin, 'bbox': bb, 'abox': ab, 'strs': strs, 'lead': lead, 'tail': last, 'seen': seen}
    return meta, (cells, xs, ys, oris, names, inline)


# ---------- top level: list every piece ----------
def skip_record(d, i, rid):
    """Skip one uncompressed top-level record and return the position of the next one."""
    if rid in (3, 5, 7, 9):
        _, i = st(d, i)
    elif rid in (4, 6, 8, 10):
        _, i = st(d, i); _, i = u(d, i)
    elif rid in (11, 12):
        _, i = st(d, i)
        for _ in range(2):
            t, i = u(d, i)
            if t in (1, 2, 3): _, i = u(d, i)
            elif t == 4: _, i = u(d, i); _, i = u(d, i)
    elif rid in (30, 31):
        _, i = u(d, i); _, i = st(d, i)
        if rid == 31: _, i = u(d, i)
    elif rid in (28, 29):
        _, _, i = prop(d, i, rid)
    elif rid in (0, 15, 16):
        pass
    elif rid in (17, 18):
        info = d[i]; i += 1
        if info & 128:
            if info & 64: _, i = u(d, i)
            else: _, i = st(d, i)
        if rid == 18:
            if info & 4: _, i = real(d, i)
            if info & 2: _, i = real(d, i)
        if info & 32: _, i = u(d, i)
        if info & 16: _, i = u(d, i)
        if info & 8: _, i = rep(d, i)
    elif rid == 19:
        info = d[i]; i += 1
        if info & 64:
            if info & 32: _, i = u(d, i)
            else: _, i = st(d, i)
        for bit in (1, 2, 16, 8):
            if info & bit: _, i = u(d, i)
        if info & 4: _, i = rep(d, i)
    elif rid == 20:
        info = d[i]; i += 1
        for bit in (1, 2, 64):
            if info & bit: _, i = u(d, i)
        if info & 32 and not info & 128: _, i = u(d, i)
        for bit in (16, 8):
            if info & bit: _, i = u(d, i)
        if info & 4: _, i = rep(d, i)
    elif rid == 21:
        info = d[i]; i += 1
        for bit in (1, 2):
            if info & bit: _, i = u(d, i)
        if info & 32: _, i = plist_bbox(d, i)
        for bit in (16, 8):
            if info & bit: _, i = u(d, i)
        if info & 4: _, i = rep(d, i)
    elif rid == 22:
        info = d[i]; i += 1
        for bit in (1, 2, 64):
            if info & bit: _, i = u(d, i)
        if info & 128:
            e = d[i]; i += 1
            if e & 12 == 12: _, i = u(d, i)
            if e & 3 == 3: _, i = u(d, i)
        if info & 32: _, i = plist_bbox(d, i)
        for bit in (16, 8):
            if info & bit: _, i = u(d, i)
        if info & 4: _, i = rep(d, i)
    elif 23 <= rid <= 27:
        info = d[i]; i += 1
        for bit in (1, 2):
            if info & bit: _, i = u(d, i)
        if rid == 27:
            if info & 32: _, i = u(d, i)
        else:
            if rid == 26 and info & 128: _, i = u(d, i)
            for bit in (64, 32):
                if info & bit: _, i = u(d, i)
            if rid == 23: _, i = u(d, i); _, i = u(d, i)
            elif rid != 26: _, i = u(d, i)
        for bit in (16, 8):
            if info & bit: _, i = u(d, i)
        if info & 4: _, i = rep(d, i)
    elif rid == 32:
        _, i = u(d, i); _, i = st(d, i)
    elif rid == 33:
        info = d[i]; i += 1
        _, i = u(d, i)
        for bit in (1, 2):
            if info & bit: _, i = u(d, i)
        _, i = st(d, i)
        for bit in (16, 8):
            if info & bit: _, i = u(d, i)
        if info & 4: _, i = rep(d, i)
    else:
        raise ValueError('unknown record %d at %d' % (rid, i - 1))
    return i


def toplevel(path, progress=None, offsets=True):
    """Return (unit, items). items in file order: ('cell', key) or ('seg', owner, kind, offset, length, inflated length);
    owner is None (name tables) or the index of the cell in items."""
    import mmap
    with open(path, 'rb') as f:
        d = mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ)
    if d[:13] != MAGIC:
        raise ValueError('not an OASIS file: %s' % path)
    i = 14
    _, i = st(d, i)
    unit, i = real(d, i)
    flag, i = u(d, i)
    tabs = []
    j = i if flag == 0 else len(d) - 255
    if flag == 0 or (len(d) > 300 and d[len(d) - 256] == 2):
        for _ in range(6):
            a, j = u(d, j); b, j = u(d, j)
            tabs.append((a, b))
    if flag == 0:
        i = j
    _G['offsets'] = False
    if tabs and offsets and not os.environ.get('TABLE_NO_OFFSETS'):
        try:
            fast = cell_offsets(d, tabs)
        except (ValueError, IndexError, zlib.error):
            fast = None
        if fast is not None:
            _G['offsets'] = True
            d.close()
            return unit, fast
    items = []
    cur = None
    run = None
    n = len(d)

    def flush(end):
        nonlocal run
        if run is not None and end > run[1]:
            items.append(('seg', run[0], 'raw', run[1], end - run[1], end - run[1]))
        run = None

    tick = 0
    while i < n:
        s = i
        rid = d[i]
        i += 1
        tick += 1
        if progress and not tick & 0x3FFF:
            progress(i)
        if rid == 34:
            flush(s)
            ct, i = u(d, i); un, i = u(d, i); cn, i = u(d, i)
            if ct != 0:
                raise ValueError('CBLOCK compression type %d not supported' % ct)
            owner = cur
            if cur is not None:
                first = zlib.decompressobj(-15).decompress(d[i:i + min(cn, 4096)], 1)
                if first and first[0] in TABLE_IDS:
                    owner = cur = None
            items.append(('seg', owner, 'cb', i, cn, un))
            i += cn
        elif rid in (13, 14):
            flush(s)
            if rid == 13:
                key, i = u(d, i)
            else:
                b, i = st(d, i)
                key = bytes(b).decode('latin1')
            cur = len(items)
            items.append(('cell', key))
        elif rid == 2:
            flush(s)
            break
        elif rid in (1,):
            raise ValueError('unexpected START at %d' % s)
        else:
            if rid in TABLE_IDS and cur is not None:
                flush(s)
                cur = None
            if run is None or run[0] != cur:
                flush(s)
                run = (cur, s)
            i = skip_record(d, i, rid)
    d.close()
    return unit, items


def table_bytes(d, off, endpos, first):
    """A name table starting at off -> its inflated records, up to the first record that is not a name-table record.
    first = record ids the table must start with."""
    out = []
    i = off
    ok = TABLE_IDS | {28, 29}
    while i < endpos:
        rid = d[i]
        if rid == 34:
            j = i + 1
            ct, j = u(d, j); _, j = u(d, j); cn, j = u(d, j)
            if ct != 0:
                break
            b = zlib.decompress(d[j:j + cn], -15)
            if not b or b[0] not in ok:
                break
            out.append(b); i = j + cn
        elif rid in ok:
            j = skip_record(d, i + 1, rid)
            out.append(d[i:j]); i = j
        else:
            break
    b = b''.join(out)
    if not b or b[0] not in first:
        raise ValueError('table offset does not point at the expected table')
    return b


def cell_offsets(d, tabs):
    """Strict-mode files: END (or START) gives the name-table positions and every CELLNAME carries S_CELL_OFFSET.
    With these the file need not be walked record by record. Return None on any mismatch (the full scan is used)."""
    n = len(d)
    endpos = n - 256
    if d[endpos] != 2 or not tabs[0][0] or not tabs[0][1]:
        return None
    if any(off and not strict for strict, off in tabs) or any(off >= endpos for _, off in tabs):
        return None
    tstarts = sorted(set(off for _, off in tabs if off))
    # PROPNAME table: reference number of S_CELL_OFFSET
    want = {'S_CELL_OFFSET'}
    if tabs[2][1]:
        b = table_bytes(d, tabs[2][1], endpos, (7, 8))
        i = 0; nxt = 0
        while i < len(b):
            rid = b[i]; i += 1
            if rid == 7:
                sname, i = st(b, i)
                if bytes(sname) == b'S_CELL_OFFSET':
                    want.add(nxt)
                nxt += 1
            elif rid == 8:
                sname, i = st(b, i); r, i = u(b, i)
                if bytes(sname) == b'S_CELL_OFFSET':
                    want.add(r)
            else:
                i = skip_record(b, i, rid)
    # CELLNAME table
    b = table_bytes(d, tabs[0][1], endpos, (3, 4))
    cellsoff = []      # (offset, reference number)
    i = 0; nxt = 0; cur = None; lastkey = None
    names = {}
    while i < len(b):
        rid = b[i]; i += 1
        if rid == 3:
            sname, i = st(b, i); cur = nxt; names[cur] = bytes(sname).decode('latin1'); nxt += 1
        elif rid == 4:
            sname, i = st(b, i); cur, i = u(b, i); names[cur] = bytes(sname).decode('latin1')
        elif rid == 28:
            key, vals, i = prop(b, i, rid)
            if key is None:
                key = lastkey
            lastkey = key
            if key in want and cur is not None:
                if not vals or not isinstance(vals[0], int):
                    return None
                cellsoff.append((vals[0], cur))
        elif rid == 29:
            return None
        else:
            cur = None      # a record of another table: following properties belong to no cell name
            i = skip_record(b, i, rid)
    if len(set(r for _, r in cellsoff)) != len(names) or len(cellsoff) != len(names):
        return None
    cellsoff = sorted(x for x in cellsoff if x[0])       # offset 0 = this cell is not in this file
    bounds = sorted(set([o for o, _ in cellsoff] + tstarts + [endpos]))
    import bisect
    items = []
    for off, ref in cellsoff:
        rid = d[off]
        if rid == 13:
            key, ip = u(d, off + 1)
            if key != ref:
                return None
        elif rid == 14:
            sname, ip = st(d, off + 1)
            key = bytes(sname).decode('latin1')
            if key != names[ref]:
                return None
        else:
            return None
        end = bounds[bisect.bisect_right(bounds, off)]
        me = len(items)
        items.append(('cell', key))
        if end - ip > SEG_MIN and d[ip] == 34:
            # a large cell that starts with a compressed block: list its blocks (fast, they are skipped) so it can be decoded in pieces
            i = ip; run = None
            while i < end:
                s0 = i; r2 = d[i]; i += 1
                if r2 == 34:
                    if run is not None:
                        items.append(('seg', me, 'raw', run, s0 - run, s0 - run)); run = None
                    ct, i = u(d, i); un, i = u(d, i); cn, i = u(d, i)
                    if ct != 0:
                        raise ValueError('CBLOCK compression type %d not supported' % ct)
                    items.append(('seg', me, 'cb', i, cn, un)); i += cn
                else:
                    if run is None:
                        run = s0
                    i = skip_record(d, i, r2)
            if run is not None:
                items.append(('seg', me, 'raw', run, end - run, end - run))
        elif end > ip:
            items.append(('seg', me, 'rng', ip, end - ip, end - ip))
    for _, off in tabs:
        if off:
            e = bounds[bisect.bisect_right(bounds, off)]
            items.append(('seg', None, 'rng', off, e - off, e - off))
    return items


# ---------- work done in the worker processes ----------
_G = {}


def _init(path, tmp, target, layer):
    _G.update(path=path, tmp=tmp, target=target, layer=layer, f=open(path, 'rb'))


def expand(raw):
    """Raw bytes (possibly with compressed blocks in between) -> all records inflated."""
    out = []
    i = s0 = 0
    n = len(raw)
    while i < n:
        rid = raw[i]
        if rid == 34:
            if i > s0:
                out.append(raw[s0:i])
            j = i + 1
            ct, j = u(raw, j); _, j = u(raw, j); cn, j = u(raw, j)
            if ct != 0:
                raise ValueError('CBLOCK compression type %d not supported' % ct)
            out.append(zlib.decompress(raw[j:j + cn], -15))
            i = s0 = j + cn
        else:
            i = skip_record(raw, i + 1, rid)
    if n > s0:
        out.append(raw[s0:n])
    return out[0] if len(out) == 1 else b''.join(out)


def load(seg, plain=False):
    """Read one piece. Kinds: cb = one compressed block, raw = uncompressed records, rng = a whole range taken from the
    offset table (it may contain compressed blocks).
    plain=True returns an rng piece as is (the caller first tries it as uncompressed, saving one walk)."""
    f = _G['f']
    f.seek(seg[3])
    raw = f.read(seg[4])
    if seg[2] == 'cb':
        return zlib.decompress(raw, -15)
    if seg[2] == 'rng' and not plain:
        return expand(raw)
    return raw


def scan_cell(segs):
    """Content of a whole cell -> result of scan. A range piece is first decoded as uncompressed; if a compressed block
    turns up it is inflated and decoded again."""
    st0 = new_state()
    st0.update(pxk=True, pyk=True)
    if len(segs) == 1 and segs[0][2] == 'rng':
        raw = load(segs[0], plain=True)
        if not raw or raw[0] != 34:
            try:
                return scan(raw, st0, _G['target'], _G['layer'])
            except ValueError:
                st0 = new_state()
                st0.update(pxk=True, pyk=True)
        return scan(expand(raw), st0, _G['target'], _G['layer'])
    return scan(b''.join(load(sg_) for sg_ in segs), st0, _G['target'], _G['layer'])


def job_table(args):
    """One piece of the name tables: return the small tables, write PROPSTRING to its own SQLite file."""
    k, seg = args
    d = load(seg)
    out = {3: [], 5: [], 7: [], 9: []}
    n = len(d)
    i = 0
    while i < n:
        rid = d[i]
        i += 1
        if rid in (3, 5, 7, 9):
            s, i = st(d, i)
            out[rid].append((None, s))
        elif rid in (4, 6, 8, 10):
            s, i = st(d, i)
            r, i = u(d, i)
            out[rid - 1].append((r, s))
        else:
            i = skip_record(d, i, rid)
    ps = out.pop(9)
    p = os.path.join(_G['tmp'], 'ps_%d.db' % k)
    c = sqlite3.connect(p)
    c.executescript('pragma journal_mode=off; pragma synchronous=off; create table s(k integer primary key, ref, name);')
    c.executemany('insert into s(ref,name) values(?,?)', ((r, s.decode('latin1').rstrip('\x00')) for r, s in ps))
    c.commit(); c.close()
    return k, {rid: [(r, s.decode('latin1')) for r, s in v] for rid, v in out.items()}, len(ps), any(r is not None for r, _ in ps)


def job_cell(args):
    """A whole master cell: boundary-layer box and number of placements inside."""
    idx, segs = args
    d = b''.join(load(s) for s in segs)
    st0 = new_state()
    st0.update(pxk=True, pyk=True)
    meta, _ = scan(d, st0, _G['target'], _G['layer'])
    return idx, meta['bbox'], meta['rows']


def shard_rows(meta, arr, owner=None):
    cells, xs, ys, oris, names, inline = arr
    strs = meta['strs']
    get = inline.get
    for r in range(len(cells)):
        ce = cells[r]
        nm = names[r]
        row = (strs[-ce - 2] if ce < -1 else ce, xs[r], ys[r], oris[r], nm if nm >= 0 else get(r))
        yield row if owner is None else (owner,) + row


def shard_stats(meta, arr, into):
    cells, xs, ys = arr[0], arr[1], arr[2]
    oris = arr[3]
    strs = meta['strs']
    cnt = collections.Counter(cells)
    into['counts'] = {(strs[-ce - 2] if ce < -1 else ce): v for ce, v in cnt.items()}
    if xs:
        into['ext'] = (min(xs), min(ys), max(xs), max(ys))
    # Origin range per (placed cell, orientation): the box of this cell can then be computed without looking at every row.
    # The first rows may depend on the state of the previous piece: they are returned as is (lrows) and merged once patched.
    npend = max(meta.get('n_cell', 0), meta.get('n_x', 0), meta.get('n_y', 0))
    into['lrows'] = [(strs[-cells[r] - 2] if cells[r] < -1 else cells[r], xs[r], ys[r], oris[r]) for r in range(min(npend, len(cells)))]
    st = {}
    for r in range(npend, len(cells)):
        key = (cells[r], oris[r])
        x = xs[r]; y = ys[r]
        b = st.get(key)
        if b is None:
            st[key] = [x, y, x, y]
        else:
            if x < b[0]: b[0] = x
            elif x > b[2]: b[2] = x
            if y < b[1]: b[1] = y
            elif y > b[3]: b[3] = y
    into['st'] = {((strs[-ce - 2] if ce < -1 else ce), o): tuple(b) for (ce, o), b in st.items()}
    return into


def st_add(st, key, x0, y0, x1, y1):
    b = st.get(key)
    st[key] = (x0, y0, x1, y1) if b is None else (min(b[0], x0), min(b[1], y0), max(b[2], x1), max(b[3], y1))


def job_final(args):
    """No-merge mode: one process writes its share of temporary files into its own final file and builds the index."""
    part_path, side_path, schema, index_sql, table, shards = args
    if os.path.exists(part_path):
        os.remove(part_path)
    c = sqlite3.connect(part_path)
    c.executescript('pragma journal_mode=off; pragma synchronous=off; pragma page_size=65536; pragma cache_size=-200000;' + schema)
    c.execute('attach ? as side', (side_path,))
    for name, pt, tfix, sql, params in shards:
        c.execute('attach ? as s', (os.path.join(_G['tmp'], name + '.db'),))
        if pt:
            n_cell, c_cell, n_x, c_x, n_y, c_y, n_pend = pt
            if n_cell: c.execute('update s.raw set cell=? where k<=?', (c_cell, n_cell))
            if n_x and c_x: c.execute('update s.raw set x=x+? where k<=?', (c_x, n_x))
            if n_y and c_y: c.execute('update s.raw set y=y+? where k<=?', (c_y, n_y))
            if n_pend: c.execute('update s.raw set nm=null where k<=?', (n_pend,))
        for a, b, nm in tfix:
            c.execute('update s.raw set nm=? where k>? and k<=?', (nm, a, b))
        c.execute(sql, params)
        c.commit()
        c.execute('detach s')
    c.execute(index_sql)
    n = c.execute('select count(*) from %s' % table).fetchone()[0]
    c.commit()
    c.execute('detach side')
    c.close()
    return n


def split_parts(items, nparts):
    """Split the temporary files into nparts shares with similar row counts. items = [(rows, ...)]."""
    bins = [[0, []] for _ in range(max(1, nparts))]
    for it in sorted(items, key=lambda x: -x[0]):
        b = min(bins, key=lambda q: q[0])
        b[0] += it[0]; b[1].append(it)
    return [b for b in bins if b[1]]


def parts_dir(out):
    return out + '.parts'


def write_parts(db, out, tmpdir, schema, index_sql, table, items, nproc, init_args, ui, label='write'):
    """No merge: write the temporary files into final part files in parallel. Return (rows, [(file, rows)], piece -> part).
    items = [(rows, temp name, patch, tail names, SQL, parameters)]."""
    d = parts_dir(out)
    shutil.rmtree(d, ignore_errors=True)
    os.makedirs(d)
    db.commit()
    bins = split_parts(items, nproc)
    side = os.path.join(tmpdir, 'side.db')
    files = ['part_%03d.db' % i for i in range(len(bins))]
    res = []
    if bins:
        with Pool(min(nproc, len(bins)), _init, init_args) as p:
            pend = [p.apply_async(job_final, ((os.path.join(d, files[i]), side, schema, index_sql, table, [it[1:] for it in b[1]]),)) for i, b in enumerate(bins)]
            if ui:
                ui.wait(pend, [b[0] * 1e6 for b in bins], 4, 4, label, pool=p, unit_w='M rows')
                ui.done()
            res = [r.get() for r in pend]
    db.execute('create table parts(id integer primary key, file text, rows int)')
    db.executemany('insert into parts values(?,?,?)', [(i, files[i], n) for i, n in enumerate(res)])
    where = {it[1]: i for i, b in enumerate(bins) for it in b[1]}
    return sum(res), list(zip(files, res)), where


def write_shard(name, meta, arr):
    p = os.path.join(_G['tmp'], name + '.db')
    if os.path.exists(p):
        os.remove(p)
    c = sqlite3.connect(p)
    c.executescript('pragma journal_mode=off; pragma synchronous=off; create table raw(k integer primary key, cell, x int, y int, ori int, nm);')
    c.executemany('insert into raw(cell,x,y,ori,nm) values(?,?,?,?,?)', shard_rows(meta, arr))
    c.commit(); c.close()
    return shard_stats(meta, arr, meta)


def job_batch_h(args):
    """Hier mode: a pack of cells. The placements of every cell go into one temporary database (owner = cell index),
    so dispatch, file creation and merge costs are paid once per pack, not once per cell."""
    bidx, lst = args
    c = None
    out = []
    for idx, segs in lst:
        meta, arr = scan_cell(segs)
        m = {'rows': meta['rows'], 'bbox': meta['bbox'], 'abox': meta['abox'], 'skipped': meta['skipped'], 'counts': {}}
        if meta['rows']:
            if c is None:
                p = os.path.join(_G['tmp'], 'b%d.db' % bidx)
                if os.path.exists(p):
                    os.remove(p)
                c = sqlite3.connect(p)
                c.executescript('pragma journal_mode=off; pragma synchronous=off; '
                                'create table raw(k integer primary key, owner int, cell, x int, y int, ori int, nm);')
            c.executemany('insert into raw(owner,cell,x,y,ori,nm) values(?,?,?,?,?,?)', shard_rows(meta, arr, idx))
            shard_stats(meta, arr, m)
        out.append((idx, m))
    if c is not None:
        c.commit(); c.close()
    return bidx, out, c is not None


def job_top(args):
    k, seg, init = args[:3]
    prefix = args[3] if len(args) > 3 else 'top'
    t = time.time()
    meta, arr = scan(load(seg), init, _G['target'])
    meta = write_shard('%s_%d' % (prefix, k), meta, arr)
    meta['sec'] = time.time() - t
    return k, meta


def job_cell_h(args):
    """Hier mode: one whole cell. Boundary box, box of all rectangles/polygons; placements go to its own temp database."""
    idx, segs = args
    d = b''.join(load(s) for s in segs)
    st0 = new_state()
    st0.update(pxk=True, pyk=True)
    meta, arr = scan(d, st0, _G['target'], _G['layer'])
    if meta['rows']:
        meta = write_shard('c%d_0' % idx, meta, arr)
    else:
        meta['counts'] = {}
    return idx, meta


def cpu_count():
    try:
        return len(os.sched_getaffinity(0))
    except AttributeError:
        return os.cpu_count() or 1


def pick_jobs(weights, limit=None):
    """Process count = min(available cores, total work / largest piece). Return (count, explanation)."""
    ncpu = limit or cpu_count()
    if not weights:
        return 1, 'no work'
    tot = sum(weights); mx = max(weights)
    by_size = max(1, int(tot / mx)) if mx else 1   # all empty (for example cells without any content) must work too
    n = max(1, min(ncpu, by_size))   # total / largest never exceeds the number of pieces, so no need to compare with it
    return n, 'min(cpu %d, total/largest %d) = %d (%d pieces)' % (ncpu, by_size, n, len(weights))


def plan(path, top=None, progress=None, offsets=True):
    unit, items = toplevel(path, progress, offsets)
    cells = [(k, it[1]) for k, it in enumerate(items) if it[0] == 'cell']
    segs = collections.defaultdict(list)
    for it in items:
        if it[0] == 'seg':
            segs[it[1]].append(it)
    size = {k: sum(s[5] for s in segs[k]) for k, _ in cells}
    return unit, items, cells, segs, size


def resolve_names(lst):
    """[(reference or None, name)] -> {reference: name}; entries without a number are numbered in order."""
    out = {}
    n = 0
    for r, s in lst:
        if r is None:
            out[n] = s
            n += 1
        else:
            out[r] = s
    return out


def warn(msgs, m):
    msgs.append(m)
    if not QUIET[0] and not FANCY[0]:
        print('WARNING: ' + m, file=sys.stderr)


def resolve_carry(top_segs, tres, target, prefix='top'):
    """Work out the true starting state of every piece in order: patch what can be patched, decode the rest again with the
    correct state. Return (patches, names to apply at piece tails, number of pieces decoded again)."""
    carry = new_state()
    carry.update(pxk=True, pyk=True)
    patches = {}
    tailfix = collections.defaultdict(list)   # piece -> [(first, last, name)]: a name property that fell at the start of the next piece
    tail = None
    rerun = 0
    for j in range(len(top_segs)):
        m = tres[j]
        if m['dep_rep'] or m['dep_pval'] or (carry['rel'] and m['mode_used']):
            if carry['rep'] == ('BIG',) and m['dep_rep']:
                # a very large repetition was not passed back between processes: decode the piece that set it once more
                src = carry['rep_src']
                carry = dict(carry, rep=scan(load(top_segs[src]), None, target, keep_rep=True)[0]['fin']['rep'])
            _, m = job_top((j, top_segs[j], carry, prefix))
            tres[j] = m
            rerun += 1
            patches[j] = None
        else:
            if (m['n_cell'] and carry['cell'] == UNK):
                raise ValueError('piece %d: placement without a cell before any cell was named' % j)
            patches[j] = (m['n_cell'], carry['cell'], m['n_x'], carry['px'], m['n_y'], carry['py'],
                          0 if carry['pname'] in target else m['n_pend'])
        f = m['fin']
        nxt = dict(carry)
        if f['cell_set']:
            c = f['cell']
            nxt['cell'] = m['strs'][-c - 2] if isinstance(c, int) and c < -1 else c
        nxt['px'] = f['px'] if f['pxk'] else carry['px'] + f['px']
        nxt['py'] = f['py'] if f['pyk'] else carry['py'] + f['py']
        if f['mode_set']: nxt['rel'] = f['rel']
        if f['rep_set']:
            if f['rep_own']:
                nxt['rep'] = f['rep']
                nxt['rep_src'] = j
            else:
                nxt['rep'] = rep_small(carry['rep'])
        if f['pname_set']: nxt['pname'] = f['pname']
        if f['pval_set']: nxt['pval'] = f['pval']
        if m['lead'] and tail:
            pn, pv = carry['pname'], carry['pval']
            for key, vals in m['lead']:
                pn = pn if key is None else key
                pv = pv if vals is None else vals
                if pn in target and pv != UNK and len(pv) >= 2:
                    nm = pv[1]
                    nm = nm[1] if isinstance(nm, tuple) else nm.decode('latin1') if isinstance(nm, bytes) else str(nm)
                    tailfix[tail[0]].append((tail[1], tail[2], nm))
        if m['seen']:
            tail = (j,) + tuple(m['tail']) if m['tail'] else None
        carry = nxt
    return patches, tailfix, rerun


FANCY = [False]


def _n(v):
    return format(int(v), ',')


class Meter:
    """CPU and memory of this process plus its workers. Linux reads /proc, other systems (macOS) ask ps; if nothing can
    be measured the build is not affected.
    CPU = CPU seconds used between two samples / elapsed seconds, i.e. cores in use. Memory = sum of RSS."""

    def __init__(self):
        self.linux = os.path.isdir('/proc/self') and os.path.exists('/proc/self/stat')
        self.tick = os.sysconf('SC_CLK_TCK') if self.linux else 100
        self.page = os.sysconf('SC_PAGE_SIZE') if self.linux else 4096
        self.prev = {}; self.t = 0.0
        self.cores = None; self.rss = None
        self.peak_rss = 0; self.peak_cores = 0.0
        self.cpu_sec = 0.0; self.t_first = None; self.ok = True

    def _read(self, pids):
        out = {}
        if self.linux:
            for pid in pids:
                try:
                    with open('/proc/%d/stat' % pid) as f:
                        v = f.read().rsplit(')', 1)[1].split()
                    out[pid] = ((int(v[11]) + int(v[12])) / self.tick, int(v[21]) * self.page)
                except (OSError, IndexError, ValueError):
                    pass
            return out
        import subprocess
        try:
            r = subprocess.run(['ps', '-o', 'pid=,rss=,time=', '-p', ','.join(str(x) for x in pids)],
                               stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, universal_newlines=True, timeout=2).stdout   # no capture_output/text: Python 3.6
        except Exception:
            return out
        for line in r.splitlines():
            q = line.split()
            if len(q) < 3:
                continue
            try:
                d, _, hms = q[2].rpartition('-')
                sec = 0.0
                for part in hms.split(':'):
                    sec = sec * 60 + float(part)
                out[int(q[0])] = (sec + (int(d) * 86400 if d else 0), int(q[1]) * 1024)
            except ValueError:
                pass
        return out

    def sample(self, pids, min_gap=1.0):
        now = time.time()
        if not self.ok or now - self.t < min_gap:
            return
        cur = self._read(pids)
        if not cur:
            self.ok = bool(self.prev)
            return
        if self.prev:
            # a worker that did not exist at the last sample: all its CPU so far belongs to this interval
            used = sum(max(0.0, c - self.prev.get(pid, (0.0,))[0]) for pid, (c, _) in cur.items())
            self.cores = used / max(now - self.t, 1e-6)
            self.cpu_sec += used
            self.peak_cores = max(self.peak_cores, self.cores)
        else:
            self.t_first = now
        self.rss = sum(m for _, m in cur.values())
        self.peak_rss = max(self.peak_rss, self.rss)
        self.prev = cur; self.t = now

    def text(self, ncpu):
        if self.rss is None:
            return ''
        w = len(str(ncpu))
        c = ('cpu %*.1f/%d' % (w + 2, self.cores, ncpu)) if self.cores is not None else 'cpu %*s/%d' % (w + 2, '...', ncpu)
        return '%s  mem %9s' % (c, _fsize(self.rss))


class UI:
    """Terminal interface: an info box, one progress line per stage, a result box. ASCII only.
    On a terminal the progress line updates in place; when piped it prints every 10% or every 5 seconds."""
    BAR = 24

    def __init__(self, stream=None):
        self.o = stream or sys.stdout
        self.tty = self.o.isatty()
        self.cols = max(60, min(shutil.get_terminal_size((100, 20)).columns, 140))
        self.boxw = min(self.cols - 1, 100)
        self.t0 = time.time()
        self.label = None
        self.times = []
        self.dw = {'n': 40, 'c': 20}
        self.meter = Meter(); self.pool = None; self.ncpu = cpu_count()
        import threading
        self.lock = threading.RLock(); self.state = (0, 0, ''); self.ticker = None; self.stop = threading.Event()

    def out(self, line=''):
        self.o.write(line + '\n'); self.o.flush()

    def box(self, title, rows):
        kw = max([len(k) for k, _ in rows if k] or [0])
        body = [('%-*s : %s' % (kw, k, v)) if k else str(v) for k, v in rows]
        w = self.boxw - 4
        self.out('+-- %s %s+' % (title, '-' * (w - len(title) - 2)))
        for b in body:
            while True:
                self.out('| %-*s |' % (w, b[:w]))
                b = b[w:]
                if not b:
                    break
                b = '    ' + b
        self.out('+%s+' % ('-' * (w + 2)))

    def bar(self, frac, width=None):
        width = width or self.BAR
        k = int(round(max(0.0, min(1.0, frac)) * width))
        return '#' * k + '.' * (width - k)

    def start(self, i, n, label, total, unit='', total_w=None, unit_w=''):
        self.i, self.n, self.label, self.total, self.unit = i, n, label, max(total, 0), unit
        self.total_w, self.unit_w = total_w, unit_w
        self.ts = time.time(); self.last = 0.0; self.lastpct = -1; self.width = 0
        self.state = (0, 0, '')
        self._sample(0.0)
        self.update(0, 0, force=True)
        if self.tty and self.ticker is None:
            import threading
            self.stop.clear()
            self.ticker = threading.Thread(target=self._tick, daemon=True)
            self.ticker.start()

    def _line(self, done, done_w, final=False, note=''):
        # on a narrow terminal shorten the bar first so CPU and memory stay visible
        for bw, compact in ((self.BAR, False), (12, False), (6, False), (6, True)):
            s = self._line1(done, done_w, final, note, bw, compact)
            if not self.tty or len(s) < self.cols:
                break
        return s

    def _line1(self, done, done_w, final, note, bw, compact=False):
        # fixed width per column so time, CPU and memory line up across stages
        frac = 1.0 if final else (done / self.total if self.total else 0.0)
        if self.total_w:
            frac = 1.0 if final else done_w / self.total_w
        el = time.time() - self.ts
        parts = []
        if self.total and not (compact and self.total_w):
            parts.append('%s/%s %s' % (_n(done), _n(self.total), self.unit))
        if self.total_w:
            parts.append('%.1f/%.1f %s' % (done_w, self.total_w, self.unit_w))
        detail = '  '.join(parts)
        key = 'c' if compact else 'n'
        self.dw[key] = max(self.dw[key], len(detail))
        eta = ''
        if not final and 0.02 < frac < 1.0 and el > 1.0:
            eta = 'eta %.0fs' % (el * (1 - frac) / frac)
        s = ' [%d/%d] %-6s [%s] %3d%%  %-*s  %7.1fs  %-9s' % (
            self.i, self.n, self.label, self.bar(frac, bw), int(frac * 100), self.dw[key], detail, el, eta)
        m = self.meter.text(self.ncpu)
        if m:
            s += ' | ' + m
        if note:
            s += '  ' + note
        return s

    def _pids(self):
        pids = [os.getpid()]
        try:
            if self.pool is not None:
                pids += [w.pid for w in self.pool._pool if w.pid]
        except Exception:
            pass
        return pids

    def _sample(self, gap=1.0):
        try:
            self.meter.sample(self._pids(), gap)
        except Exception:
            self.meter.ok = False

    def _tick(self):
        # redraw once a second in the background: during one long action the time and usage keep moving
        while not self.stop.wait(1.0):
            with self.lock:
                if self.label is None:
                    continue
                self._sample()
                d, w, note = self.state
                line = self._line(d, w, note=note)[:self.cols - 1]
                self.o.write('\r' + line.ljust(self.width)); self.o.flush()
                self.width = len(line)

    def update(self, done, done_w=0, force=False, note=''):
        with self.lock:
            self._update(done, done_w, force, note)

    def _update(self, done, done_w=0, force=False, note=''):
        if self.label is None:
            return
        self.state = (done, done_w, note)
        now = time.time()
        if not self.tty:
            self._sample()
        if self.tty:
            if not force and now - self.last < 0.1:
                return
            line = self._line(done, done_w, note=note)[:self.cols - 1]
            self.o.write('\r' + line.ljust(self.width)); self.o.flush()
            self.width = len(line)
        else:
            frac = (done_w / self.total_w) if self.total_w else (done / self.total if self.total else 0.0)
            pct = int(frac * 10)
            if not force and pct == self.lastpct and now - self.last < 5.0:
                return
            if (force and done == 0) or frac >= 1.0:
                self.last = now
                return
            self.lastpct = pct
            self.out(self._line(done, done_w, note=note))
        self.last = now

    def done(self, note=''):
        with self.lock:
            self._done(note)

    def _done(self, note=''):
        if self.label is None:
            return
        self._sample(0.2)
        line = self._line(self.total, self.total_w or 0, final=True, note=note)
        if self.tty:
            line = line[:self.cols - 1]
            self.o.write('\r' + line.ljust(self.width) + '\n'); self.o.flush()
        else:
            self.out(line)
        self.times.append((self.label, time.time() - self.ts))
        self.label = None
        self.pool = None

    def wait(self, pend, weights, i, n, label, pool=None, unit_w='MB'):
        """Wait for a batch of apply_async jobs and draw progress (pieces done, MB done)."""
        tot_w = sum(weights) / 1e6
        self.pool = pool
        self.start(i, n, label, len(pend), 'pieces', tot_w or None, unit_w)
        while True:
            ready = [r.ready() for r in pend]
            k = sum(ready)
            self.update(k, sum(w for w, r in zip(weights, ready) if r) / 1e6)
            if k == len(pend):
                break
            time.sleep(0.1)

    def summary(self, title, rows, sec, msgs, hint=None):
        tot = sum(sec.values()) or 1e-9
        rows = list(rows) + [('time', '%.1fs total' % tot)]
        for k in ('scan', 'names', 'decode', 'merge', 'index', 'write'):
            if k in sec:
                rows.append(('', '  %-6s %6.1fs  [%s] %3d%%' % (k, sec[k], self.bar(sec[k] / tot, 20), round(100 * sec[k] / tot))))
        self.stop.set()
        mt = self.meter
        if mt.peak_rss:
            span = max(time.time() - (mt.t_first or self.t0), 1e-6)
            rows.append(('cpu', 'avg %.1f cores, peak %.1f of %d' % (mt.cpu_sec / span, mt.peak_cores, self.ncpu)))
            rows.append(('memory', 'peak %s (all processes, sampled each second)' % _fsize(mt.peak_rss)))
        rows.append(('warnings', str(len(msgs)) if msgs else 'none'))
        self.out()
        self.box(title, rows)
        import textwrap
        for m in msgs:
            for k, ln in enumerate(textwrap.wrap(m, self.boxw - 3) or ['']):
                self.out((' ! ' if k == 0 else '   ') + ln)
        if hint:
            self.out(' next: ' + hint)


def _fsize(n):
    for u in ('B', 'KB', 'MB', 'GB', 'TB'):
        if n < 1024 or u == 'TB':
            return ('%d %s' % (n, u)) if u == 'B' else ('%.1f %s' % (n, u))
        n /= 1024.0


def clear_out(out):
    """Remove old output (including part files of an earlier no-merge build) before rebuilding."""
    if os.path.exists(out):
        os.remove(out)
    shutil.rmtree(parts_dir(out), ignore_errors=True)
    shutil.rmtree(out + '.shapes', ignore_errors=True)


def build(path, out, boundary=(108, 0), top=None, jobs=None, tmp=None, quiet=False, tile_cover=0.999, ui=None, parts=False, strict=False):
    """parts=True: no merge. Every process writes its own final file (out.parts/part_NNN.db); out holds master and meta."""
    t0 = time.time()
    msgs = []
    _G['parts'] = parts; _G['ns'] = 4 if parts else 5
    _G['strict'] = strict
    clear_out(out)
    say = (lambda *a: None) if quiet or ui else (lambda *a: print(*a, flush=True))
    _G['ui'] = ui
    _G['mode'] = 'top cell only: one row per instance placed by the top cell'
    FANCY[0] = bool(ui)
    if ui:
        ui.box('OASIS -> SQLite (%s)' % _G['mode'], [
            ('input', path), ('size', _fsize(os.path.getsize(path))), ('output', out), ('boundary', 'layer %d/%d' % boundary)])
        ui.start(1, _G['ns'], 'scan', 0, '', os.path.getsize(path) / 1e6, 'MB')
    unit, items, cells, segs, size = plan(path, progress=(lambda i: ui.update(0, i / 1e6)) if ui else None)
    _G['t_scan'] = time.time() - t0
    if ui:
        ui.done()
    if not cells:
        raise ValueError('no cells in file')
    tab_segs = segs[None]
    tmpdir = tempfile.mkdtemp(prefix='table_', dir=tmp)
    QUIET[0] = quiet
    try:
        return _build(path, out, boundary, top, jobs, tmpdir, say, msgs, unit, items, cells, segs, size, tab_segs, t0, tile_cover)
    finally:
        if _G.get('f'):
            _G.pop('f').close()
        shutil.rmtree(tmpdir, ignore_errors=True)


def _build(path, out, boundary, top, jobs, tmpdir, say, msgs, unit, items, cells, segs, size, tab_segs, t0, tile_cover):
    # 1 name tables
    w = [s[5] for s in tab_segs]
    n1, why = pick_jobs(w, jobs)
    say('tables: %d pieces, %.1f MB -> %d procs (%s)' % (len(w), sum(w) / 1e6, n1, why))
    order = sorted(range(len(tab_segs)), key=lambda k: -tab_segs[k][5])
    ui = _G.get('ui')
    with Pool(n1, _init, (path, tmpdir, frozenset(), None)) as p:
        pend = [p.apply_async(job_table, ((k, tab_segs[k]),)) for k in order]
        if ui:
            ui.wait(pend, [tab_segs[k][5] for k in order], 2, _G['ns'], 'names', pool=p)
            ui.done()
        tabs = dict((k, (small, nps, expl)) for k, small, nps, expl in (r.get() for r in pend))
    tn = time.time()
    small = {3: [], 5: [], 7: []}
    for k in range(len(tab_segs)):
        for rid in small:
            small[rid].extend(tabs[k][0][rid])
    cellname = resolve_names(small[3])
    propname = resolve_names(small[7])
    target = frozenset([GDS_PROP] + [r for r, s in propname.items() if s == GDS_PROP])
    name_of = lambda key: cellname.get(key, '#%d' % key) if isinstance(key, int) else key
    # 2 which cell is the top
    if top is None:
        top_k = max(size, key=size.get)
    else:
        cand = [k for k, key in cells if name_of(key) == top]
        if not cand:
            raise ValueError('top cell %r not found' % top)
        top_k = cand[0]
    top_name = name_of(dict(cells)[top_k])
    top_segs = segs[top_k]
    masters = [(k, key) for k, key in cells if k != top_k]
    # 3 queue the master cells and the pieces of the top cell together
    work = [('c', k, sum(s[5] for s in segs[k])) for k, _ in masters] + [('t', j, s[5]) for j, s in enumerate(top_segs)]
    work.sort(key=lambda x: -x[2])
    n2, why = pick_jobs([x[2] for x in work], jobs)
    ncb = sum(1 for s in top_segs if s[2] == 'cb')
    say('top cell %s: %d pieces (%d compressed), %.1f MB; masters %d -> %d procs (%s)' % (
        top_name, len(top_segs), ncb, sum(s[5] for s in top_segs) / 1e6, len(masters), n2, why))
    if ui:
        ui.box('work plan', [
            ('top cell', '%s: %d pieces (%d compressed), %.1f MB uncompressed' % (top_name, len(top_segs), ncb, sum(s[5] for s in top_segs) / 1e6)),
            ('other cells', _n(len(masters))),
            ('processes', '%d  = %s' % (n2, why))])
    if len(top_segs) <= 1:
        warn(msgs, 'top cell is a single piece (no CBLOCK split points): decoded on one core')
    mres = {}
    tres = {}
    with Pool(n2, _init, (path, tmpdir, target, boundary)) as p:
        pend = []
        for kind, k, _ in work:
            if kind == 'c':
                pend.append(p.apply_async(job_cell, ((k, segs[k]),)))
            else:
                pend.append(p.apply_async(job_top, ((k, top_segs[k], None),)))
        if ui:
            ui.wait(pend, [x[2] for x in work], 3, _G['ns'], 'decode', pool=p)
        for (kind, k, _), r in zip(work, pend):
            v = r.get()
            if kind == 'c':
                mres[v[0]] = (v[1], v[2])
            else:
                tres[v[0]] = v[1]
    t1 = time.time()
    # 4 true starting state of every piece in order: patch fields or decode again
    _init(path, tmpdir, target, boundary)
    patches, tailfix, rerun = resolve_carry(top_segs, tres, target)
    if rerun:
        say('re-decoded %d pieces with the true starting state' % rerun)
    if ui:
        ui.done()
    # 5 merge into one database
    if os.path.exists(out):
        os.remove(out)
    db = sqlite3.connect(out)
    db.executescript('''pragma journal_mode=off; pragma synchronous=off; pragma page_size=65536; pragma cache_size=-1000000;
        create table master(id integer primary key, name text, x0 int, y0 int, x1 int, y1 int, has_bbox int);
        create table inst(id integer primary key, master int, x0 int, y0 int, x1 int, y1 int, ori int, name text, tile int);
        create table meta(key text primary key, value);''')
    tdb = os.path.join(tmpdir, 'side.db')
    db.execute('attach ? as side', (tdb,))
    db.executescript('create table side.mkey(key primary key, id int) without rowid;'
                     'create table side.mori(id int, ori int, a int, b int, c int, d int, primary key(id, ori)) without rowid;'
                     'create table side.pstr(id integer primary key, name text);')
    hier = 0
    nobox = 0
    dims = {}
    for mid, (k, key) in enumerate(masters, 1):
        bb, npl = mres[k]
        hier += npl
        nm = name_of(key)
        if bb is None:
            nobox += 1
        x0, y0, x1, y1 = bb or (0, 0, 0, 0)
        db.execute('insert into master values(?,?,?,?,?,?,?)', (mid, nm, x0, y0, x1, y1, 1 if bb else 0))
        db.execute('insert or ignore into side.mkey values(?,?)', (nm, mid))
        if isinstance(key, int):
            db.execute('insert or ignore into side.mkey values(?,?)', (key, mid))
        dims[mid] = max(x1 - x0, y1 - y0)
        for ori in range(8):
            a, b, c, d = (x0, -y1, x1, -y0) if ori & 4 else (x0, y0, x1, y1)
            r = ori & 3
            box = (a, b, c, d) if r == 0 else (-d, a, -b, c) if r == 1 else (-c, -d, -a, -b) if r == 2 else (b, -c, d, -a)
            db.execute('insert into side.mori values(?,?,?,?,?,?)', (mid, ori) + box)
    key2id = dict(db.execute('select key, id from side.mkey'))
    if hier and _G.get('strict'):
        db.close()
        clear_out(out)
        raise ValueError('this file has more than one level: %d placements sit inside cells below the top cell, and --top-only would leave '
                         'them out. Run without --top-only to keep the hierarchy.' % hier)
    if hier:
        warn(msgs, '%d placements inside master cells are not expanded (hierarchy below top)' % hier)
    if nobox:
        warn(msgs, '%d of %d master cells have no shape on layer %d/%d: their instances get a point box' % (
            nobox, len(masters), boundary[0], boundary[1]))
    # PROPSTRING
    base = 0
    for k in range(len(tab_segs)):
        nps, expl = tabs[k][1], tabs[k][2]
        if nps:
            db.execute('attach ? as s', (os.path.join(tmpdir, 'ps_%d.db' % k),))
            db.execute('insert into side.pstr select coalesce(ref, k - 1 + ?), name from s.s', (base,))
            db.commit()
            db.execute('detach s')
            if not expl:
                base += nps
    # tile size: covers 99.9% of the instances
    counts = collections.Counter()
    ext = None
    skipped = 0
    for j in range(len(top_segs)):
        m = tres[j]
        skipped += m['skipped']
        cnt = dict(m['counts'])
        pt = patches[j]
        if pt and pt[0] and -1 in cnt:
            cnt[pt[1]] = cnt.get(pt[1], 0) + cnt.pop(-1)
        for ck, v in cnt.items():
            counts[key2id.get(ck)] += v
        e = m.get('ext')
        if e:
            ax = pt[3] if pt and pt[2] else 0
            ay = pt[5] if pt and pt[4] else 0
            e = (min(e[0], e[0] + ax), min(e[1], e[1] + ay), max(e[2], e[2] + ax), max(e[3], e[3] + ay))
            ext = e if ext is None else (min(ext[0], e[0]), min(ext[1], e[1]), max(ext[2], e[2]), max(ext[3], e[3]))
    if skipped:
        warn(msgs, '%d placements with magnification or non-90-degree angle were left out' % skipped)
    if counts.get(None):
        warn(msgs, '%d instances reference a cell that is not defined in this file' % counts[None])
    total = sum(counts.values())
    T = 256
    acc = 0
    for mid, v in sorted(((m, v) for m, v in counts.items() if m), key=lambda x: dims[x[0]]):
        if total and acc >= tile_cover * total:
            break
        acc += v
        while T < dims[mid]:
            T *= 2
    maxdim = max(dims.values()) if dims else 0
    ox = (ext[0] if ext else 0) - maxdim - T
    oy = (ext[1] if ext else 0) - maxdim - T
    sql = '''insert into inst(master,x0,y0,x1,y1,ori,name,tile)
        select k.id, r.x+ifnull(o.a,0), r.y+ifnull(o.b,0), r.x+ifnull(o.c,0), r.y+ifnull(o.d,0), r.ori,
               case when typeof(r.nm)='integer' then (select name from side.pstr where id=r.nm) else r.nm end,
               case when ifnull(max(o.c-o.a, o.d-o.b),0) > :T then null
                    else ((r.x+ifnull(o.a,0)-:ox)/:T)*16777216 + (r.y+ifnull(o.b,0)-:oy)/:T end
        from s.raw r left join side.mkey k on k.key=r.cell left join side.mori o on o.id=k.id and o.ori=r.ori order by r.k'''
    partfiles = None
    if _G.get('parts'):
        # no merge: every process writes its own final file and index; only master and meta stay here
        items = [(tres[j]['rows'], 'top_%d' % j, patches[j], tuple(tailfix.get(j, ())), sql, {'T': T, 'ox': ox, 'oy': oy})
                 for j in range(len(top_segs)) if tres[j]['rows']]
        schema = 'create table inst(id integer primary key, master int, x0 int, y0 int, x1 int, y1 int, ori int, name text, tile int);'
        n_parts, partfiles, _ = write_parts(db, out, tmpdir, schema, 'create index inst_tile on inst(tile)', 'inst', items, jobs or cpu_count(),
                                         (path, tmpdir, target, boundary), ui)
        db.execute('drop table inst')
        t2 = time.time()
    else:
        tot_rows = sum(tres[j]['rows'] for j in range(len(top_segs)))
        done_rows = 0
        if ui:
            ui.start(4, 5, 'merge', tot_rows, 'rows')
        for j in range(len(top_segs)):
            if not tres[j]['rows']:
                continue
            done_rows += tres[j]['rows']
            if ui:
                ui.update(done_rows - tres[j]['rows'])
            db.execute('attach ? as s', (os.path.join(tmpdir, 'top_%d.db' % j),))
            pt = patches[j]
            if pt:
                n_cell, c_cell, n_x, c_x, n_y, c_y, n_pend = pt
                if n_cell: db.execute('update s.raw set cell=? where k<=?', (c_cell, n_cell))
                if n_x and c_x: db.execute('update s.raw set x=x+? where k<=?', (c_x, n_x))
                if n_y and c_y: db.execute('update s.raw set y=y+? where k<=?', (c_y, n_y))
                if n_pend: db.execute('update s.raw set nm=null where k<=?', (n_pend,))
            for a, b, nm in tailfix.get(j, ()):
                db.execute('update s.raw set nm=? where k>? and k<=?', (nm, a, b))
            db.execute(sql, {'T': T, 'ox': ox, 'oy': oy})
            db.commit()
            db.execute('detach s')
        t2 = time.time()
        if ui:
            ui.done()
            ui.start(5, 5, 'index', 0)
        db.execute('create index inst_tile on inst(tile)')
    n_inst = n_parts if partfiles is not None else db.execute('select count(*) from inst').fetchone()[0]
    if partfiles is not None:
        db.execute('insert into meta values(?,?)', ('layout', 'parts'))
    for k, v in (('source', os.path.abspath(path)), ('top', top_name), ('grid_per_um', unit), ('tile', T), ('ox', ox), ('oy', oy),
                 ('boundary', '%d/%d' % boundary), ('instances', n_inst), ('masters', len(masters)),
                 ('procs_tables', n1), ('procs_cells', n2), ('pieces_top', len(top_segs)), ('redecoded', rerun),
                 ('warnings', '\n'.join(msgs))):
        db.execute('insert into meta values(?,?)', (k, v))
    db.commit()
    db.execute('detach side')
    db.close()
    t3 = time.time()
    say('instances %d, tile %d; decode %.1fs, merge %.1fs, index %.1fs, total %.1fs' % (
        n_inst, T, t1 - t0, t2 - t1, t3 - t2, t3 - t0))
    if ui:
        ui.done()
        ui.summary('done', [('instances', _n(n_inst))] + ([('re-decoded', '%d piece(s) decoded again with the true starting state' % rerun)] if rerun else []) + [('output', out_text(out, partfiles))],
                   stage_sec(t0, tn, t1, t2, t3, partfiles is not None), msgs, '%s at %s X Y   (add --um for microns)' % (os.path.basename(sys.argv[0]) or 'table.py', out))
    return {'instances': n_inst, 'procs': n2, 'procs_tables': n1, 'tile': T, 'warnings': msgs, 'redecoded': rerun,
            'pieces': [(top_segs[j][5], tres[j].get('sec', 0.0), tres[j]['rows']) for j in range(len(top_segs))],
            'parts': len(partfiles) if partfiles is not None else 0,
            'sec': {'decode': t1 - t0, 'merge': t2 - t1, 'index': t3 - t2}}


def out_text(out, partfiles):
    if partfiles is None:
        return '%s (%s)' % (out, _fsize(os.path.getsize(out)))
    tot = os.path.getsize(out) + sum(os.path.getsize(os.path.join(parts_dir(out), f)) for f, _ in partfiles)
    return '%s + %d part files in %s (%s in all)' % (out, len(partfiles), os.path.basename(parts_dir(out)) + '/', _fsize(tot))


def stage_sec(t0, tn, t1, t2, t3, parts):
    d = {'scan': _G['t_scan'], 'names': tn - t0 - _G['t_scan'], 'decode': t1 - tn}
    if parts:
        d['write'] = t3 - t1
    else:
        d['merge'] = t2 - t1; d['index'] = t3 - t2
    return d




def box_fwd(box, x, y, ori):
    """Box in child coordinates -> parent coordinates through a placement (flip, then rotate, then translate)."""
    a, b, c, d = box
    if ori & 4:
        a, b, c, d = a, -d, c, -b
    r = ori & 3
    if r == 1:
        a, b, c, d = -d, a, -b, c
    elif r == 2:
        a, b, c, d = -c, -d, -a, -b
    elif r == 3:
        a, b, c, d = b, -c, d, -a
    return (a + x, b + y, c + x, d + y)


def pt_inv(px, py, x, y, ori):
    """A point in parent coordinates -> coordinates inside the child of that placement."""
    dx, dy = px - x, py - y
    r = ori & 3
    if r == 1:
        dx, dy = dy, -dx
    elif r == 2:
        dx, dy = -dx, -dy
    elif r == 3:
        dx, dy = -dy, dx
    if ori & 4:
        dy = -dy
    return dx, dy


def hbuild(path, out, boundary=(108, 0), top=None, jobs=None, tmp=None, quiet=False, tile_cover=0.999, ui=None, parts=False, shapes=None):
    """Hier mode (not flattened): one row per placement record; table size follows what the file contains.
    parts=True: no merge. Placements stay in out.parts/part_NNN.db written by each process; out holds cell and meta."""
    t0 = time.time()
    msgs = []
    _G['parts'] = parts; _G['ns'] = 4 if parts else 5
    clear_out(out)
    say = (lambda *a: None) if quiet or ui else (lambda *a: print(*a, flush=True))
    _G['ui'] = ui
    _G['mode'] = 'hierarchy kept'
    FANCY[0] = bool(ui)
    if ui:
        ui.box('OASIS -> SQLite (%s)' % _G['mode'], [
            ('input', path), ('size', _fsize(os.path.getsize(path))), ('output', out), ('boundary', 'layer %d/%d' % boundary)])
        ui.start(1, _G['ns'], 'scan', 0, '', os.path.getsize(path) / 1e6, 'MB')
    unit, items, cells, segs, size = plan(path, progress=(lambda i: ui.update(0, i / 1e6)) if ui else None)
    _G['t_scan'] = time.time() - t0
    if ui:
        ui.done()
    if not cells:
        raise ValueError('no cells in file')
    tmpdir = tempfile.mkdtemp(prefix='table_', dir=tmp)
    QUIET[0] = quiet
    try:
        res = _hbuild(path, out, boundary, top, jobs, tmpdir, say, msgs, unit, cells, segs, size, t0, tile_cover)
    finally:
        if _G.get('f'):
            _G.pop('f').close()
        shutil.rmtree(tmpdir, ignore_errors=True)
    if shapes:
        res['shapes'] = build_shapes(path, out, shapes, cells, segs, size, jobs, ui, say)
    return res


def _hbuild(path, out, boundary, top, jobs, tmpdir, say, msgs, unit, cells, segs, size, t0, tile_cover):
    tab_segs = segs[None]
    # 1 name tables
    w = [s[5] for s in tab_segs]
    n1, why = pick_jobs(w, jobs)
    order = sorted(range(len(tab_segs)), key=lambda k: -tab_segs[k][5])
    ui = _G.get('ui')
    with Pool(n1, _init, (path, tmpdir, frozenset(), None)) as p:
        pend = [p.apply_async(job_table, ((k, tab_segs[k]),)) for k in order]
        if ui:
            ui.wait(pend, [tab_segs[k][5] for k in order], 2, _G['ns'], 'names', pool=p)
            ui.done()
        tabs = dict((k, (small, nps, expl)) for k, small, nps, expl in (r.get() for r in pend))
    tn = time.time()
    small = {3: [], 5: [], 7: []}
    for k in range(len(tab_segs)):
        for rid in small:
            small[rid].extend(tabs[k][0][rid])
    cellname = resolve_names(small[3])
    propname = resolve_names(small[7])
    target = frozenset([GDS_PROP] + [r for r, s in propname.items() if s == GDS_PROP])
    name_of = lambda key: cellname.get(key, '#%d' % key) if isinstance(key, int) else key
    # 2 decode every cell once; large cells made of several blocks are decoded piece by piece
    cid = {k: n for n, (k, _) in enumerate(cells, 1)}
    segmode = set(k for k, _ in cells if len(segs[k]) > 1 and size[k] > SEG_MIN)
    work = []
    for k, _ in cells:
        if k in segmode:
            work += [('t', k, j, s[5]) for j, s in enumerate(segs[k])]
    # remaining cells sorted large to small: a large one is its own pack, small ones are packed up to the target size
    rest = sorted(((size[k], k) for k, _ in cells if k not in segmode), reverse=True)
    goal = max(sum(w for w, _ in rest) / ((jobs or cpu_count()) * 16.0), 1 << 18)
    batches = []
    cur = []; cw = 0
    for w, k in rest:
        if w >= goal:
            batches.append(([k], w))
            continue
        cur.append(k); cw += w
        if cw >= goal or len(cur) >= 4096:
            batches.append((cur, cw)); cur = []; cw = 0
    if cur:
        batches.append((cur, cw))
    work += [('b', b, 0, w) for b, (_, w) in enumerate(batches)]
    work.sort(key=lambda x: -x[3])
    n2, why = pick_jobs([x[3] for x in work], jobs)
    say('cells %d (%d decoded piece by piece), %.1f MB -> %d procs (%s)' % (len(cells), len(segmode), sum(x[3] for x in work) / 1e6, n2, why))
    if ui:
        big = max(work, key=lambda x: x[3])
        ui.box('work plan', [
            ('cells', '%s  (%.1f MB uncompressed, %d split piece by piece)' % (_n(len(cells)), sum(x[3] for x in work) / 1e6, len(segmode))),
            ('largest piece', '%.1f MB in %s: one core, sets the decode floor' % (big[3] / 1e6, ('cell ' + name_of(dict(cells)[big[1] if big[0] == 't' else batches[big[1]][0][0]])) if big[0] == 't' or len(batches[big[1]][0]) == 1 else 'a pack of %d small cells' % len(batches[big[1]][0]))),
            ('packs', '%s cells in %s packs%s' % (_n(len(rest)), _n(len(batches)), '; positions from the offset table' if _G.get('offsets') else '')),
            ('processes', '%d  = %s' % (n2, why))])
    cres = {}
    bfiles = []
    sres = collections.defaultdict(dict)
    with Pool(n2, _init, (path, tmpdir, target, boundary)) as p:
        pend = []
        for kind, k, j, _ in work:
            if kind == 'b':
                pend.append(p.apply_async(job_batch_h, ((k, [(c, segs[c]) for c in batches[k][0]]),)))
            else:
                pend.append(p.apply_async(job_top, ((j, segs[k][j], None, 'c%d' % k),)))
        if ui:
            ui.wait(pend, [x[3] for x in work], 3, _G['ns'], 'decode', pool=p)
            ui.done()
        for (kind, k, j, _), r in zip(work, pend):
            v = r.get()
            if kind == 'b':
                for c, m in v[1]:
                    cres[c] = m
                if v[2]:
                    bfiles.append('b%d' % k)
            else:
                sres[k][j] = v[1]
    t1 = time.time()
    # 3 cells decoded piece by piece: connect the fields across blocks
    _init(path, tmpdir, target, boundary)
    rerun = 0
    shards = {}     # cell -> [(file name, patch, tail names, meta)]
    for k, _ in cells:
        if k in segmode:
            patches, tailfix, rr = resolve_carry(segs[k], sres[k], target, 'c%d' % k)
            rerun += rr
            shards[k] = [('c%d_%d' % (k, j), patches[j], tailfix.get(j, ()), sres[k][j]) for j in range(len(segs[k])) if sres[k][j]['rows']]
        else:
            shards[k] = [(None, None, (), cres[k])] if cres[k]['rows'] else []
    # 4 who places whom
    keymap = {}
    for k, key in cells:
        keymap.setdefault(name_of(key), k)
        if isinstance(key, int):
            keymap.setdefault(key, k)
    counts = {}
    rawext = {}
    skipped = 0
    for k, _ in cells:
        cnt = collections.Counter()
        ext = None
        for _, pt, _, m in shards[k]:
            skipped += m['skipped']
            c = dict(m['counts'])
            if pt and pt[0] and -1 in c:
                c[pt[1]] = c.get(pt[1], 0) + c.pop(-1)
            for ck, v in c.items():
                cnt[keymap.get(ck)] += v
            e = m.get('ext')
            if e:
                ax = pt[3] if pt and pt[2] else 0
                ay = pt[5] if pt and pt[4] else 0
                e = (min(e[0], e[0] + ax), min(e[1], e[1] + ay), max(e[2], e[2] + ax), max(e[3], e[3] + ay))
                ext = e if ext is None else (min(ext[0], e[0]), min(ext[1], e[1]), max(ext[2], e[2]), max(ext[3], e[3]))
        counts[k] = cnt
        rawext[k] = ext
    if skipped:
        warn(msgs, '%d placements with magnification or non-90-degree angle were left out' % skipped)
    undefined = sum(c.get(None, 0) for c in counts.values())
    if undefined:
        warn(msgs, '%d placements reference a cell that is not defined in this file' % undefined)
    referenced = set(c for cnt in counts.values() for c in cnt if c is not None)
    roots = [k for k, _ in cells if k not in referenced]
    if top is not None:
        cand = [k for k, key in cells if name_of(key) == top]
        if not cand:
            raise ValueError('top cell %r not found' % top)
        top_k = cand[0]
    else:
        if not roots:
            raise ValueError('every cell is placed by another cell (reference cycle)')
        top_k = max(roots, key=lambda k: size[k])
        if len(roots) > 1:
            warn(msgs, '%d cells are not placed by any other cell; using %s as top (give --top to choose)' % (len(roots), name_of(dict(cells)[top_k])))
    # bottom-up order
    order = []
    state = {}
    for k0, _ in cells:
        stack = [(k0, iter(sorted(c for c in counts[k0] if c is not None)))]
        if state.get(k0):
            continue
        state[k0] = 1
        while stack:
            k, it = stack[-1]
            for c in it:
                if state.get(c) == 1:
                    raise ValueError('reference cycle through cell %s' % name_of(dict(cells)[c]))
                if not state.get(c):
                    state[c] = 1
                    stack.append((c, iter(sorted(x for x in counts[c] if x is not None))))
                    break
            else:
                state[k] = 2
                order.append(k)
                stack.pop()
    # 5 write one database
    if os.path.exists(out):
        os.remove(out)
    db = sqlite3.connect(out)
    db.executescript('''pragma journal_mode=off; pragma synchronous=off; pragma page_size=65536; pragma cache_size=-1000000;
        create table cell(id integer primary key, name text, x0 int, y0 int, x1 int, y1 int, box_src int, n_place int, tile int, ox int, oy int);
        create table place(id integer primary key, parent int, child int, x int, y int, ori int, name text, x0 int, y0 int, x1 int, y1 int, tile int);
        create table meta(key text primary key, value);''')
    db.execute('attach ? as side', (os.path.join(tmpdir, 'side.db'),))
    db.executescript('create table side.mkey(key primary key, id int) without rowid;'
                     'create table side.mori(id int, ori int, a int, b int, c int, d int, primary key(id, ori)) without rowid;'
                     'create table side.pstr(id integer primary key, name text);')
    for key, k in keymap.items():
        db.execute('insert or ignore into side.mkey values(?,?)', (key, cid[k]))
    base = 0
    for k in range(len(tab_segs)):
        nps, expl = tabs[k][1], tabs[k][2]
        if nps:
            db.execute('attach ? as s', (os.path.join(tmpdir, 'ps_%d.db' % k),))
            db.execute('insert into side.pstr select coalesce(ref, k - 1 + ?), name from s.s', (base,))
            db.commit()
            db.execute('detach s')
            if not expl:
                base += nps
    sql = '''insert into place(parent,child,x,y,ori,name,x0,y0,x1,y1,tile)
        select :P, k.id, r.x, r.y, r.ori,
               case when typeof(r.nm)='integer' then (select name from side.pstr where id=r.nm) else r.nm end,
               r.x+ifnull(o.a,0), r.y+ifnull(o.b,0), r.x+ifnull(o.c,0), r.y+ifnull(o.d,0),
               case when ifnull(max(o.c-o.a, o.d-o.b),0) > :T then null
                    else ((r.x+ifnull(o.a,0)-:ox)/:T)*16777216 + (r.y+ifnull(o.b,0)-:oy)/:T end
        from s.raw r left join side.mkey k on k.key=r.cell left join side.mori o on o.id=k.id and o.ori=r.ori order by r.k'''
    ext = {}
    src_n = collections.Counter()
    leafcount = {}
    cellkey = dict(cells)   # do not rebuild inside the loop: with many cells that becomes quadratic
    partfiles = None
    if _G.get('parts'):
        # no merge: boxes are not computed from a finished table but bottom-up from the per-worker statistics
        # (origin range per child cell and orientation); then every process writes its final file and index. Only cell is written here.
        cellrows = []; morirows = []; lvlrows = []; par = {}
        for k in order:
            st = {}
            if k in segmode:
                for name, pt, tfix, m in shards[k]:
                    for key, b in (m.get('st') or {}).items():
                        st_add(st, key, *b)
                    for idx, (ck, x, y, ori) in enumerate(m.get('lrows') or ()):
                        if pt:
                            if idx < pt[0]: ck = pt[1]
                            if idx < pt[2] and pt[3]: x += pt[3]
                            if idx < pt[4] and pt[5]: y += pt[5]
                        st_add(st, (ck, ori), x, y, x, y)
            elif cres[k]['rows']:
                st = cres[k].get('st') or {}
            kid = None
            for (ck, ori), (ax, ay, bx, by) in st.items():
                c = keymap.get(ck)
                b = box_fwd(ext[c] if c is not None else (0, 0, 0, 0), 0, 0, ori)
                q = (ax + b[0], ay + b[1], bx + b[2], by + b[3])
                kid = q if kid is None else (min(kid[0], q[0]), min(kid[1], q[1]), max(kid[2], q[2]), max(kid[3], q[3]))
            nrow = sum(counts[k].values())
            T = 256
            ox = oy = 0
            if shards[k]:
                dims = {c: max(ext[c][2] - ext[c][0], ext[c][3] - ext[c][1]) for c in counts[k] if c is not None}
                total = nrow
                acc = 0
                for c, v in sorted(((c, v) for c, v in counts[k].items() if c is not None), key=lambda x: dims[x[0]]):
                    if total and acc >= tile_cover * total:
                        break
                    acc += v
                    while T < dims[c]:
                        T *= 2
                maxdim = max(dims.values()) if dims else 0
                e = rawext[k] or (0, 0, 0, 0)
                ox = e[0] - maxdim - T
                oy = e[1] - maxdim - T
                lvlrows.append((k, cid[k], T, ox, oy))
            par[k] = (T, ox, oy)
            own = absrc = None
            if k not in segmode:
                own = cres[k]['bbox']
                absrc = cres[k]['abox']
            if own and kid:
                e = (min(own[0], kid[0]), min(own[1], kid[1]), max(own[2], kid[2]), max(own[3], kid[3]))
                src = 1
            elif own:
                e, src = own, 1
            elif kid:
                e, src = kid, 2
            elif absrc:
                e, src = absrc, 3
            else:
                e, src = (0, 0, 0, 0), 0
            ext[k] = e
            src_n[src] += 1
            leafcount[k] = sum(v * leafcount[c] for c, v in counts[k].items() if c is not None) + counts[k].get(None, 0) if nrow else 1
            cellrows.append((cid[k], name_of(cellkey[k]), e[0], e[1], e[2], e[3], src, nrow, T, ox, oy))
            for ori in range(8):
                morirows.append((cid[k], ori) + box_fwd(e, 0, 0, ori))
        db.executemany('insert into cell values(?,?,?,?,?,?,?,?,?,?,?)', cellrows)
        db.executemany('insert into side.mori values(?,?,?,?,?,?)', morirows)
        db.execute('create table side.lvl(owner integer primary key, pid int, T int, ox int, oy int)')
        db.executemany('insert into side.lvl values(?,?,?,?,?)', lvlrows)
        sql_pack = """insert into place(parent,child,x,y,ori,name,x0,y0,x1,y1,tile)
            select l.pid, k.id, r.x, r.y, r.ori,
                   case when typeof(r.nm)='integer' then (select name from side.pstr where id=r.nm) else r.nm end,
                   r.x+ifnull(o.a,0), r.y+ifnull(o.b,0), r.x+ifnull(o.c,0), r.y+ifnull(o.d,0),
                   case when ifnull(max(o.c-o.a, o.d-o.b),0) > l.T then null
                        else ((r.x+ifnull(o.a,0)-l.ox)/l.T)*16777216 + (r.y+ifnull(o.b,0)-l.oy)/l.T end
            from s.raw r join side.lvl l on l.owner=r.owner
                 left join side.mkey k on k.key=r.cell left join side.mori o on o.id=k.id and o.ori=r.ori order by r.k"""
        brow = {'b%d' % b: sum(cres[c]['rows'] for c in ks) for b, (ks, _) in enumerate(batches)}
        items = [(brow[name], name, None, (), sql_pack, {}) for name in bfiles]
        for k in segmode:
            T, ox, oy = par[k]
            items += [(m['rows'], name, pt, tuple(tfix), sql, {'P': cid[k], 'T': T, 'ox': ox, 'oy': oy}) for name, pt, tfix, m in shards[k]]
        schema = 'create table place(id integer primary key, parent int, child int, x int, y int, ori int, name text, x0 int, y0 int, x1 int, y1 int, tile int);'
        if ui:
            ui.out(' cell boxes computed for %s cells in %.1fs (one core)' % (_n(len(order)), time.time() - t1))
        n_parts, partfiles, where = write_parts(db, out, tmpdir, schema, 'create index place_pt on place(parent, tile)', 'place', items,
                                                jobs or cpu_count(), (path, tmpdir, target, boundary), ui)
        # which part files hold the placements of each cell: a query opens only those
        cp = set()
        for b, (ks, _) in enumerate(batches):
            if 'b%d' % b in where:
                cp.update((cid[c], where['b%d' % b]) for c in ks if cres[c]['rows'])
        for k in segmode:
            cp.update((cid[k], where[name]) for name, _, _, _ in shards[k])
        db.execute('drop table place')
        db.execute('create table cellpart(cell int, part int, primary key(cell, part)) without rowid')
        db.executemany('insert into cellpart values(?,?)', sorted(cp))
        db.execute('insert into meta values(?,?)', ('layout', 'parts'))
        t2 = time.time()
    else:
        if ui:
            ui.start(4, 5, 'merge', len(order), 'cells')
        # load all pack files into one table first (one attach per pack, not per cell)
        db.execute('create table side.allraw(owner int, cell, x int, y int, ori int, nm)')
        for name in bfiles:
            db.execute('attach ? as s', (os.path.join(tmpdir, name + '.db'),))
            db.execute('insert into side.allraw select owner, cell, x, y, ori, nm from s.raw order by k')
            db.commit()
            db.execute('detach s')
        db.execute('create index side.allraw_owner on allraw(owner)')
        db.execute('create table side.lvl(seq integer primary key, owner int, pid int, T int, ox int, oy int)')
        sql_lvl = """insert into place(parent,child,x,y,ori,name,x0,y0,x1,y1,tile)
            select l.pid, k.id, r.x, r.y, r.ori,
                   case when typeof(r.nm)='integer' then (select name from side.pstr where id=r.nm) else r.nm end,
                   r.x+ifnull(o.a,0), r.y+ifnull(o.b,0), r.x+ifnull(o.c,0), r.y+ifnull(o.d,0),
                   case when ifnull(max(o.c-o.a, o.d-o.b),0) > l.T then null
                        else ((r.x+ifnull(o.a,0)-l.ox)/l.T)*16777216 + (r.y+ifnull(o.b,0)-l.oy)/l.T end
            from side.lvl l cross join side.allraw r on r.owner=l.owner
                 left join side.mkey k on k.key=r.cell left join side.mori o on o.id=k.id and o.ori=r.ori order by l.seq, r.rowid"""
        # level: leaves are 0, others are deepest child + 1. Cells of one level are independent: one SQL statement writes them
        level = {}
        bylev = collections.defaultdict(list)
        for k in order:
            lv = 1 + max([level[c] for c in counts[k] if c is not None] or [-1])
            level[k] = lv
            bylev[lv].append(k)
        done_cells = 0
        for lv in sorted(bylev):
            ks = bylev[lv]
            par = {}
            rows_lvl = []
            for k in ks:
                T = 256
                ox = oy = 0
                if shards[k]:
                    dims = {c: max(ext[c][2] - ext[c][0], ext[c][3] - ext[c][1]) for c in counts[k] if c is not None}
                    total = sum(counts[k].values())
                    acc = 0
                    for c, v in sorted(((c, v) for c, v in counts[k].items() if c is not None), key=lambda x: dims[x[0]]):
                        if total and acc >= tile_cover * total:
                            break
                        acc += v
                        while T < dims[c]:
                            T *= 2
                    maxdim = max(dims.values()) if dims else 0
                    e = rawext[k] or (0, 0, 0, 0)
                    ox = e[0] - maxdim - T
                    oy = e[1] - maxdim - T
                    if k not in segmode:
                        rows_lvl.append((k, cid[k], T, ox, oy))
                par[k] = (T, ox, oy)
            before = db.execute('select ifnull(max(id),0) from place').fetchone()[0]
            if rows_lvl:
                db.execute('delete from side.lvl')
                db.executemany('insert into side.lvl(owner,pid,T,ox,oy) values(?,?,?,?,?)', rows_lvl)
                db.execute(sql_lvl)
            for k in ks:
                if k in segmode and shards[k]:
                    T, ox, oy = par[k]
                    for name, pt, tfix, m in shards[k]:
                        db.execute('attach ? as s', (os.path.join(tmpdir, name + '.db'),))
                        if pt:
                            n_cell, c_cell, n_x, c_x, n_y, c_y, n_pend = pt
                            if n_cell: db.execute('update s.raw set cell=? where k<=?', (c_cell, n_cell))
                            if n_x and c_x: db.execute('update s.raw set x=x+? where k<=?', (c_x, n_x))
                            if n_y and c_y: db.execute('update s.raw set y=y+? where k<=?', (c_y, n_y))
                            if n_pend: db.execute('update s.raw set nm=null where k<=?', (n_pend,))
                        for a, b, nm in tfix:
                            db.execute('update s.raw set nm=? where k>? and k<=?', (nm, a, b))
                        db.execute(sql, {'P': cid[k], 'T': T, 'ox': ox, 'oy': oy})
                        db.commit()
                        db.execute('detach s')
            stats = {r[0]: r[1:] for r in db.execute(
                'select parent, min(x0), min(y0), max(x1), max(y1), count(*) from place where id>? group by parent', (before,))}
            cellrows = []
            morirows = []
            for k in ks:
                me = cid[k]
                own = absrc = None
                if k not in segmode:
                    own = cres[k]['bbox']
                    absrc = cres[k]['abox']
                T, ox, oy = par[k]
                r = stats.get(me)
                nrow = r[4] if r else 0
                kid = r[:4] if nrow else None
                if own and kid:
                    e = (min(own[0], kid[0]), min(own[1], kid[1]), max(own[2], kid[2]), max(own[3], kid[3]))
                    src = 1
                elif own:
                    e, src = own, 1
                elif kid:
                    e, src = kid, 2
                elif absrc:
                    e, src = absrc, 3
                else:
                    e, src = (0, 0, 0, 0), 0
                ext[k] = e
                src_n[src] += 1
                leafcount[k] = sum(v * leafcount[c] for c, v in counts[k].items() if c is not None) + counts[k].get(None, 0) if nrow else 1
                cellrows.append((me, name_of(cellkey[k]), e[0], e[1], e[2], e[3], src, nrow, T, ox, oy))
                for ori in range(8):
                    morirows.append((me, ori) + box_fwd(e, 0, 0, ori))
            db.executemany('insert into cell values(?,?,?,?,?,?,?,?,?,?,?)', cellrows)
            db.executemany('insert into side.mori values(?,?,?,?,?,?)', morirows)
            db.commit()
            done_cells += len(ks)
            if ui:
                ui.update(done_cells)
        t2 = time.time()
        if ui:
            ui.done()
            ui.start(5, 5, 'index', 0)
        db.execute('create index place_pt on place(parent, tile)')
    if src_n[3] or src_n[0]:
        warn(msgs, '%d cells have neither a shape on layer %d/%d nor placements: %d use the box of all their rectangles and polygons, %d are a point' % (
            src_n[3] + src_n[0], boundary[0], boundary[1], src_n[3], src_n[0]))
    if segmode:
        warn(msgs, '%d large cells were decoded piece by piece: their box comes from what they place, not from layer %d/%d' % (len(segmode), boundary[0], boundary[1]))
    n_place = n_parts if partfiles is not None else db.execute('select count(*) from place').fetchone()[0]
    for key, v in (('mode', 'hier'), ('source', os.path.abspath(path)), ('top', name_of(dict(cells)[top_k])), ('top_id', cid[top_k]),
                   ('grid_per_um', unit), ('boundary', '%d/%d' % boundary), ('cells', len(cells)), ('placements', n_place),
                   ('flat_instances', leafcount[top_k]), ('procs_tables', n1), ('procs_cells', n2), ('redecoded', rerun),
                   ('warnings', '\n'.join(msgs))):
        db.execute('insert into meta values(?,?)', (key, v))
    db.commit()
    db.execute('detach side')
    db.close()
    t3 = time.time()
    say('cells %d, placement rows %d (flattened this would be %d instances); decode %.1fs, merge %.1fs, index %.1fs, total %.1fs' % (
        len(cells), n_place, leafcount[top_k], t1 - t0, t2 - t1, t3 - t2, t3 - t0))
    if ui:
        ui.done()
        ui.summary('done', [('top cell', name_of(dict(cells)[top_k])), ('cells', _n(len(cells))), ('placement rows', _n(n_place)),
                            ('if flattened', '%s instances' % _n(leafcount[top_k])), ('output', out_text(out, partfiles))],
                   stage_sec(t0, tn, t1, t2, t3, partfiles is not None), msgs, '%s at %s X Y   (add --um for microns)' % (os.path.basename(sys.argv[0]) or 'table.py', out))
    return {'cells': len(cells), 'placements': n_place, 'flat_instances': leafcount[top_k], 'procs': n2, 'warnings': msgs,
            'redecoded': rerun, 'top': name_of(dict(cells)[top_k]), 'parts': len(partfiles) if partfiles is not None else 0, 'sec': {'decode': t1 - t0, 'merge': t2 - t1, 'index': t3 - t2}}


def _hopen(dbpath):
    db = sqlite3.connect(dbpath)
    meta = dict(db.execute('select key, value from meta'))
    if meta.get('mode') != 'hier':
        db.close()
        raise ValueError('%s was not built with --hier' % dbpath)
    cellrow = {r[0]: r[1:] for r in db.execute('select id, name, n_place, tile, ox, oy from cell')}
    return db, meta, cellrow


def _place_fetch(dbpath, db, meta):
    """Return (fetch(cell, sql, params) -> rows, close). No-merge output: only the part files holding this cell are opened."""
    if meta.get('layout') != 'parts':
        return (lambda cell, sql, prm: db.execute(sql, prm).fetchall()), db.close
    files = dict(db.execute('select id, file from parts'))
    conns = {}

    def fetch(cell, sql, prm):
        out = []
        for (part,) in db.execute('select part from cellpart where cell=?', (cell,)).fetchall():
            c = conns.get(part)
            if c is None:
                c = conns[part] = sqlite3.connect(os.path.join(parts_dir(dbpath), files[part]))
            out += c.execute(sql, prm).fetchall()
        return out

    def close():
        for c in conns.values():
            c.close()
        db.close()
    return fetch, close


def hregion(dbpath, x0, y0, x1, y1, um=False, leaf_only=False):
    """Region query with the hierarchy kept: yield every placement that touches the rectangle (x0,y0)-(x1,y1) and has no deeper result below it (same format as hat).
    A point query is a rectangle of size 0. leaf_only = lowest level only. When a whole cell lies inside the rectangle its placements are read once and reused."""
    db, meta, cellrow = _hopen(dbpath)
    if um:
        g = meta['grid_per_um']
        x0, y0, x1, y1 = round(x0 * g), round(y0 * g), round(x1 * g), round(y1 * g)
    x0, x1 = min(x0, x1), max(x0, x1)
    y0, y1 = min(y0, y1), max(y0, y1)
    cellbox = {r[0]: r[1:] for r in db.execute('select id, x0, y0, x1, y1 from cell')}
    fetch, close = _place_fetch(dbpath, db, meta)
    q = ('select child, x, y, ori, name, x0, y0, x1, y1 from place where parent=:p %s '
         'and x0<=:X1 and x1>=:X0 and y0<=:Y1 and y1>=:Y0')
    qall = 'select child, x, y, ori, name, x0, y0, x1, y1 from place where parent=:p'
    cache = {}
    cached = [0]

    def rec(cell, r, chain, depth):
        _, _, T, ox, oy = cellrow[cell]
        cb = cellbox[cell]
        if r[0] <= cb[0] and r[1] <= cb[1] and r[2] >= cb[2] and r[3] >= cb[3]:
            rows = cache.get(cell)
            if rows is None:
                rows = fetch(cell, qall, {'p': cell})
                if cached[0] + len(rows) <= 3000000:
                    cache[cell] = rows
                    cached[0] += len(rows)
        else:
            ta, tb = (r[0] - ox) // T - 1, (r[2] - ox) // T
            tc, td = (r[1] - oy) // T - 1, (r[3] - oy) // T
            prm = {'p': cell, 'X0': r[0], 'Y0': r[1], 'X1': r[2], 'Y1': r[3]}
            if (tb - ta + 1) * (td - tc + 1) <= 64:
                tiles = ','.join(str(a * 16777216 + b) for a in range(ta, tb + 1) for b in range(tc, td + 1))
                rows = fetch(cell, q % ('and tile in (%s)' % tiles) + ' union all ' + q % 'and tile is null', prm)
            else:
                rows = fetch(cell, q % '', prm)
        for child, cx, cy, ori, name, bx0, by0, bx1, by1 in rows:
            cname = cellrow[child][0] if child in cellrow else '?'
            link = chain + [(cx, cy, ori, name if name else '<%s>' % cname, cname, (bx0, by0, bx1, by1))]
            deeper = 0
            haskids = child in cellrow and cellrow[child][1]
            if haskids and depth < 64:
                ax, ay = pt_inv(r[0], r[1], cx, cy, ori)
                bx, by = pt_inv(r[2], r[3], cx, cy, ori)
                deeper = yield from rec(child, (min(ax, bx), min(ay, by), max(ax, bx), max(ay, by)), link, depth + 1)
            if not deeper and not (leaf_only and haskids):
                box = link[-1][5]
                for ax, ay, aori, _, _, _ in reversed(link[:-1]):
                    box = box_fwd(box, ax, ay, aori)
                yield {'path': '/'.join(l[3] for l in link), 'cells': '/'.join(l[4] for l in link), 'cell': cname, 'box': box, 'chain': [l[:3] for l in link],
                       'names': [l[3] for l in link], 'leaf': not haskids}
        return len(rows)

    try:
        yield from rec(meta['top_id'], (x0, y0, x1, y1), [], 0)
    finally:
        close()


def hat(dbpath, x, y, um=False):
    """Point query with the hierarchy kept: descend from the top. Return every deepest path:
    [{'path': 'core_2/block_7/nand_5', 'cells': 'CORE/BLOCK/NAND', 'cell': 'NAND', 'box': (x0,y0,x1,y1) in top coordinates,
       'leaf': reached the lowest level, 'chain': (x, y, ori) per level, 'names': instance name per level (a name may contain /)}]"""
    return list(hregion(dbpath, x, y, x, y, um))


def top_box(dbpath):
    db, meta, _ = _hopen(dbpath)
    r = db.execute('select x0, y0, x1, y1 from cell where id=?', (meta['top_id'],)).fetchone()
    db.close()
    return r


def leaves(dbpath):
    """Hier mode: walk the whole tree and yield (path, cell name, box in top coordinates) per lowest-level instance.
    For small files and tests only."""
    db, meta, cellrow = _hopen(dbpath)
    kids = collections.defaultdict(list)
    db.close()
    for parent, child, x, y, ori, name, x0, y0, x1, y1 in read_rows(dbpath, 'place', 'parent, child, x, y, ori, name, x0, y0, x1, y1'):
        kids[parent].append((child, x, y, ori, name, (x0, y0, x1, y1)))

    def rec(cell, chain, names):
        for child, x, y, ori, name, box in kids[cell]:
            cname = cellrow[child][0] if child in cellrow else '?'
            nm = names + [name if name else '<%s>' % cname]
            if child in cellrow and cellrow[child][1]:
                yield from rec(child, chain + [(x, y, ori)], nm)
            else:
                for ax, ay, aori in reversed(chain):
                    box = box_fwd(box, ax, ay, aori)
                yield '/'.join(nm), cname, box

    yield from rec(meta['top_id'], [], [])


def at(dbpath, x, y, um=False):
    """Return the instances covering (x, y): [(instance name, cell name, x0, y0, x1, y1, ori)]."""
    db = sqlite3.connect(dbpath)
    meta = dict(db.execute('select key, value from meta'))
    if um:
        x = round(x * meta['grid_per_um']); y = round(y * meta['grid_per_um'])
    T, ox, oy = meta['tile'], meta['ox'], meta['oy']
    tx, ty = (x - ox) // T, (y - oy) // T
    tiles = [(tx - a) * 16777216 + (ty - b) for a in (0, 1) for b in (0, 1)]
    q = ('select i.name, m.name, i.x0, i.y0, i.x1, i.y1, i.ori from inst i left join master m on m.id=i.master '
         'where %s and i.x0<=:x and i.x1>=:x and i.y0<=:y and i.y1>=:y')
    if meta.get('layout') == 'parts':
        # no-merge output: ask every part file
        names = dict(db.execute('select id, name from master'))
        files = [r[0] for r in db.execute('select file from parts order by id')]
        db.close()
        q = ('select i.name, i.master, i.x0, i.y0, i.x1, i.y1, i.ori from inst i '
             'where %s and i.x0<=:x and i.x1>=:x and i.y0<=:y and i.y1>=:y')
        rows = []
        for f in files:
            c = sqlite3.connect(os.path.join(parts_dir(dbpath), f))
            for r in c.execute(q % 'i.tile in (%d,%d,%d,%d)' % tuple(tiles) + ' union all ' + q % 'i.tile is null', {'x': x, 'y': y}):
                rows.append((r[0], names.get(r[1])) + r[2:])
            c.close()
        return rows
    rows = db.execute(q % 'i.tile in (%d,%d,%d,%d)' % tuple(tiles) + ' union all ' + q % 'i.tile is null', {'x': x, 'y': y}).fetchall()
    db.close()
    return rows


def region_top(dbpath, x0, y0, x1, y1, um=False):
    """Region query on a --top-only table: yield the instances that touch the rectangle (same format as at)."""
    db = sqlite3.connect(dbpath)
    meta = dict(db.execute('select key, value from meta'))
    names = dict(db.execute('select id, name from master'))
    db.close()
    if um:
        g = meta['grid_per_um']
        x0, y0, x1, y1 = round(x0 * g), round(y0 * g), round(x1 * g), round(y1 * g)
    x0, x1 = min(x0, x1), max(x0, x1)
    y0, y1 = min(y0, y1), max(y0, y1)
    for name, master, a, b, c, d, ori in read_rows(dbpath, 'inst', 'name, master, x0, y0, x1, y1, ori'):
        if a <= x1 and c >= x0 and b <= y1 and d >= y0:
            yield (name, names.get(master), a, b, c, d, ori)


def read_rows(dbpath, table, cols):
    """Read all rows of inst or place; works for merged and no-merge output (part files in order)."""
    db = sqlite3.connect(dbpath)
    meta = dict(db.execute('select key, value from meta'))
    if meta.get('layout') == 'parts':
        files = [r[0] for r in db.execute('select file from parts order by id')]
        db.close()
        for f in files:
            c = sqlite3.connect(os.path.join(parts_dir(dbpath), f))
            yield from c.execute('select %s from %s order by id' % (cols, table))
            c.close()
    else:
        yield from db.execute('select %s from %s order by id' % (cols, table))
        db.close()


# ---------- shapes (only with build --shapes LAYER/DATATYPE) ----------
def shapes_dir(out):
    return out + '.shapes'


def parse_layers(text):
    """'68/20,69/20' -> [(68, 20), (69, 20)]. Digits only; a missing datatype means 0."""
    out = []
    for part in text.split(','):
        l, sep, dt = part.strip().replace('.', '/', 1).partition('/')      # 32.50 and 32/50 mean the same
        ok = lambda v: bool(v) and all(ch in '0123456789' for ch in v)
        if not ok(l) or (sep and not ok(dt)):
            raise ValueError('a layer must look like 68/20 (layer/datatype, digits only); got %r' % part)
        if (int(l), int(dt or 0)) not in out:
            out.append((int(l), int(dt or 0)))
    return out


def plist_pts(d, i):
    """Point list -> [(x, y), ...] relative to the first point, which is not included."""
    t, i = u(d, i)
    n, i = u(d, i)
    x = y = 0
    pts = []
    if t < 2:
        horiz = t == 0
        for _ in range(n):
            v, i = sg(d, i)
            if horiz:
                x += v
            else:
                y += v
            horiz = not horiz
            pts.append((x, y))
    elif t < 4:
        for _ in range(n):
            v, i = u(d, i)
            if t == 2:
                dx, dy = DIRS[v & 3]; m = v >> 2
            else:
                dx, dy = DIRS[v & 7]; m = v >> 3
            x += dx * m; y += dy * m
            pts.append((x, y))
    else:
        ddx = ddy = 0
        for _ in range(n):
            dx, dy, i = gdelta(d, i)
            if t == 5:
                ddx += dx; ddy += dy
                dx, dy = ddx, ddy
            x += dx; y += dy
            pts.append((x, y))
    return pts, i


def plist_poly(d, i):
    """Point list of a polygon -> every vertex [(0,0), ...] (relative to the first point). The two all-manhattan forms leave out the last vertex; it is added here."""
    t = d[i]
    pts, i = plist_pts(d, i)
    out = [(0, 0)] + pts
    if t < 2 and pts:
        # last step vertical -> add (0, last y); horizontal -> add (last x, 0), so the edge back to the start is horizontal or vertical as well
        last_vertical = (len(pts) % 2 == 0) == (t == 0)
        out.append((0, pts[-1][1]) if last_vertical else (pts[-1][0], 0))
    return out, i


def ctrap_poly(t, w, h):
    """Vertices of a CTRAPEZOID of type t (relative to the x, y of the record). w, h are the completed width and height. Types 24 and 25 are rectangles: None."""
    T = {0: ((0, 0), (0, h), (w - h, h), (w, 0)), 1: ((0, 0), (0, h), (w, h), (w - h, 0)), 2: ((0, 0), (h, h), (w, h), (w, 0)), 3: ((h, 0), (0, h), (w, h), (w, 0)),
         4: ((0, 0), (h, h), (w - h, h), (w, 0)), 5: ((h, 0), (0, h), (w, h), (w - h, 0)), 6: ((0, 0), (h, h), (w, h), (w - h, 0)), 7: ((h, 0), (0, h), (w - h, h), (w, 0)),
         8: ((0, 0), (0, h), (w, h - w), (w, 0)), 9: ((0, 0), (0, h - w), (w, h), (w, 0)), 10: ((0, 0), (0, h), (w, h), (w, w)), 11: ((0, w), (0, h), (w, h), (w, 0)),
         12: ((0, 0), (0, h), (w, h - w), (w, w)), 13: ((0, w), (0, h - w), (w, h), (w, 0)), 14: ((0, 0), (0, h - w), (w, h), (w, w)), 15: ((0, w), (0, h), (w, h - w), (w, 0)),
         16: ((0, 0), (0, w), (w, 0)), 17: ((0, 0), (0, w), (w, w)), 18: ((0, 0), (w, w), (w, 0)), 19: ((0, w), (w, w), (w, 0)),
         20: ((0, 0), (h, h), (2 * h, 0)), 21: ((0, h), (2 * h, h), (h, 0)), 22: ((0, 0), (0, 2 * w), (w, w)), 23: ((0, w), (w, 2 * w), (w, 0))}
    return list(T[t]) if t in T else None


def trap_poly(vertical, w, h, da, db):
    """Vertices of a TRAPEZOID (relative to the x, y of the record). da, db are the two signed offsets of the slanted sides."""
    if vertical:
        return [(0, max(da, 0)), (0, h + min(db, 0)), (w, h - max(db, 0)), (w, -min(da, 0))]
    return [(max(da, 0), h), (w + min(db, 0), h), (w - max(db, 0), 0), (-min(da, 0), 0)]


def path_rects(pts, hw, es, ee):
    """A path whose segments are all horizontal or vertical -> one rectangle per segment (relative to the start); None with a slanted segment. Same arithmetic as path_box."""
    full = [(0, 0)] + list(pts)
    segs = [(full[k], full[k + 1]) for k in range(len(full) - 1) if full[k] != full[k + 1]]
    if not segs or any(p[0] != q[0] and p[1] != q[1] for p, q in segs):
        return None
    out = []; last = len(segs) - 1
    for k, (p, q) in enumerate(segs):
        a = es if k == 0 else hw
        b = ee if k == last else hw
        if p[1] == q[1]:
            out.append((p[0] - a, p[1] - hw, q[0] + b, p[1] + hw) if q[0] > p[0] else (q[0] - b, p[1] - hw, p[0] + a, p[1] + hw))
        else:
            out.append((p[0] - hw, p[1] - a, p[0] + hw, q[1] + b) if q[1] > p[1] else (p[0] - hw, q[1] - b, p[0] + hw, p[1] + a))
    return out


def path_box(pts, hw, es, ee):
    """Box of a path relative to its first point. pts = the points after the first; hw = half width; es, ee = extension at the start and end.
    Returns (box, exact). Exact when every segment is horizontal or vertical; with a slanted segment the box of all points is
    widened by 3 half widths plus the extension: an outer bound (a corner sharper than 45 degrees may still reach past it)."""
    full = [(0, 0)] + list(pts)
    segs = [(full[k], full[k + 1]) for k in range(len(full) - 1) if full[k] != full[k + 1]]
    if not segs:
        return (-max(hw, es), -hw, max(hw, ee), hw), True
    if any(p[0] != q[0] and p[1] != q[1] for p, q in segs):
        m = 3 * hw + max(es, ee, 0)      # a slanted end reaches (extension + half width); a corner tip at multiples of 45 degrees about 2.6 half widths
        xs = [p[0] for p in full]; ys = [p[1] for p in full]
        return (min(xs) - m, min(ys) - m, max(xs) + m, max(ys) + m), False
    x0 = y0 = 1 << 62
    x1 = y1 = -(1 << 62)
    last = len(segs) - 1
    for k, (p, q) in enumerate(segs):
        a = es if k == 0 else hw          # an inner corner is a square joint: each segment reaches half a width further
        b = ee if k == last else hw
        if p[1] == q[1]:
            if q[0] > p[0]:
                bx = (p[0] - a, p[1] - hw, q[0] + b, p[1] + hw)
            else:
                bx = (q[0] - b, p[1] - hw, p[0] + a, p[1] + hw)
        else:
            if q[1] > p[1]:
                bx = (p[0] - hw, p[1] - a, p[0] + hw, q[1] + b)
            else:
                bx = (p[0] - hw, q[1] - b, p[0] + hw, p[1] + a)
        if bx[0] < x0: x0 = bx[0]
        if bx[1] < y0: y0 = bx[1]
        if bx[2] > x1: x1 = bx[2]
        if bx[3] > y1: y1 = bx[3]
    return (x0, y0, x1, y1), True


def scan_shapes(d, want, texts=None, odd=None):
    """Decode the whole content of one cell (inflated, known starting state) and collect the box of every shape on the layers in want.
    Returns ({(layer, datatype): array('q') with 4 numbers x0,y0,x1,y1 per box}, number of boxes that are not exact).
    Collected: rectangles, polygons, paths, trapezoids, circles. XGEOMETRY is not. With a list in texts, text records are added to it: (string or TEXTSTRING number, layer, type, x, y).
    With a list in odd, the boxes that come from polygon records, trapezoids or bent paths are noted (the box is not the real outline)."""
    out = {}
    approx = 0
    rel = False
    cur_rep = None
    gl = gd = None
    gx = gy = gw = gh = 0
    gpl = None           # box of the polygon point list
    gpoly = None         # vertices of the polygon (kept only when odd is given)
    ppts = None          # path point list
    hw = es = ee = 0
    ctype = 0
    rad = 0
    tstr = tl = tt = None; tx = ty = 0      # text string (number or the string itself), layer, type and position: each is remembered
    n = len(d)
    i = 0
    while i < n:
        rid = d[i]
        i += 1
        box = None
        info = 0
        shape_odd = False      # polygon record or bent path: the box is not its real outline
        shape_geo = None       # the real outline: vertices of one or more polygons (relative to the x, y of this record); None = only the box
        if rid == 20:
            info = d[i]; i += 1
            if info & 1: gl, i = u(d, i)
            if info & 2: gd, i = u(d, i)
            if info & 64: gw, i = u(d, i)
            if info & 128: gh = gw
            elif info & 32: gh, i = u(d, i)
            if info & 16:
                v, i = sg(d, i); gx = gx + v if rel else v
            if info & 8:
                v, i = sg(d, i); gy = gy + v if rel else v
            box = (0, 0, gw, gh)
        elif rid == 21:
            info = d[i]; i += 1
            if info & 1: gl, i = u(d, i)
            if info & 2: gd, i = u(d, i)
            if info & 32:
                if odd is None:
                    gpl, i = plist_bbox(d, i)
                else:
                    gpoly, i = plist_poly(d, i)
                    gpl = (min(q[0] for q in gpoly), min(q[1] for q in gpoly), max(q[0] for q in gpoly), max(q[1] for q in gpoly))
            if info & 16:
                v, i = sg(d, i); gx = gx + v if rel else v
            if info & 8:
                v, i = sg(d, i); gy = gy + v if rel else v
            box = gpl
            if odd is not None and gpoly is not None:
                # four vertices that are exactly the four corners of the box -> really a rectangle, the box is its outline
                shape_odd = not (len(gpoly) == 4 and set(gpoly) == {(gpl[0], gpl[1]), (gpl[2], gpl[1]), (gpl[2], gpl[3]), (gpl[0], gpl[3])})
                shape_geo = [gpoly] if shape_odd else None
            else:
                shape_odd = True
        elif rid == 22:
            info = d[i]; i += 1
            if info & 1: gl, i = u(d, i)
            if info & 2: gd, i = u(d, i)
            if info & 64: hw, i = u(d, i)
            if info & 128:
                e = d[i]; i += 1
                s = (e >> 2) & 3
                if s == 1: es = 0
                elif s == 2: es = hw
                elif s == 3: es, i = sg(d, i)
                s = e & 3
                if s == 1: ee = 0
                elif s == 2: ee = hw
                elif s == 3: ee, i = sg(d, i)
            if info & 32: ppts, i = plist_pts(d, i)
            if info & 16:
                v, i = sg(d, i); gx = gx + v if rel else v
            if info & 8:
                v, i = sg(d, i); gy = gy + v if rel else v
            if (gl, gd) in want and ppts is not None:
                box, exact = path_box(ppts, hw, es, ee)
                shape_odd = len(ppts) > 1
                if shape_odd and odd is not None:
                    rs = path_rects(ppts, hw, es, ee)        # one rectangle per segment; none with a slanted segment (only the box is left)
                    shape_geo = [[(r[0], r[1]), (r[2], r[1]), (r[2], r[3]), (r[0], r[3])] for r in rs] if rs else None
                if not exact:
                    approx += 1
        elif 23 <= rid <= 26:
            info = d[i]; i += 1
            if info & 1: gl, i = u(d, i)
            if info & 2: gd, i = u(d, i)
            if rid == 26 and info & 128: ctype, i = u(d, i)
            if info & 64: gw, i = u(d, i)
            if info & 32: gh, i = u(d, i)
            tda = tdb = 0
            if rid == 23: tda, i = sg(d, i); tdb, i = sg(d, i)
            elif rid == 24: tda, i = sg(d, i)
            elif rid == 25: tdb, i = sg(d, i)
            if info & 16:
                v, i = sg(d, i); gx = gx + v if rel else v
            if info & 8:
                v, i = sg(d, i); gy = gy + v if rel else v
            if rid == 26 and ctype >= 16 and ctype != 24:
                # these types give one side only; the other follows from the type and also becomes the remembered width / height
                if ctype in (20, 21): gw = 2 * gh
                elif ctype in (22, 23): gh = 2 * gw
                else: gh = gw
            box = (0, 0, gw, gh)
            if odd is not None:
                pg = ctrap_poly(ctype, gw, gh) if rid == 26 else trap_poly(bool(info & 128), gw, gh, tda, tdb)
                if pg and not (len(set(pg)) == 4 and set(pg) == {(0, 0), (gw, 0), (gw, gh), (0, gh)}):
                    shape_odd = True; shape_geo = [pg]        # trapezoid, triangle: the box is not the outline
        elif rid == 27:
            info = d[i]; i += 1
            if info & 1: gl, i = u(d, i)
            if info & 2: gd, i = u(d, i)
            if info & 32: rad, i = u(d, i)
            if info & 16:
                v, i = sg(d, i); gx = gx + v if rel else v
            if info & 8:
                v, i = sg(d, i); gy = gy + v if rel else v
            box = (-rad, -rad, rad, rad) if rad else None      # a circle of radius 0 has no area: left out
        elif rid == 17 or rid == 18:
            info = d[i]; i += 1
            if info & 128:
                if info & 64: _, i = u(d, i)
                else: _, i = st(d, i)
            if rid == 18:
                if info & 4: _, i = real(d, i)
                if info & 2: _, i = real(d, i)
            if info & 32: _, i = sg(d, i)
            if info & 16: _, i = sg(d, i)
            if info & 8:
                spec, i = rep(d, i)
                if spec is not None:
                    cur_rep = spec
            continue
        elif rid == 28 or rid == 29:
            _, _, i = prop(d, i, rid)
            continue
        elif rid == 19:
            info = d[i]; i += 1
            if info & 64:
                if info & 32: tstr, i = u(d, i)
                else:
                    tstr, i = st(d, i)
                    tstr = tstr.decode('latin1')
            if info & 1: tl, i = u(d, i)
            if info & 2: tt, i = u(d, i)
            if info & 16:
                v, i = sg(d, i); tx = tx + v if rel else v
            if info & 8:
                v, i = sg(d, i); ty = ty + v if rel else v
            spec = None
            if info & 4:
                spec, i = rep(d, i)
                if spec is None:
                    spec = cur_rep
                else:
                    cur_rep = spec
            if texts is not None:
                if spec is None:
                    texts.append((tstr, tl, tt, tx, ty))
                else:
                    ex, ey = rep_xy(spec, tx, ty)
                    texts.extend((tstr, tl, tt, ex[k], ey[k]) for k in range(len(ex)))
            continue
        elif rid == 33:
            info = d[i]; i += 1
            _, i = u(d, i)
            if info & 1: gl, i = u(d, i)
            if info & 2: gd, i = u(d, i)
            _, i = st(d, i)
            if info & 16:
                v, i = sg(d, i); gx = gx + v if rel else v
            if info & 8:
                v, i = sg(d, i); gy = gy + v if rel else v
            if info & 4:
                spec, i = rep(d, i)
                if spec is not None:
                    cur_rep = spec
            continue
        elif rid == 15:
            rel = False
            continue
        elif rid == 16:
            rel = True
            continue
        elif rid == 0:
            continue
        elif rid == 32:
            _, i = u(d, i); _, i = st(d, i)
            continue
        else:
            raise ValueError('record %d at %d inside cell content' % (rid, i - 1))
        # everything reaching this point is a shape: the repetition is state shared by all records, so it is read whether or not the layer is wanted
        spec = None
        if info & 4:
            spec, i = rep(d, i)
            if spec is None:
                spec = cur_rep
            else:
                cur_rep = spec
        if box is None or (gl, gd) not in want:
            continue
        arr = out.get((gl, gd))
        if arr is None:
            arr = out[(gl, gd)] = array('q')
        if odd is not None and shape_odd:
            # one entry per element: (layer, datatype, index of the box on this layer, real outline = [[vertices...]...] in cell coordinates, or None)
            ox, oy = ([gx], [gy]) if spec is None else rep_xy(spec, gx, gy)
            for q in range(len(ox)):
                odd.append((gl, gd, len(arr) // 4 + q, None if shape_geo is None else [[(vx + ox[q], vy + oy[q]) for vx, vy in pg] for pg in shape_geo]))
        if spec is None:
            arr.extend((gx + box[0], gy + box[1], gx + box[2], gy + box[3]))
        else:
            ex, ey = rep_xy(spec, gx, gy)
            a, b, c, e2 = box
            for k in range(len(ex)):
                x = ex[k]; y = ey[k]
                arr.extend((x + a, y + b, x + c, y + e2))
    return out, approx


def shape_tiles(arr):
    """All boxes of one cell and layer -> (tile size T, origin ox, oy, extent). A box larger than T gets no tile (tile stays NULL)."""
    n = len(arr) // 4
    dims = sorted(max(arr[4 * k + 2] - arr[4 * k], arr[4 * k + 3] - arr[4 * k + 1]) for k in range(n))
    T = max(1, dims[min(n - 1, (n * 99) // 100)])
    ext = (min(arr[0::4]), min(arr[1::4]), max(arr[2::4]), max(arr[3::4]))
    T = max(T, (max(ext[2] - ext[0], ext[3] - ext[1]) >> 22) + 1)     # the tile number must fit in 24 bits
    return T, ext[0], ext[1], ext


def job_shapes(args):
    """One pack of cells: decode the shape boxes of the wanted layers into its own file and index it."""
    part_path, lst, want = args
    if os.path.exists(part_path):
        os.remove(part_path)
    c = sqlite3.connect(part_path)
    c.executescript('pragma journal_mode=off; pragma synchronous=off; pragma page_size=65536; pragma cache_size=-200000;'
                    'create table shape(id integer primary key, cell int, layer int, dtype int, x0 int, y0 int, x1 int, y1 int, tile int);'
                    'create table odd(cell int, layer int, dtype int, x0 int, y0 int, x1 int, y1 int, geo text);')      # shapes whose box is not their outline (polygons, bent paths, trapezoids); geo = the real outline: vertices of one or more polygons (JSON, cell coordinates), empty = only known that the box is not exact
    res = []
    approx = 0
    for cellid, segs in lst:
        odd = []
        got, ap = scan_shapes(b''.join(load(s) for s in segs), want, None, odd)
        approx += ap
        oddq = set((l, dt, q) for l, dt, q, geo in odd)
        plain = {}       # on layers with such shapes: the boxes of the plain rectangles. A shape with a plain rectangle on exactly the same box is not recorded (together they are that box)
        for l, dt in set(k[:2] for k in oddq):
            arr = got[(l, dt)]
            plain[(l, dt)] = set(tuple(arr[4 * k:4 * k + 4]) for k in range(len(arr) // 4) if (l, dt, k) not in oddq)
        merged = collections.OrderedDict()      # several such shapes with the same box become one entry
        for l, dt, q, geo in odd:
            arr = got[(l, dt)]
            bx = tuple(arr[4 * q:4 * q + 4])
            if bx in plain[(l, dt)]:
                continue
            key = (l, dt) + bx
            if key in merged and (merged[key] is None or geo is None):
                merged[key] = None
            else:
                merged[key] = merged.get(key, []) + [[list(v) for v in pg] for pg in geo] if geo is not None else None
        for key, geo in merged.items():
            c.execute('insert into odd values(?,?,?,?,?,?,?,?)', (cellid,) + key + (None if geo is None else json.dumps(geo, separators=(',', ':')),))
        for (l, dt), arr in sorted(got.items()):
            T, ox, oy, ext = shape_tiles(arr)
            n = len(arr) // 4
            c.executemany('insert into shape(cell,layer,dtype,x0,y0,x1,y1,tile) values(?,?,?,?,?,?,?,?)', (
                (cellid, l, dt, arr[4 * k], arr[4 * k + 1], arr[4 * k + 2], arr[4 * k + 3],
                 None if max(arr[4 * k + 2] - arr[4 * k], arr[4 * k + 3] - arr[4 * k + 1]) > T
                 else ((arr[4 * k] - ox) // T) * 16777216 + (arr[4 * k + 1] - oy) // T) for k in range(n)))
            res.append((cellid, l, dt, n) + ext + (T, ox, oy))
    c.execute('create index shape_ct on shape(cell, layer, dtype, tile)')
    c.commit(); c.close()
    return res, approx


def tr_mul(p, c):
    """Two placements combined into one: c first (child in parent), then p (parent in grandparent). A placement is (x, y, orientation)."""
    px, py, po = p
    cx, cy, co = c
    x0, y0, _, _ = box_fwd((cx, cy, cx, cy), px, py, po)
    if po & 4:
        return (x0, y0, ((po - co) & 3) | ((co ^ 4) & 4))
    return (x0, y0, ((po + co) & 3) | (co & 4))


def build_shapes(path, out, layers, cells, segs, size, jobs=None, ui=None, say=None):
    """A second pass: store the shape boxes of every layer in layers in out.shapes/s_NNN.db; the summary tables (shapecell, shapeext, shapeparts) go into out.
    Cell ids are the same as in the main tables (position in cells + 1)."""
    t0 = time.time()
    want = frozenset(layers)
    d = shapes_dir(out)
    shutil.rmtree(d, ignore_errors=True)
    os.makedirs(d)
    cid = {k: n for n, (k, _) in enumerate(cells, 1)}
    items = [(size[k], cid[k], segs[k]) for k, _ in cells if segs[k]]
    n, _ = pick_jobs([it[0] for it in items], jobs)
    bins = split_parts(items, n)
    files = ['s_%03d.db' % b for b in range(len(bins))]
    res = []
    approx = 0
    if bins:
        with Pool(min(n, len(bins)), _init, (path, None, frozenset(), None)) as p:
            pend = [p.apply_async(job_shapes, ((os.path.join(d, files[b]), [it[1:] for it in bn[1]], want),)) for b, bn in enumerate(bins)]
            if ui:
                ui.wait(pend, [bn[0] for bn in bins], 1, 2, 'shapes', pool=p)
                ui.done()
            for b, r in enumerate(pend):
                rows, ap = r.get()
                approx += ap
                res += [row + (b,) for row in rows]
    t1 = time.time()
    if ui:
        ui.start(2, 2, 'extents', 0)
    db = sqlite3.connect(out)
    meta = dict(db.execute('select key, value from meta'))
    cellbox = {r[0]: r[1:] for r in db.execute('select id, x0, y0, x1, y1 from cell')}
    db.close()
    # which (child cell, orientation) each cell places and the range of the origins: used to work out, bottom-up, how far the shapes of a layer reach in and below each cell
    kids = collections.defaultdict(dict)
    sql = 'select parent, child, ori, min(x), min(y), max(x), max(y) from place group by parent, child, ori'
    if meta.get('layout') == 'parts':
        db = sqlite3.connect(out)
        pfiles = [r[0] for r in db.execute('select file from parts order by id')]
        db.close()
        srcs = [os.path.join(parts_dir(out), f) for f in pfiles]
    else:
        srcs = [out]
    for src in srcs:
        c = sqlite3.connect(src)
        for parent, child, ori, ax, ay, bx, by in c.execute(sql):
            g = kids[parent]
            o = g.get((child, ori))
            g[(child, ori)] = (ax, ay, bx, by) if o is None else (min(o[0], ax), min(o[1], ay), max(o[2], bx), max(o[3], by))
        c.close()
    own = collections.defaultdict(dict)
    for row in res:
        own[(row[1], row[2])][row[0]] = row[4:8]
    extrows = []
    for (l, dt), mine in own.items():
        sub = {}
        marg = {}
        # bottom-up without recursion, so a deep hierarchy cannot hit the Python recursion limit
        for start in list(kids) + list(mine):
            if start in sub:
                continue
            stack = [(start, iter(kids.get(start, ())))]
            sub[start] = None          # placeholder; also stops a cycle (which should not exist)
            while stack:
                cell, it = stack[-1]
                nxt = None
                for child, _ in it:
                    if child is not None and child not in sub:      # child None = a cell not defined in this file: no shapes to add
                        nxt = child
                        break
                if nxt is not None:
                    sub[nxt] = None
                    stack.append((nxt, iter(kids.get(nxt, ()))))
                    continue
                stack.pop()
                e = mine.get(cell)
                m = 0
                for (child, ori), (ax, ay, bx, by) in kids.get(cell, {}).items():
                    s = sub.get(child)
                    if s is None:
                        continue
                    a = box_fwd(s, ax, ay, ori)
                    b = box_fwd(s, bx, by, ori)
                    q = (min(a[0], b[0]), min(a[1], b[1]), max(a[2], b[2]), max(a[3], b[3]))
                    e = q if e is None else (min(e[0], q[0]), min(e[1], q[1]), max(e[2], q[2]), max(e[3], q[3]))
                    cb = cellbox.get(child, (0, 0, 0, 0))
                    m = max(m, cb[0] - s[0], cb[1] - s[1], s[2] - cb[2], s[3] - cb[3])
                sub[cell] = e
                marg[cell] = m
        extrows += [(cell, l, dt) + e + (marg.get(cell, 0),) for cell, e in sub.items() if e is not None]
    db = sqlite3.connect(out)
    db.executescript('''
        drop table if exists shapecell; drop table if exists shapeext; drop table if exists shapeparts;
        create table shapecell(cell int, layer int, dtype int, n int, x0 int, y0 int, x1 int, y1 int, tile int, ox int, oy int, part int,
                               primary key(cell, layer, dtype)) without rowid;
        create table shapeext(cell int, layer int, dtype int, x0 int, y0 int, x1 int, y1 int, margin int,
                              primary key(cell, layer, dtype)) without rowid;
        create table shapeparts(id integer primary key, file text);''')
    db.executemany('insert into shapecell values(?,?,?,?,?,?,?,?,?,?,?,?)', res)
    db.executemany('insert into shapeext values(?,?,?,?,?,?,?,?)', extrows)
    db.executemany('insert into shapeparts values(?,?)', list(enumerate(files)))
    total = sum(r[3] for r in res)
    for key, v in (('shapes', ','.join('%d/%d' % ld for ld in layers)), ('shapes_count', total), ('shapes_approx', approx)):
        db.execute('insert or replace into meta values(?,?)', (key, v))
    db.commit(); db.close()
    t2 = time.time()
    per = collections.Counter()
    for r in res:
        per[(r[1], r[2])] += r[3]
    info = {'count': total, 'approx': approx, 'layers': {'%d/%d' % ld: per.get(ld, 0) for ld in layers}, 'files': len(files),
            'sec': {'decode': t1 - t0, 'extents': t2 - t1}}
    if ui:
        ui.done()
        rows = [('layer %d/%d' % ld, '%s shapes' % _n(per.get(ld, 0))) for ld in layers]
        rows += [('output', '%s/  (%d files)' % (d, len(files))), ('time', 'decode %.1fs, extents %.1fs' % (t1 - t0, t2 - t1))]
        if approx:
            rows.append(('note', '%s paths have a slanted segment: their box is the outer bound, not exact' % _n(approx)))
        ui.box('shapes stored (one box per shape)', rows)
    elif say:
        say('shapes %d on %s; decode %.1fs, extents %.1fs%s' % (total, ','.join('%d/%d' % ld for ld in layers), t1 - t0, t2 - t1,
                                                              '; %d slanted paths use an outer bound' % approx if approx else ''))
    return info


def shape_layers(dbpath):
    db = sqlite3.connect(dbpath)
    r = db.execute("select value from meta where key='shapes'").fetchone()
    db.close()
    if not r:
        raise ValueError('%s has no shapes: build it with --shapes LAYER/DATATYPE' % dbpath)
    return parse_layers(r[0])


def hshapes(dbpath, x0, y0, x1, y1, layer, um=False, local=False, keep=None):
    """Every shape of one layer that touches the rectangle (x0,y0)-(x1,y1). Yields (box in top coordinates, name of the cell holding the shape, instance path of that cell).
    Shapes of the top cell itself have an empty path. With local=True two more items follow: the box of the shape in its own cell, and the placement (x, y, orientation) of that cell in the top (None for the top itself).
    With a dict in keep, opened files and loaded tables stay in it for the next call (no reopening when many queries follow); call hshapes_close(keep) when done."""
    l, dt = layer
    st = keep.get((dbpath, l, dt)) if keep is not None else None
    if st is None:
        db, meta, cellrow = _hopen(dbpath)
        if (l, dt) not in shape_layers(dbpath):
            db.close()
            raise ValueError('layer %d/%d was not stored; this file has %s' % (l, dt, meta.get('shapes')))
        scell = {r[0]: r[1:] for r in db.execute('select cell, tile, ox, oy, part from shapecell where layer=? and dtype=?', (l, dt))}
        sext = {r[0]: r[1:] for r in db.execute('select cell, x0, y0, x1, y1, margin from shapeext where layer=? and dtype=?', (l, dt))}
        sfiles = dict(db.execute('select id, file from shapeparts'))
        fetch, close = _place_fetch(dbpath, db, meta)
        st = (meta, cellrow, scell, sext, sfiles, fetch, close, {})
        if keep is not None:
            keep[(dbpath, l, dt)] = st
    meta, cellrow, scell, sext, sfiles, fetch, close, sconn = st
    if um:
        g = meta['grid_per_um']
        x0, y0, x1, y1 = round(x0 * g), round(y0 * g), round(x1 * g), round(y1 * g)
    x0, x1 = min(x0, x1), max(x0, x1)
    y0, y1 = min(y0, y1), max(y0, y1)
    q = 'select child, x, y, ori, name from place where parent=:p %s and x0<=:X1 and x1>=:X0 and y0<=:Y1 and y1>=:Y0'
    qs = 'select x0, y0, x1, y1 from shape where cell=:c and layer=:l and dtype=:d %s and x0<=:X1 and x1>=:X0 and y0<=:Y1 and y1>=:Y0'

    def tiles_of(r, T, ox, oy):
        ta, tb = (r[0] - ox) // T - 1, (r[2] - ox) // T
        tc, td = (r[1] - oy) // T - 1, (r[3] - oy) // T
        if (tb - ta + 1) * (td - tc + 1) > 64:
            return None
        return ','.join(str(a * 16777216 + b) for a in range(ta, tb + 1) for b in range(tc, td + 1))

    def rec(cell, r, tr, names, depth):
        sc = scell.get(cell)
        if sc is not None:
            T, ox, oy, part = sc
            c = sconn.get(part)
            if c is None:
                c = sconn[part] = sqlite3.connect(os.path.join(shapes_dir(dbpath), sfiles[part]))
            prm = {'c': cell, 'l': l, 'd': dt, 'X0': r[0], 'Y0': r[1], 'X1': r[2], 'Y1': r[3]}
            tl = tiles_of(r, T, ox, oy)
            sql = qs % '' if tl is None else qs % ('and tile in (%s)' % tl) + ' union all ' + qs % 'and tile is null'
            cname = cellrow[cell][0]
            path = '/'.join(names)
            for bx in c.execute(sql, prm):
                if local:      # two more items: the box of the shape in its own cell, and the placement of this cell in the top (None = the top itself)
                    yield (bx if tr is None else box_fwd(bx, tr[0], tr[1], tr[2])), cname, path, bx, tr
                else:
                    yield (bx if tr is None else box_fwd(bx, tr[0], tr[1], tr[2])), cname, path
        se = sext.get(cell)
        if se is None or not cellrow[cell][1] or depth >= 64:
            return
        m = se[4]
        _, _, T, ox, oy = cellrow[cell]
        w = (r[0] - m, r[1] - m, r[2] + m, r[3] + m)       # shapes of a child may reach outside its own box, so look this much further out
        prm = {'p': cell, 'X0': w[0], 'Y0': w[1], 'X1': w[2], 'Y1': w[3]}
        tl = tiles_of(w, T, ox, oy)
        rows = fetch(cell, q % '' if tl is None else q % ('and tile in (%s)' % tl) + ' union all ' + q % 'and tile is null', prm)
        for child, cx, cy, ori, name in rows:
            s = sext.get(child)
            if s is None:
                continue
            ax, ay = pt_inv(r[0], r[1], cx, cy, ori)
            bx, by = pt_inv(r[2], r[3], cx, cy, ori)
            cr = (min(ax, bx), min(ay, by), max(ax, bx), max(ay, by))
            if cr[0] > s[2] or cr[2] < s[0] or cr[1] > s[3] or cr[3] < s[1]:
                continue
            cname = cellrow[child][0] if child in cellrow else '?'
            ctr = (cx, cy, ori) if tr is None else tr_mul(tr, (cx, cy, ori))
            yield from rec(child, cr, ctr, names + [name if name else '<%s>' % cname], depth + 1)

    try:
        yield from rec(meta['top_id'], (x0, y0, x1, y1), None, [], 0)
    finally:
        if keep is None:
            for c in sconn.values():
                c.close()
            close()


def hshapes_close(keep):
    for st in keep.values():
        for c in st[7].values():
            c.close()
        st[6]()
    keep.clear()


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    sub = ap.add_subparsers(dest='cmd')
    sub.required = True      # required= as a keyword needs Python 3.7
    p = sub.add_parser('plan'); p.add_argument('oas'); p.add_argument('--jobs', type=int); p.add_argument('--plain', action='store_true')
    p = sub.add_parser('build'); p.add_argument('oas'); p.add_argument('db')
    p.add_argument('--boundary', default='108/0'); p.add_argument('--top'); p.add_argument('--jobs', type=int); p.add_argument('--tmp')
    p.add_argument('--hier', action='store_true', help='keep the hierarchy (now the default; accepted for compatibility)')
    p.add_argument('--top-only', action='store_true', help='only the direct placements of the top cell, one row per instance; an error if the file has deeper levels')
    p.add_argument('--plain', action='store_true', help='no progress lines or boxes, only a few plain text lines')
    p.add_argument('--merge', action='store_true', help='merge into a single database file (default: every process writes its own part file under DB.parts/)')
    p.add_argument('--shapes', help='also store one box per shape on these layers, e.g. 68/20,69/20 (kept in DB.shapes/)')
    p = sub.add_parser('shapes', help='shapes of one layer that touch a rectangle (needs build --shapes)'); p.add_argument('db')
    for nm in ('x0', 'y0', 'x1', 'y1'):
        p.add_argument(nm, type=float)
    p.add_argument('--layer', help='LAYER/DATATYPE; may be left out when only one layer was stored')
    p.add_argument('--um', action='store_true'); p.add_argument('--count', action='store_true', help='print a count per cell instead of one line per shape')
    p.add_argument('--limit', type=int, default=0)
    p = sub.add_parser('region', help='everything that touches a rectangle'); p.add_argument('db')
    for nm in ('x0', 'y0', 'x1', 'y1'):
        p.add_argument(nm, type=float)
    p.add_argument('--um', action='store_true'); p.add_argument('--leaf', action='store_true', help='lowest-level instances only')
    p.add_argument('--count', action='store_true', help='print a count per cell instead of one line per hit'); p.add_argument('--limit', type=int, default=0)
    p = sub.add_parser('flat', help='every lowest-level instance with its box in top coordinates'); p.add_argument('db')
    p.add_argument('--count', action='store_true', help='print a count per cell instead of one line per instance'); p.add_argument('--limit', type=int, default=0)
    p = sub.add_parser('at'); p.add_argument('db'); p.add_argument('x', type=float); p.add_argument('y', type=float)
    p.add_argument('--um', action='store_true'); p.add_argument('--plain', action='store_true', help='one hit per line, tab separated (for programs)')
    a = ap.parse_args(argv)
    if a.cmd == 'plan':
        pui = None if a.plain else UI()
        t = time.time()
        if pui:
            pui.start(1, 1, 'scan', 0, '', os.path.getsize(a.oas) / 1e6, 'MB')
        unit, items, cells, segs, size = plan(a.oas, progress=(lambda i: pui.update(0, i / 1e6)) if pui else None)
        if pui:
            pui.done()
        t_scan = time.time() - t
        top_k = max(size, key=size.get)
        ts = segs[top_k]
        w = [s[5] for s in ts]
        n, why = pick_jobs(w + [size[k] for k, _ in cells if k != top_k], a.jobs)
        if a.plain:
            print('cells %d; largest cell: %d pieces (%d compressed), %.1f MB uncompressed, largest piece %.1f MB' % (
                len(cells), len(ts), sum(1 for s in ts if s[2] == 'cb'), sum(w) / 1e6, max(w) / 1e6 if w else 0))
            print('procs: ' + why)
            return 0
        ui = pui
        allw = w + [size[k] for k, _ in cells if k != top_k]
        tot = sum(allw) / 1e6; mx = max(allw) / 1e6 if allw else 0
        ncb = sum(1 for s in ts if s[2] == 'cb')
        ui.box('plan (cell contents are not decoded)', [
            ('file', a.oas), ('size', _fsize(os.path.getsize(a.oas))),
            ('cells', _n(len(cells))), ('total work', '%.1f MB uncompressed' % tot),
            ('largest cell', '%.1f MB in %d piece(s), %d compressed' % (sum(w) / 1e6, len(ts), ncb)),
            ('largest piece', '%.1f MB  (one core must decode this alone)' % mx),
            ('processes', '%d  = %s' % (n, why)),
            ('scan', '%.1fs on one core%s' % (t_scan, '  (cell positions read from the offset table: no walk)' if _G.get('offsets') else '' if any(sg[2] == 'cb' for k, _ in cells for sg in segs[k]) else '  (no compressed blocks: every record is walked)'))])
        share = mx / tot if tot else 0
        ui.out(' largest piece vs all work: [%s] %d%%' % (ui.bar(share, 40), round(share * 100)))
        if not _G.get('offsets') and not any(sg[2] == 'cb' for k, _ in cells for sg in segs[k]) and t_scan > 2:
            ui.out(' verdict: LIMITED. No compressed blocks: the scan above (%.1fs, one core) cannot be split,' % t_scan)
            ui.out('          and each cell is one piece. Cells still decode in parallel (%d processes).' % n)
        elif len(ts) <= 1 and share > 0.2:
            ui.out(' verdict: LIMITED. The largest cell is a single piece, so more cores will not shorten it.')
        elif n >= cpu_count():
            ui.out(' verdict: GOOD. Work splits into more pieces than this machine has cores.')
        else:
            ui.out(' verdict: OK up to %d processes; beyond that the largest piece is the floor.' % n)
    elif a.cmd == 'build':
        l, _, dt = a.boundary.replace('.', '/', 1).partition('/')
        digits = lambda v: bool(v) and all(ch in '0123456789' for ch in v)      # str.isascii needs Python 3.7
        if not digits(l) or (dt and not digits(dt)):
            ap.error('--boundary must look like 108/0 (layer/datatype, digits only); got %r' % a.boundary)
        if a.top_only and a.hier:
            ap.error('--top-only and --hier cannot be used together')
        if a.top_only and a.shapes:
            ap.error('--shapes needs the hierarchy: it cannot be used with --top-only')
        try:
            shp = parse_layers(a.shapes) if a.shapes else None
        except ValueError as e:
            ap.error('--shapes: %s' % e)
        if a.top_only:
            build(a.oas, a.db, (int(l), int(dt or 0)), a.top, a.jobs, a.tmp, ui=None if a.plain else UI(), parts=not a.merge, strict=True)
        else:
            hbuild(a.oas, a.db, (int(l), int(dt or 0)), a.top, a.jobs, a.tmp, ui=None if a.plain else UI(), parts=not a.merge, shapes=shp)
    elif a.cmd == 'shapes':
        if not os.path.isfile(a.db):
            raise OSError('database not found: %s (run build first)' % a.db)
        have = shape_layers(a.db)
        if a.layer:
            lay = parse_layers(a.layer)
        elif len(have) == 1:
            lay = have
        else:
            raise ValueError('several layers are stored (%s): pick one with --layer' % ','.join('%d/%d' % ld for ld in have))
        box = (a.x0, a.y0, a.x1, a.y1) if a.um else (int(a.x0), int(a.y0), int(a.x1), int(a.y1))
        counts = collections.Counter()
        n = 0
        w = sys.stdout.write
        for ld in lay:
            for bx, cname, path in hshapes(a.db, box[0], box[1], box[2], box[3], ld, a.um):
                if a.limit and n >= a.limit:
                    break
                n += 1
                if a.count:
                    counts[cname] += 1
                else:
                    w('%d/%d\t%d\t%d\t%d\t%d\t%s\t%s\n' % (ld[0], ld[1], bx[0], bx[1], bx[2], bx[3], cname, path))
        if a.count:
            for name, v in sorted(counts.items(), key=lambda kv: (-kv[1], str(kv[0]))):
                w('%d\t%s\n' % (v, name))
            w('%d\t(total)\n' % n)
    elif a.cmd in ('region', 'flat'):
        if not os.path.isfile(a.db):
            raise OSError('database not found: %s (run build first)' % a.db)
        c = sqlite3.connect(a.db)
        hier = c.execute("select value from meta where key='mode'").fetchone()
        c.close()
        ishier = bool(hier and hier[0] == 'hier')
        if a.cmd == 'flat':
            box = top_box(a.db) if ishier else (-(1 << 62), -(1 << 62), 1 << 62, 1 << 62)
            um = False; leaf = True
        else:
            um = a.um; leaf = a.leaf
            box = (a.x0, a.y0, a.x1, a.y1) if um else (int(a.x0), int(a.y0), int(a.x1), int(a.y1))
        it = hregion(a.db, box[0], box[1], box[2], box[3], um, leaf) if ishier else region_top(a.db, box[0], box[1], box[2], box[3], um)
        counts = collections.Counter()
        n = 0
        w = sys.stdout.write
        for h in it:
            if a.limit and n >= a.limit:
                break
            n += 1
            if a.count:
                counts[h['cell'] if ishier else h[1]] += 1
            elif ishier:
                w('\t'.join([h['path'], h['cells'], 'leaf' if h['leaf'] else 'not-leaf'] + [str(v) for v in h['box']]) + '\n')
            else:
                w('\t'.join(str(v) for v in h) + '\n')
        if a.count:
            for name, v in sorted(counts.items(), key=lambda kv: (-kv[1], str(kv[0]))):
                w('%d\t%s\n' % (v, name))
            w('%d\t(total)\n' % n)
    else:
        if not os.path.isfile(a.db):
            raise OSError('database not found: %s (run build first)' % a.db)
        x, y = (a.x, a.y) if a.um else (int(a.x), int(a.y))
        c = sqlite3.connect(a.db)
        hier = c.execute("select value from meta where key='mode'").fetchone()
        g = float(c.execute("select value from meta where key='grid_per_um'").fetchone()[0])
        c.close()
        ishier = bool(hier and hier[0] == 'hier')
        t = time.time()
        res = hat(a.db, x, y, a.um) if ishier else at(a.db, x, y, a.um)
        el = time.time() - t
        if a.plain:
            for h in res:
                print('\t'.join([h['path'], h['cells'], 'leaf' if h['leaf'] else 'not-leaf'] + [str(v) for v in h['box']]) if ishier else '\t'.join(str(v) for v in h))
            return 0
        ui = UI()
        px, py = (x * g, y * g) if a.um else (x, y)
        um = lambda v: '%.3f' % (v / g)
        if ishier:
            res = sorted(res, key=lambda h: (not h['leaf'], (h['box'][2] - h['box'][0]) * (h['box'][3] - h['box'][1])))
            nleaf = sum(1 for h in res if h['leaf'])
            ui.box('point query', [('point', '(%d, %d) grid = (%s, %s) um' % (px, py, um(px), um(py))),
                                   ('hits', '%d  (%d leaf, %d enclosing only)   %.1f ms' % (len(res), nleaf, len(res) - nleaf, el * 1000))])
            for i, h in enumerate(res, 1):
                b = h['box']
                ui.out()
                ui.out(' %d. %s  %s' % (i, 'LEAF     ' if h['leaf'] else 'enclosing', h['cell']))
                ui.out('    box   (%s, %s) - (%s, %s) um   size %s x %s um' % (um(b[0]), um(b[1]), um(b[2]), um(b[3]), um(b[2] - b[0]), um(b[3] - b[1])))
                parts = h['names']; cs = h['cells'].split('/')
                for d, nm in enumerate(parts):
                    ui.out('    %s`- %s  [%s]' % ('  ' * d, nm, cs[d] if d < len(cs) else '?'))
            if not res:
                ui.out(' nothing covers this point')
        else:
            ui.box('point query', [('point', '(%d, %d) grid = (%s, %s) um' % (px, py, um(px), um(py))), ('hits', '%d   %.1f ms' % (len(res), el * 1000))])
            for i, r in enumerate(res, 1):
                ui.out(' %d. %-24s %s' % (i, r[1], r[0] or '(no instance name)'))
                ui.out('    box   (%s, %s) - (%s, %s) um   ori %s' % (um(r[2]), um(r[3]), um(r[4]), um(r[5]), r[6]))
            if not res:
                ui.out(' nothing covers this point')
    return 0


def cli():
    """Command-line entry: common errors (file not found, not a layout file, bad argument) print one line, no traceback."""
    try:
        return main()
    except (ValueError, OSError, sqlite3.Error) as e:
        if os.environ.get('TABLE_TRACE'):
            raise
        sys.stdout.write('\n')
        print('error: %s' % e, file=sys.stderr)
        print('       (set TABLE_TRACE=1 to see the full traceback)', file=sys.stderr)
        return 2
    except KeyboardInterrupt:
        sys.stdout.write('\n')
        print('stopped by user', file=sys.stderr)
        return 130


if __name__ == '__main__':
    sys.exit(cli())
