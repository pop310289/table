#!/bin/sh
# table.sh - one file that carries table.py, table.c, check.py, check.c, verify.py, flow.py, view.py and SKILL.md.
#            verify.py gives a PASS / FAIL verdict with the first four; flow.py runs its checks as gates in a fixed order;
#            view.py makes a static page that shows where the cells are; SKILL.md says how and when to use them.
#
#   sh table.sh [DIR]             write the files into DIR (default: ./table-tools), check them, compile "table" and "check"
#   sh table.sh --no-build [DIR]  only write and check the files
#   sh table.sh --list            names, sizes and checksums of the files inside
#   sh table.sh --help
#
# Needs: sh. For the compiled programs: a C compiler (cc, gcc or clang); zlib and SQLite development files are used when present.
# Without a compiler the two Python programs still work (python3, standard library only).
# Running it again overwrites these files and the two programs in DIR and touches nothing else.
set -eu
BUILD=1; DIR=
for a in "$@"; do
  case "$a" in
    --no-build) BUILD=0 ;;
    --list) LIST=1 ;;
    --help|-h) sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "table.sh: unknown option $a" >&2; exit 2 ;;
    *) if [ -n "$DIR" ]; then echo "table.sh: give one folder" >&2; exit 2; fi; DIR=$a ;;
  esac
done
sum_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
  elif command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | cut -d' ' -f1
  elif command -v python3 >/dev/null 2>&1; then python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"
  else echo none; fi
}
write_all() {
cat > "$1/table.py" <<'__TABLE_SH_END_OF_TABLE_PY__'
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
__TABLE_SH_END_OF_TABLE_PY__
cat > "$1/table.c" <<'__TABLE_SH_END_OF_TABLE_C__'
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
__TABLE_SH_END_OF_TABLE_C__
cat > "$1/check.py" <<'__TABLE_SH_END_OF_CHECK_PY__'
#!/usr/bin/env python3
"""Open / short screening on a layout: metal shapes that touch are grouped, and the groups are matched with text labels.
Standard library only; table.py must sit next to this file.

    python3 check.py layers LAYOUT
    python3 check.py check  LAYOUT --metal M1=68/20 --metal M2=69/20 --via VIA1=68/44:M1:M2 --label 68/5=M1 --label 69/5=M2
                            [--exact] [--drop-odd] [--label-depth N] [--net NAME]... [--list] [--brief] [--why NAME_A NAME_B]
                            [--labels FILE [--labels-scale N]]    more labels from a text file: METAL x y NAME per line, tab separated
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


def check(path, metals, vias, labels, pairs=_pairs, label_depth=None, drop_odd=False, edges=None, exact=False, extra_labels=None):
    """metals = {name: (layer, datatype)}; vias = {name: ((layer, datatype), lower metal name, upper metal name)}; labels = {(layer, texttype): metal name}.
    Returns {'groups', 'shorts', 'opens', 'floating', 'counts', 'approx', ...}."""
    t0 = time.time()
    lay = dict(metals); lay.update({v: d[0] for v, d in vias.items()})
    byld = {ld: n for n, ld in lay.items()}
    top, cells, approx = read_cells(path, frozenset(byld))
    t1 = time.time()
    shapes, texts = flatten(top, cells, set(byld), set(labels), label_depth, drop_odd, exact)
    if extra_labels:       # labels given separately: (name, metal name, x, y) in top coordinates
        labels = dict(labels)
        for nm, m, x, y in extra_labels:
            labels[('@', m)] = m; texts.append((nm, ('@', m), x, y, ''))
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
    p.add_argument('--labels', help='more labels from a text file, one per line: METAL x y NAME (tab separated, top coordinates)')
    p.add_argument('--labels-scale', type=int, default=1, help='multiply x and y of --labels by this')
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
    extra = []
    if a.labels:
        if a.labels_scale < 1:
            ap.error('--labels-scale must be a positive whole number')
        with open(a.labels) as f:
            for n, ln in enumerate(f, 1):
                ln = ln.rstrip('\r\n')
                if not ln or ln.startswith('#'):
                    continue
                cols = ln.split('\t', 3)
                if len(cols) != 4 or not cols[3]:
                    ap.error('%s line %d: expected METAL, x, y, NAME separated by tabs' % (a.labels, n))
                if cols[0] not in metals:
                    ap.error("%s line %d: metal '%s' was not given with --metal" % (a.labels, n, cols[0]))
                try:
                    extra.append((cols[3], cols[0], int(cols[1]) * a.labels_scale, int(cols[2]) * a.labels_scale))
                except ValueError:
                    ap.error('%s line %d: x and y must be whole numbers' % (a.labels, n))
    r = check(a.oas, metals, vias, labels, label_depth=a.label_depth, drop_odd=a.drop_odd, exact=a.exact, extra_labels=extra)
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
__TABLE_SH_END_OF_CHECK_PY__
cat > "$1/check.c" <<'__TABLE_SH_END_OF_CHECK_C__'
/* check.c : open / short screening on a layout, in C. Same rules, options and output as "check.py check".
 *
 *   cc -O2 -o netcheck check.c -lz -lpthread            (table.c must sit next to this file)
 *   cc -O2 -DNO_ZLIB -o netcheck check.c -lpthread      (no external library)
 *
 *   netcheck LAYOUT --metal M1=68/20 --metal M2=69/20 --via VIA1=68/44:M1:M2 --label 68/5=M1 --label 69/5=M2
 *            [--exact] [--drop-odd] [--label-depth N] [--net NAME]... [--brief] [--top NAME] [--jobs N]
 *            [--labels FILE [--labels-scale N]]     more labels from a text file, one per line: METAL x y NAME (tab separated, top coordinates;
 *                                                    x and y are multiplied by N). Lets a routing description serve as the reference.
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
    const char *in = NULL, *top = NULL, *labfile = NULL; long labscale = 1; int jobs = 0, brief = 0; const char *nets[256]; int nnets = 0;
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
        else if (!strcmp(a, "--labels") && k + 1 < argc) labfile = argv[++k];
        else if (!strcmp(a, "--labels-scale") && k + 1 < argc) { labscale = atol(argv[++k]); if (labscale < 1) die("--labels-scale must be a positive whole number"); }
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
    if (!in || !g_nlay) die("usage: netcheck LAYOUT --metal NAME=L/D ... --via NAME=L/D:LOWER:UPPER ... --label L/T=METAL ... [--exact] [--drop-odd] [--label-depth N] [--net NAME] [--brief] [--top NAME] [--jobs N] [--labels FILE [--labels-scale N]]");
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
    if (labfile) {      /* labels given in a file: METAL <tab> x <tab> y <tab> NAME */
        FILE *lf = fopen(labfile, "r"); if (!lf) die("cannot open %s: %s", labfile, strerror(errno));
        char *line = NULL; size_t cap = 0; long lineno = 0; ssize_t got;
        while ((got = getline(&line, &cap, lf)) >= 0) {
            lineno++;
            while (got > 0 && (line[got - 1] == '\n' || line[got - 1] == '\r')) line[--got] = 0;
            if (!got || line[0] == '#') continue;
            char *t1 = strchr(line, '\t'), *t2 = t1 ? strchr(t1 + 1, '\t') : NULL, *t3 = t2 ? strchr(t2 + 1, '\t') : NULL, *e1, *e2;
            if (!t3 || !t3[1]) die("%s line %ld: expected METAL, x, y, NAME separated by tabs", labfile, lineno);
            int m = lay_find(line, (u64)(t1 - line)); if (m < 0 || g_lay[m].isvia) die("%s line %ld: metal '%.*s' was not given with --metal", labfile, lineno, (int)(t1 - line), line);
            long long x = strtoll(t1 + 1, &e1, 10), y = strtoll(t2 + 1, &e2, 10);
            if (e1 != t2 || e2 != t3 || e1 == t1 + 1 || e2 == t2 + 1) die("%s line %ld: x and y must be whole numbers", labfile, lineno);
            if (g_nlb == g_clb) { g_clb = g_clb ? g_clb * 2 : 64; g_lb = xrealloc(g_lb, sizeof(FLabel) * g_clb); }
            FLabel *l = &g_lb[g_nlb++]; memset(l, 0, sizeof *l); l->name = strdup(t3 + 1); l->metal = m; l->x = (i64)x * labscale; l->y = (i64)y * labscale;
        }
        free(line); fclose(lf);
    }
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
__TABLE_SH_END_OF_CHECK_C__
cat > "$1/verify.py" <<'__TABLE_SH_END_OF_VERIFY_PY__'
#!/usr/bin/env python3
"""Three fixed checks on a layout, each with a written rule and a one-line verdict. Standard library only.

    verify.py overlap LAYOUT --boundary 100.0 [--parent CELL] [--out REPORT]
        Do two placed cells overlap inside one parent?  PASS = 0 overlapping pairs.
    verify.py connect LAYOUT --metal NAME=L/D ... --via NAME=L/D:LOWER:UPPER ...
                      [--label L/T=METAL ...] [--def DESIGN.def [--def-scale N]] [--labels POINTS.tsv [--labels-scale N]]
                      [--label-depth N] [--box] [--out REPORT]
        Do the names on the metal agree with the metal?  PASS = 0 short, 0 open, 0 floating label.
        With --def every routing point of every net in the DEF becomes a label (the DEF is the reference).
    verify.py drcdiff BASE.lyrdb NEW.lyrdb [--allow RULE ...] [--out REPORT]
        Did a change add violations?  PASS = no violation in NEW that is not in BASE (rules given with --allow are ignored).
    verify.py points DESIGN.def OUT.tsv
        Only write the routing points of a DEF as a label file (METAL x y NAME).

The first line of the output (and of REPORT) is "PASS ..." or "FAIL ...". Exit code: 0 pass, 1 fail, 2 could not judge.
A check that cannot run never passes: wrong boundary layer, no labels, an unreadable file all end with exit code 2.

The programs table.c / check.c next to this file are compiled on first use (cc, into --work or ~/.cache/layout-verify);
without a compiler table.py / check.py are used instead (same result, much slower). Set LAYOUT_VERIFY_NO_CC=1 to force that.
A .gds file is converted first with KLayout (klayout on PATH, or $KLAYOUT); without it, give a file already in the other format.
"""
import argparse
import collections
import hashlib
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
# run by KLayout (-b -r) to write a GDS file in the other format, nothing changed
TO_OAS = """import pya
ly = pya.Layout(); ly.read(src)
o = pya.SaveLayoutOptions(); o.format = 'OASIS'; o.oasis_strict_mode = True; o.oasis_write_cblocks = True; o.oasis_compression_level = 2
ly.write(out, o)
"""


class CannotJudge(Exception):
    pass


def run(cmd):
    return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True)


def work_dir(given):
    d = given or os.path.join(os.environ.get('XDG_CACHE_HOME') or os.path.join(os.path.expanduser('~'), '.cache'), 'layout-verify')
    os.makedirs(d, exist_ok=True)
    return d


def compiled(name, work, flags=(), libs=('-lz', '-lpthread')):
    """Path of the compiled program, or None when there is no compiler or it does not build here."""
    if os.environ.get('LAYOUT_VERIFY_NO_CC'):
        return None
    cc = shutil.which('cc') or shutil.which('gcc') or shutil.which('clang')
    if not cc:
        return None
    h = hashlib.md5()
    for f in ('table.c', 'check.c'):
        with open(os.path.join(HERE, f), 'rb') as fh:
            h.update(fh.read())
    h.update(repr((name, flags, libs)).encode())
    exe = os.path.join(work, '%s-%s' % (name.replace('.c', ''), h.hexdigest()[:12]))
    if os.path.isfile(exe):
        return exe
    for attempt in (list(flags) + ['-o', exe + '.tmp', os.path.join(HERE, name)] + list(libs),
                    ['-DNO_ZLIB'] + list(flags) + ['-o', exe + '.tmp', os.path.join(HERE, name)] + [x for x in libs if x != '-lz']):
        r = run([cc, '-O2'] + attempt)
        if r.returncode == 0:
            os.replace(exe + '.tmp', exe)
            return exe
    return None


def as_oas(path, work):
    """The layout in the format the programs read. A .gds file is converted with KLayout."""
    if not os.path.isfile(path):
        raise CannotJudge('no such file: %s' % path)
    low = path.lower()
    if not (low.endswith('.gds') or low.endswith('.gds.gz') or low.endswith('.gdsii')):
        return path
    k = os.environ.get('KLAYOUT') or shutil.which('klayout')
    if not k and os.path.isfile('/Applications/KLayout/klayout.app/Contents/MacOS/klayout'):
        k = '/Applications/KLayout/klayout.app/Contents/MacOS/klayout'
    if not k:
        raise CannotJudge('%s is a GDS file and KLayout was not found to convert it (set KLAYOUT, or give a file already converted)' % path)
    st = os.stat(path)
    out = os.path.join(work, 'conv-%s.oas' % hashlib.md5(('%s|%d|%d' % (os.path.abspath(path), st.st_size, int(st.st_mtime))).encode()).hexdigest()[:16])
    if not os.path.isfile(out):
        script = os.path.join(work, 'to_oas.py')
        with open(script, 'w') as f:
            f.write(TO_OAS)
        r = run([k, '-b', '-r', script, '-rd', 'src=' + path, '-rd', 'out=' + out + '.tmp'])
        if r.returncode != 0 or not os.path.isfile(out + '.tmp'):
            raise CannotJudge('KLayout could not convert %s: %s' % (path, (r.stderr or r.stdout).strip()[-300:]))
        os.replace(out + '.tmp', out)
    return out


def layer(text, what):
    m = re.match(r'^(\d+)[/.](\d+)$', text)
    if not m:
        raise CannotJudge('%s must look like 100.0' % what)
    return int(m.group(1)), int(m.group(2))


# ---------- overlap ----------
OVERLAP_ROWS = """select c.name, p.x, p.y, ifnull(p.name, ''), p.x0, p.y0, p.x1, p.y1 from place p join cell c on c.id = p.child
                  where p.parent = ? and c.box_src = 1"""


def overlapping_pairs(rows):
    """Pairs of placement boxes that overlap with area. rows = (cell, x, y, name, x0, y0, x1, y1).
    The boxes go into a grid whose cell is twice the median box, so each box sits in a few grid cells and only meets its neighbours;
    the few boxes much larger than that are compared with everything."""
    if not rows:
        return []
    dims = sorted(max(r[6] - r[4], r[7] - r[5]) for r in rows)
    T = max(1, 2 * dims[len(dims) // 2])
    grid = collections.defaultdict(list); big = []
    for i, r in enumerate(rows):
        if (r[6] // T - r[4] // T + 1) * (r[7] // T - r[5] // T + 1) > 64:
            big.append(i)
            continue
        for gx in range(r[4] // T, r[6] // T + 1):
            for gy in range(r[5] // T, r[7] // T + 1):
                grid[(gx, gy)].append(i)
    hit = lambda a, b: a[4] < b[6] and b[4] < a[6] and a[5] < b[7] and b[5] < a[7]
    found = set()
    for members in grid.values():
        for k, i in enumerate(members):
            for j in members[k + 1:]:
                if hit(rows[i], rows[j]):
                    found.add((i, j) if i < j else (j, i))
    for i in big:
        for j in range(len(rows)):
            if j != i and hit(rows[i], rows[j]):
                found.add((i, j) if i < j else (j, i))
    out = []
    for i, j in found:
        a, b = sorted((rows[i], rows[j]), key=lambda r: (r[1], r[2], r[0], r[3]))
        out.append((min(min(a[6], b[6]) - max(a[4], b[4]), min(a[7], b[7]) - max(a[5], b[5])),) + a[:4] + b[:4]
                   + (max(a[4], b[4]), max(a[5], b[5]), min(a[6], b[6]), min(a[7], b[7])))
    return sorted(out, key=lambda p: p[1:])


def build_db(oas, boundary, work):
    """Placement tables in SQLite. Returns (path, how it was built)."""
    tmp = tempfile.mkdtemp(prefix='ov-', dir=work)
    db = os.path.join(tmp, 'p.db')
    exe = compiled('table.c', work, ('-DWITH_SQLITE',), ('-lz', '-lpthread', '-lsqlite3'))
    if exe:
        odb = os.path.join(tmp, 'p.odb')
        r = run([exe, 'build', oas, odb, '--boundary', '%d/%d' % boundary])
        if r.returncode == 0:
            r = run([exe, 'export', odb, db])
        if r.returncode != 0:
            shutil.rmtree(tmp, ignore_errors=True)
            raise CannotJudge('could not read %s: %s' % (oas, (r.stderr or r.stdout).strip()[-300:]))
        return db, tmp, 'C'
    sys.path.insert(0, HERE)
    try:
        import table
        table.hbuild(oas, db, boundary=boundary, quiet=True)
    except (Exception, SystemExit) as e:
        shutil.rmtree(tmp, ignore_errors=True)
        raise CannotJudge('could not read %s: %s' % (oas, str(e)[-300:]))
    return db, tmp, 'Python'


def overlap(a):
    work = work_dir(a.work); boundary = layer(a.boundary, '--boundary')
    db, tmp, how = build_db(as_oas(a.layout, work), boundary, work)
    try:
        c = sqlite3.connect(db)
        meta = dict(c.execute('select key, value from meta'))
        parent = a.parent or meta['top']
        row = c.execute('select id from cell where name = ?', (parent,)).fetchone()
        if not row:
            raise CannotJudge('no cell named %s in %s' % (parent, a.layout))
        pid = row[0]
        with_b, without_b = c.execute('select count(distinct p.child), 0 from place p join cell c on c.id = p.child where p.parent = ? and c.box_src = 1', (pid,)).fetchone()
        without_b = c.execute('select count(distinct p.child) from place p join cell c on c.id = p.child where p.parent = ? and c.box_src != 1', (pid,)).fetchone()[0]
        placed = c.execute('select count(*) from place p join cell c on c.id = p.child where p.parent = ? and c.box_src = 1', (pid,)).fetchone()[0]
        if not with_b:
            raise CannotJudge('no cell placed in %s has a shape on layer %d.%d: is --boundary the cell outline layer of this technology?' % (parent, boundary[0], boundary[1]))
        pairs = overlapping_pairs(c.execute(OVERLAP_ROWS, (pid,)).fetchall())
        c.close()
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    lines = ['%s overlap: %d overlapping pairs among %d placements in %s (boundary %d.%d; engine %s)'
             % ('PASS' if not pairs else 'FAIL', len(pairs), placed, parent, boundary[0], boundary[1], how),
             'rule: no two placed cells with a boundary shape may overlap; cells without a boundary shape are not compared',
             'cell types compared: %d; left out because they have no boundary shape: %d' % (with_b, without_b)]
    if pairs:
        lines.append('depth\tcell_a\tx_a\ty_a\tname_a\tcell_b\tx_b\ty_b\tname_b\tx0\ty0\tx1\ty1')
        lines += ['\t'.join(str(v) for v in p) for p in pairs[:a.limit]]
        if len(pairs) > a.limit:
            lines.append('... %d more pairs not listed' % (len(pairs) - a.limit))
    return (0 if not pairs else 1), lines


# ---------- connect ----------
def def_points(path):
    """Yield (layer name, x, y, net) for every point the routing of a signal net names: both ends of each wire piece and each via."""
    try:
        with open(path, errors='replace') as f:
            t = f.read()
    except OSError as e:
        raise CannotJudge('cannot read %s: %s' % (path, e))
    if '\nNETS ' not in t or '\nEND NETS' not in t:
        raise CannotJudge('%s has no NETS section' % path)
    body = t[t.index('\nNETS '):t.index('\nEND NETS')]
    for st in body.split(';')[1:]:
        m = re.match(r'\s*-\s+(\S+)', st)
        if not m:
            continue
        name = m.group(1).replace('\\', ''); seen = set()
        for piece in re.split(r'\+\s*(?:ROUTED|FIXED|COVER)|\bNEW\b', st)[1:]:
            tok = piece.split()
            if not tok:
                continue
            lay = tok[0]; px = py = None
            for xs, ys in re.findall(r'\(\s*(\S+)\s+(\S+)(?:\s+\S+)?\s*\)', piece.split('RECT')[0]):
                try:
                    px = px if xs == '*' else int(xs); py = py if ys == '*' else int(ys)
                except ValueError:
                    continue
                if px is None or py is None or (lay, px, py) in seen:
                    continue
                seen.add((lay, px, py))
                yield lay, px, py, name


def write_points(def_path, out, metals=None):
    n = skipped = 0; nets = set()
    with open(out, 'w') as f:
        for lay, x, y, name in def_points(def_path):
            if metals is not None and lay not in metals:
                skipped += 1
                continue
            f.write('%s\t%d\t%d\t%s\n' % (lay, x, y, name)); n += 1; nets.add(name)
    return n, len(nets), skipped


def connect(a):
    work = work_dir(a.work)
    if not a.metal:
        raise CannotJudge('give at least one --metal NAME=L/D')
    metals = [m.partition('=')[0] for m in a.metal]
    oas = as_oas(a.layout, work)
    args = [oas]
    for m in a.metal: args += ['--metal', m]
    for v in a.via: args += ['--via', v]
    for lb in a.label: args += ['--label', lb]
    if a.label_depth is not None: args += ['--label-depth', str(a.label_depth)]
    if not a.box: args.append('--exact')
    tmp = tempfile.mkdtemp(prefix='cn-', dir=work); notes = []
    try:
        if a.defs:
            pts = os.path.join(tmp, 'def_points.tsv')
            n, nets, skipped = write_points(a.defs, pts, set(metals))
            if not n:
                raise CannotJudge('%s gave no routing point on the metals %s: do the layer names of the DEF match the --metal names?' % (a.defs, ', '.join(metals)))
            notes.append('reference: %d routing points of %d nets from %s%s' % (n, nets, os.path.basename(a.defs), '; %d points on layers not given were left out' % skipped if skipped else ''))
            args += ['--labels', pts, '--labels-scale', str(a.def_scale)]
        if a.labels:
            if a.defs:
                raise CannotJudge('give --def or --labels, not both')
            args += ['--labels', a.labels, '--labels-scale', str(a.labels_scale)]
        exe = compiled('check.c', work)
        cmd = [exe] + args if exe else [sys.executable, os.path.join(HERE, 'check.py'), 'check'] + args
        r = run(cmd)
        if r.returncode not in (0, 1):
            raise CannotJudge('the check did not run: %s' % (r.stderr or r.stdout).strip()[-400:])
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    out = r.stdout.splitlines()
    head = next((l for l in out if l.startswith('top cell')), None); summ = next((l for l in out if l.startswith('summary:')), None)
    m = re.match(r'summary: (\d+) short, (\d+) open, (\d+) floating label', summ or '')
    g = re.search(r'groups with a label: (\d+)', head or '')
    if not m or not g:
        raise CannotJudge('could not read the result of the check')
    short, opens, floats = (int(v) for v in m.groups()); labelled = int(g.group(1))
    if labelled + floats == 0:
        raise CannotJudge('no label was found, so there is nothing to compare: give --label, --labels or --def')
    ok = short == 0 and opens == 0 and floats == 0
    lines = ['%s connect: %d short, %d open, %d floating label; %d labelled groups (%s; engine %s)'
             % ('PASS' if ok else 'FAIL', short, opens, floats, labelled, 'boxes only' if a.box else 'real outlines', 'C' if exe else 'Python'),
             'rule: same layer = overlap or a shared piece of edge; via = overlap with area with the metal below and above; short = two names on one group; open = one name on two groups'] + notes + [head]
    # group numbers differ between the two engines, so they are left out of the report
    bad = [re.sub(r'^SHORT group \d+\s+', 'SHORT ', re.sub(r'^(OPEN  \S+ is on \d+ separate groups).*$', r'\1', l)) for l in out if l.startswith(('SHORT', 'OPEN', 'FLOAT', '!'))]
    lines += bad[:a.limit]
    if len(bad) > a.limit:
        lines.append('... %d more lines not listed' % (len(bad) - a.limit))
    if a.box:
        lines.append('note: with --box polygons, trapezoids and bent paths are their box; shorts reported through them may be false')
    return (0 if ok else 1), lines


# ---------- drcdiff ----------
def lyrdb_items(path):
    try:
        with open(path, errors='replace') as f:
            t = f.read()
    except OSError as e:
        raise CannotJudge('cannot read %s: %s' % (path, e))
    if '<report-database>' not in t and '<items>' not in t:
        raise CannotJudge('%s is not a KLayout report database' % path)
    out = collections.Counter()
    for m in re.finditer(r'<item>(.*?)</item>', t, flags=re.S):
        b = m.group(1)
        cat = re.search(r"<category>'?([^<']*)'?</category>", b); cell = re.search(r'<cell>([^<]*)</cell>', b)
        out[((cat.group(1) if cat else '?').split(' : ')[0].strip() or '?', cell.group(1) if cell else '?', tuple(re.findall(r'<value>([^<]*)</value>', b)))] += 1
    return out


def drcdiff(a):
    base, new = lyrdb_items(a.base), lyrdb_items(a.new)
    allow = set(a.allow)
    added = new - base; gone = base - new
    counted = collections.Counter(); allowed = 0
    for (cat, cell, vals), n in added.items():
        if cat in allow:
            allowed += n
        else:
            counted[cat] += n
    nadd = sum(counted.values())
    lines = ['%s drcdiff: %d new violations (base %d, new %d, gone %d%s)' % ('PASS' if not nadd else 'FAIL', nadd, sum(base.values()), sum(new.values()), sum(gone.values()),
                                                                             ', %d new ones on allowed rules' % allowed if allow else ''),
             'rule: no violation may be in the new report that is not in the base report (same rule, cell and coordinates)']
    if counted:
        lines.append('new, by rule: ' + ', '.join('%s %d' % kv for kv in counted.most_common()))
        shown = 0
        for (cat, cell, vals), n in sorted(added.items()):
            if cat in allow:
                continue
            if shown == a.limit:
                lines.append('... more not listed'); break
            lines.append('%s\t%s\t%s' % (cat, cell, ' '.join(vals)[:160])); shown += 1
    if gone:
        g = collections.Counter()
        for (cat, cell, vals), n in gone.items(): g[cat] += n
        lines.append('gone, by rule: ' + ', '.join('%s %d' % kv for kv in g.most_common()))
    return (0 if not nadd else 1), lines


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    sub = ap.add_subparsers(dest='cmd'); sub.required = True
    p = sub.add_parser('overlap'); p.add_argument('layout'); p.add_argument('--boundary', required=True); p.add_argument('--parent')
    p = sub.add_parser('connect'); p.add_argument('layout')
    p.add_argument('--metal', action='append', default=[]); p.add_argument('--via', action='append', default=[]); p.add_argument('--label', action='append', default=[])
    p.add_argument('--def', dest='defs'); p.add_argument('--def-scale', type=int, default=1, help='layout units per DEF unit')
    p.add_argument('--labels'); p.add_argument('--labels-scale', type=int, default=1); p.add_argument('--label-depth', type=int)
    p.add_argument('--box', action='store_true', help='treat every shape as its box (not recommended)')
    p = sub.add_parser('drcdiff'); p.add_argument('base'); p.add_argument('new'); p.add_argument('--allow', action='append', default=[])
    p = sub.add_parser('points'); p.add_argument('defs'); p.add_argument('out_tsv')
    for q in sub.choices.values():
        q.add_argument('--out', help='also write the report to this file'); q.add_argument('--work', help='folder for compiled programs and temporary files')
        q.add_argument('--limit', type=int, default=50, help='how many findings to list')
    a = ap.parse_args(argv)
    try:
        if a.cmd == 'points':
            n, nets, _ = write_points(a.defs, a.out_tsv)
            code, lines = (0, ['PASS points: %d routing points of %d nets written to %s' % (n, nets, a.out_tsv)]) if n else (2, ['FAIL points: no routing point found in %s' % a.defs])
        else:
            code, lines = {'overlap': overlap, 'connect': connect, 'drcdiff': drcdiff}[a.cmd](a)
    except CannotJudge as e:
        code, lines = 2, ['FAIL %s: could not judge: %s' % (a.cmd, e)]
    except Exception as e:      # a crash must never look like a verdict
        code, lines = 2, ['FAIL %s: could not judge: internal error: %s: %s' % (a.cmd, type(e).__name__, e)]
    text = '\n'.join(lines) + '\n'
    if a.out:
        try:
            with open(a.out, 'w') as f:
                f.write(text)
        except OSError as e:      # a verdict nobody can read back is not a verdict
            code = 2; text = 'FAIL %s: could not judge: cannot write the report %s: %s\n' % (a.cmd, a.out, e) + text
    sys.stdout.write(text)
    return code


if __name__ == '__main__':
    sys.exit(main())
__TABLE_SH_END_OF_VERIFY_PY__
cat > "$1/flow.py" <<'__TABLE_SH_END_OF_FLOW_PY__'
#!/usr/bin/env python3
"""Run the checks of verify.py as a fixed sequence of gates and write down what happened. Standard library only.

    flow.py CASE.json --out DIR [--keep-going]

CASE.json says what to check (paths are relative to the file):
    {"name": "block A",
     "layout": "a.gds",
     "boundary": "100.0",
     "drc": {"base": "base.lyrdb", "new": "a.lyrdb", "allow": []},
     "connect": {"metal": ["M1=L.D", "M2=L.D"], "via": ["V1=L.D:M1:M2"], "def": "a.def", "def_scale": 1}}
(L.D = the layer and datatype numbers of your technology; 100.0 above is only an example)
"drc" and "connect" may be left out; that gate is then recorded as not configured.

The gates, always in this order: overlap -> drcdiff -> connect. A gate that fails or cannot judge stops the flow: the gates
after it are recorded as blocked, not as passed. --keep-going runs them anyway (to see everything that is wrong at once); the
verdict of the flow is still that of the first gate that did not pass.

Written to DIR: one report per gate (NN_gate.txt, first line PASS / FAIL), flow.json (every gate: status, verdict line, seconds,
command, report file) and loop.json (the same as steps for a flow view: done / failed / queued).
Exit code: 0 every configured gate passed, 1 a gate failed, 2 a gate could not judge or the case file is wrong.
"""
import argparse
import json
import os
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
GATES = [('overlap', 'Cell overlap', 'no two placed cells overlap'),
         ('drcdiff', 'DRC difference', 'no violation that the base report does not have'),
         ('connect', 'Connectivity', '0 short, 0 open, 0 floating label')]


def command(case, gate, base, out):
    v = [sys.executable, os.path.join(HERE, 'verify.py')]
    p = lambda x: x if os.path.isabs(x) else os.path.join(base, x)
    if gate == 'overlap':
        if not case.get('layout') or not case.get('boundary'):
            return None
        return v + ['overlap', p(case['layout']), '--boundary', str(case['boundary'])] + (['--parent', case['parent']] if case.get('parent') else []) + ['--out', out]
    if gate == 'drcdiff':
        d = case.get('drc')
        if not d:
            return None
        cmd = v + ['drcdiff', p(d['base']), p(d['new'])]
        for r in d.get('allow', []):
            cmd += ['--allow', r]
        return cmd + ['--out', out]
    c = case.get('connect')
    if not c or not case.get('layout'):
        return None
    cmd = v + ['connect', p(case['layout'])]
    for k in ('metal', 'via', 'label'):
        for x in c.get(k, []):
            cmd += ['--' + k, x]
    if c.get('def'):
        cmd += ['--def', p(c['def']), '--def-scale', str(c.get('def_scale', 1))]
    if c.get('labels'):
        cmd += ['--labels', p(c['labels']), '--labels-scale', str(c.get('labels_scale', 1))]
    if c.get('label_depth') is not None:
        cmd += ['--label-depth', str(c['label_depth'])]
    return cmd + ['--out', out]


def run_flow(case, base, out_dir, keep_going=False, work=None):
    os.makedirs(out_dir, exist_ok=True)
    stages = []; stopped = None
    for n, (gate, label, rule) in enumerate(GATES, 1):
        rep = os.path.join(out_dir, '%02d_%s.txt' % (n, gate))
        if os.path.exists(rep):
            os.remove(rep)          # never leave a report of an earlier run standing next to this one
        st = {'id': gate, 'label': label, 'rule': rule, 'report': None, 'line': None, 'seconds': None, 'command': None}
        cmd = command(case, gate, base, rep)
        if cmd is None:
            st['status'] = 'not_configured'
        elif stopped and not keep_going:
            st['status'] = 'blocked'; st['line'] = 'not run: %s did not pass' % stopped
        else:
            if work:
                cmd += ['--work', work]
            t = time.time()
            r = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True)
            st['seconds'] = round(time.time() - t, 2)
            st['command'] = ' '.join(os.path.basename(c) if os.sep in c and os.path.exists(c) else c for c in cmd[1:])
            first = (r.stdout.splitlines() or [''])[0]
            # the exit code decides; the first line must agree with it, otherwise there is no verdict
            if r.returncode == 0 and first.startswith('PASS'):
                st['status'] = 'pass'
            elif r.returncode == 1 and first.startswith('FAIL'):
                st['status'] = 'fail'
            else:
                st['status'] = 'no_verdict'
            st['line'] = first or (r.stderr.strip().splitlines() or ['no output'])[-1]
            st['report'] = os.path.basename(rep) if os.path.isfile(rep) else None
            if st['status'] != 'pass' and stopped is None:
                stopped = gate
        stages.append(st)
    ran = [s for s in stages if s['status'] in ('pass', 'fail', 'no_verdict')]
    first_bad = next((s for s in stages if s['status'] in ('fail', 'no_verdict')), None)
    if not ran:
        verdict, code = 'NO VERDICT', 2
    elif first_bad is None:
        verdict, code = 'PASS', 0
    elif first_bad['status'] == 'fail':
        verdict, code = 'FAIL', 1
    else:
        verdict, code = 'NO VERDICT', 2
    flow = {'name': case.get('name') or '', 'verdict': verdict, 'stopped_at': first_bad['id'] if first_bad else None, 'keep_going': bool(keep_going), 'stages': stages}
    status = {'pass': 'done', 'fail': 'failed', 'no_verdict': 'failed', 'blocked': 'queued', 'not_configured': 'queued'}
    loop = {'title': flow['name'], 'iteration': 1,
            'steps': [{'id': s['id'], 'label': s['label'], 'status': status[s['status']],
                       'summary': s['line'] or ('not configured for this case' if s['status'] == 'not_configured' else ''),
                       'time': None if s['seconds'] is None else int(s['seconds'] * 1000),
                       'artifacts': [{'name': s['report'], 'status': 'pass' if s['status'] == 'pass' else 'fail'}] if s['report'] else []} for s in stages],
            'loops': []}
    with open(os.path.join(out_dir, 'flow.json'), 'w') as f:
        json.dump(flow, f, indent=1)
    with open(os.path.join(out_dir, 'loop.json'), 'w') as f:
        json.dump(loop, f, indent=1)
    return code, flow


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    ap.add_argument('case'); ap.add_argument('--out', required=True); ap.add_argument('--keep-going', action='store_true')
    ap.add_argument('--work', help='folder for compiled programs and temporary files')
    a = ap.parse_args(argv)
    try:
        with open(a.case) as f:
            case = json.load(f)
        if not isinstance(case, dict):
            raise ValueError('the case file must hold one object')
    except (OSError, ValueError) as e:
        print('NO VERDICT flow: cannot read the case file %s: %s' % (a.case, e))
        return 2
    code, flow = run_flow(case, os.path.dirname(os.path.abspath(a.case)), a.out, a.keep_going, a.work)
    print('%s flow%s: %s' % (flow['verdict'], ' ' + flow['name'] if flow['name'] else '', 'every configured gate passed' if code == 0 else 'stopped at %s' % flow['stopped_at'] if flow['stopped_at'] else 'no gate is configured'))
    for s in flow['stages']:
        print('  %-14s %-14s %s%s' % (s['label'], s['status'].replace('_', ' '), s['line'] or '', '  (%.1fs)' % s['seconds'] if s['seconds'] is not None else ''))
    return code


if __name__ == '__main__':
    sys.exit(main())
__TABLE_SH_END_OF_FLOW_PY__
cat > "$1/view.py" <<'__TABLE_SH_END_OF_VIEW_PY__'
#!/usr/bin/env python3
"""Make a static page that shows where every placed cell of one parent is. Standard library only; no server-side code.

    view.py LAYOUT_OR_DB OUT_DIR [--boundary 100.0] [--parent CELL] [--marks REPORT] [--title TEXT] [--work DIR]

  LAYOUT_OR_DB  a layout (then --boundary is needed and the table is built first), or a database already built by
                table.py / "table export" (a file that starts with "SQLite format 3")
  OUT_DIR       gets index.html and a folder d/ with the data, cut into tiles so the page only loads what is on screen
  --marks       a report written by "verify.py overlap": every overlapping pair becomes a red box and a line in a list;
                clicking the line goes there

The page: drag to move, wheel or the buttons to zoom. Zoomed out it shows a density map; zoomed in, every cell as a box.
Click a cell for its type, name and box; type "x,y" to go to a point and list the cells on it. A link can point at a
place: index.html#at=X,Y (layout units).
Open it through a web server (for example: python3 -m http.server in OUT_DIR), not as a file: the page fetches its tiles.

Written to OUT_DIR/d: meta.json (extent, tile size, units, cell types, the few very large placements, marks),
c_<tile>.bin (16 bytes per placement: x0, y0 as int32, width, height, cell type as uint16, 2 spare), n_<tile>.txt (names,
one per line, same order), dens.bin (a 512 x 512 map of how many placements start in each pixel, one byte each).
Cells that have no outline shape of their own (vias, routing blocks) are hidden until "all" is switched on; their box is
only the extent of whatever they contain.
"""
import argparse
import json
import math
import os
import shutil
import sqlite3
import struct
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
PX = 512
ROW = struct.Struct('<iiHHHH')

PAGE = r'''<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>__TITLE__</title>
<style>
:root{--bg:#fff;--fg:#1c2330;--mut:#667085;--line:#d9dee7;--card:#f6f7f9;--cell:#2f6fde;--fill:#9aa7bd;--mark:#d92d20}
@media (prefers-color-scheme:dark){:root{--bg:#12151b;--fg:#e8ebf1;--mut:#98a2b3;--line:#2a303b;--card:#1a1f28;--cell:#6ea0ff;--fill:#56627a;--mark:#ff6b5e}}
*{box-sizing:border-box}html,body{height:100%}body{margin:0;background:var(--bg);color:var(--fg);font:14px/1.45 system-ui,-apple-system,"Segoe UI",sans-serif;display:flex;flex-direction:column}
header{padding:8px 12px;border-bottom:1px solid var(--line);display:flex;flex-wrap:wrap;gap:8px;align-items:center}
header b{font-size:15px}header span{color:var(--mut);font-size:12px}
input,button{font:inherit;color:inherit;background:var(--card);border:1px solid var(--line);border-radius:8px;padding:5px 9px}
input{width:150px}button{cursor:pointer}#wrap{flex:1;display:flex;min-height:0}
#stage{flex:1;position:relative;min-width:0}canvas{position:absolute;inset:0;width:100%;height:100%;touch-action:none;cursor:grab}
#side{width:300px;max-width:42vw;border-left:1px solid var(--line);overflow:auto;padding:10px;font-size:13px}
#side h3{margin:10px 0 4px;font-size:12px;color:var(--mut);font-weight:600;text-transform:uppercase;letter-spacing:.04em}
#side div.it{padding:5px 6px;border-radius:6px;cursor:pointer;word-break:break-all}#side div.it:hover{background:var(--card)}
#side small{color:var(--mut);display:block}#pos{position:absolute;left:8px;bottom:8px;background:var(--card);border:1px solid var(--line);border-radius:6px;padding:2px 7px;font-size:12px;color:var(--mut)}
@media (max-width:640px){#wrap{flex-direction:column}#side{width:auto;max-width:none;border-left:0;border-top:1px solid var(--line);max-height:38vh}input{width:110px}}
</style></head><body>
<header><b id="ttl"></b><span id="sum"></span>
<input id="go" placeholder="x,y" aria-label="go to x,y"><button id="um" title="switch units"></button>
<button id="all" title="also show cells that have no outline of their own (vias, routing blocks)"></button>
<button id="zi" aria-label="zoom in">+</button><button id="zo" aria-label="zoom out">&minus;</button><button id="fit">fit</button></header>
<div id="wrap"><div id="stage"><canvas id="cv"></canvas><div id="pos"></div></div>
<div id="side"><div id="info"><small>Click a cell, or type a point as x,y.</small></div><div id="marks"></div></div></div>
<script>
'use strict';
const $ = (i) => document.getElementById(i), cv = $('cv'), ctx = cv.getContext('2d');
let M, dens, um = true, all = false, view, picked = null, hits = [], seq = 0;
const tiles = new Map(), names = new Map();
const css = (n) => getComputedStyle(document.documentElement).getPropertyValue(n).trim();
const fmt = (v) => um ? (v / M.unit).toFixed(4).replace(/\.?0+$/, '') : String(Math.round(v));
const isFill = (n) => /^(FILL|DECAP|TAP|ENDCAP)/i.test(n);
function size() { const r = cv.getBoundingClientRect(), d = devicePixelRatio || 1; cv.width = Math.max(1, r.width * d); cv.height = Math.max(1, r.height * d); return r; }
function fit() { const r = cv.getBoundingClientRect(), w = M.ext[2] - M.ext[0], h = M.ext[3] - M.ext[1]; view = { cx: (M.ext[0] + M.ext[2]) / 2, cy: (M.ext[1] + M.ext[3]) / 2, s: Math.min(r.width / (w || 1), r.height / (h || 1)) * 0.94 }; }
// layout units -> CSS pixels (y up in the layout, down on the screen)
const sx = (x, r) => (x - view.cx) * view.s + r.width / 2, sy = (y, r) => r.height / 2 - (y - view.cy) * view.s;
const lx = (px, r) => (px - r.width / 2) / view.s + view.cx, ly = (py, r) => view.cy - (py - r.height / 2) / view.s;
function tilesFor(x0, y0, x1, y1) {
  const out = [], a = Math.max(0, Math.floor((x0 - M.maxw - M.ext[0]) / M.cw)), b = Math.min(M.nc - 1, Math.floor((x1 - M.ext[0]) / M.cw));
  const c = Math.max(0, Math.floor((y0 - M.maxh - M.ext[1]) / M.ch)), d = Math.min(M.nc - 1, Math.floor((y1 - M.ext[1]) / M.ch));
  for (let j = c; j <= d; j++) for (let i = a; i <= b; i++) out.push(j * M.nc + i);
  return out;
}
const tile = (k) => { if (!tiles.has(k)) tiles.set(k, fetch('d/c_' + k + '.bin').then((r) => r.arrayBuffer()).then((b) => new DataView(b))); return tiles.get(k); };
const tnames = (k) => { if (!names.has(k)) names.set(k, fetch('d/n_' + k + '.txt').then((r) => r.text()).then((t) => t.split('\n'))); return names.get(k); };
function row(dv, i, k) { const o = i * 16, x0 = dv.getInt32(o, true), y0 = dv.getInt32(o + 4, true); return { x0, y0, x1: x0 + dv.getUint16(o + 8, true), y1: y0 + dv.getUint16(o + 10, true), m: dv.getUint16(o + 12, true), k, i }; }
async function visible(x0, y0, x1, y1) {
  const ks = tilesFor(x0, y0, x1, y1), out = [];
  const dvs = await Promise.all(ks.map(tile));
  const shown = (m) => all || M.masters[m][1];
  dvs.forEach((dv, q) => { for (let i = 0; i < dv.byteLength / 16; i++) { const r = row(dv, i, ks[q]); if (shown(r.m) && r.x1 >= x0 && r.x0 <= x1 && r.y1 >= y0 && r.y0 <= y1) out.push(r); } });
  M.big.forEach((b, i) => { if (shown(b[4]) && b[2] >= x0 && b[0] <= x1 && b[3] >= y0 && b[1] <= y1) out.push({ x0: b[0], y0: b[1], x1: b[2], y1: b[3], m: b[4], name: b[5], big: i }); });
  return out;
}
async function draw() {
  const me = ++seq, r = size(), d = devicePixelRatio || 1; ctx.setTransform(d, 0, 0, d, 0, 0); ctx.clearRect(0, 0, r.width, r.height);
  const x0 = lx(0, r), x1 = lx(r.width, r), y1 = ly(0, r), y0 = ly(r.height, r);
  const perTile = M.n / (M.nc * M.nc), nt = tilesFor(x0, y0, x1, y1).length, detail = nt * perTile < 60000 && nt <= 36;
  if (!detail) {                       // density map
    const img = ctx.createImageData(M.px, M.px), c = css('--cell').match(/\w\w/g).map((h) => parseInt(h, 16));
    for (let i = 0; i < dens.length; i++) { img.data[4 * i] = c[0]; img.data[4 * i + 1] = c[1]; img.data[4 * i + 2] = c[2]; img.data[4 * i + 3] = dens[i] ? 40 + dens[i] * 0.84 : 0; }
    const off = document.createElement('canvas'); off.width = off.height = M.px; off.getContext('2d').putImageData(img, 0, 0);
    ctx.imageSmoothingEnabled = false; ctx.drawImage(off, sx(M.ext[0], r), sy(M.ext[3], r), (M.ext[2] - M.ext[0]) * view.s, (M.ext[3] - M.ext[1]) * view.s);
    hits = [];
  } else {
    const list = await visible(x0, y0, x1, y1); if (me !== seq) return;
    hits = list; ctx.lineWidth = 1;
    for (const q of list) {
      const fill = isFill(M.masters[q.m][0]); ctx.strokeStyle = css(fill ? '--fill' : '--cell'); ctx.globalAlpha = fill ? 0.5 : 0.9;
      ctx.strokeRect(sx(q.x0, r) + 0.5, sy(q.y1, r) + 0.5, (q.x1 - q.x0) * view.s, (q.y1 - q.y0) * view.s);
    }
    ctx.globalAlpha = 1;
  }
  ctx.strokeStyle = css('--line'); ctx.strokeRect(sx(M.ext[0], r), sy(M.ext[3], r), (M.ext[2] - M.ext[0]) * view.s, (M.ext[3] - M.ext[1]) * view.s);
  ctx.strokeStyle = css('--mark'); ctx.lineWidth = 2;
  for (const m of M.marks) { const w = Math.max(6, (m.box[2] - m.box[0]) * view.s), h = Math.max(6, (m.box[3] - m.box[1]) * view.s); ctx.strokeRect(sx((m.box[0] + m.box[2]) / 2, r) - w / 2, sy((m.box[1] + m.box[3]) / 2, r) - h / 2, w, h); }
  if (picked) { ctx.strokeStyle = css('--fg'); ctx.lineWidth = 2; ctx.strokeRect(sx(picked.x0, r), sy(picked.y1, r), (picked.x1 - picked.x0) * view.s, (picked.y1 - picked.y0) * view.s); }
}
async function nameOf(q) { if (q.name !== undefined) return q.name; const t = await tnames(q.k); return t[q.i] || ''; }
async function show(list, x, y) {
  const el = $('info'); el.textContent = '';
  const head = document.createElement('small'); head.textContent = list.length ? list.length + ' cell(s) at ' + fmt(x) + ', ' + fmt(y) : 'no cell at ' + fmt(x) + ', ' + fmt(y); el.appendChild(head);
  for (const q of list.slice(0, 40)) {
    const d = document.createElement('div'); d.className = 'it'; const nm = await nameOf(q);
    d.textContent = M.masters[q.m][0]; const s = document.createElement('small'); s.textContent = (nm || '(no name)') + '  [' + fmt(q.x0) + ', ' + fmt(q.y0) + ' .. ' + fmt(q.x1) + ', ' + fmt(q.y1) + ']'; d.appendChild(s);
    d.onclick = () => { picked = q; draw(); }; el.appendChild(d);
  }
}
async function at(x, y) { const l = (await visible(x, y, x, y)).filter((q) => q.x0 <= x && x <= q.x1 && q.y0 <= y && y <= q.y1); picked = l[0] || null; show(l, x, y); draw(); }
function zoom(f, px, py) { const r = cv.getBoundingClientRect(), x = lx(px === undefined ? r.width / 2 : px, r), y = ly(py === undefined ? r.height / 2 : py, r); view.s *= f; view.cx = x - ((px === undefined ? r.width / 2 : px) - r.width / 2) / view.s; view.cy = y + ((py === undefined ? r.height / 2 : py) - r.height / 2) / view.s; draw(); }
function goBox(b) { const r = cv.getBoundingClientRect(), w = Math.max(b[2] - b[0], M.typical * 14), h = Math.max(b[3] - b[1], M.typical * 14); view = { cx: (b[0] + b[2]) / 2, cy: (b[1] + b[3]) / 2, s: Math.min(r.width / w, r.height / h) }; draw(); }
function units() { $('um').textContent = um ? 'microns' : 'layout units'; $('sum').textContent = M.n.toLocaleString() + ' placements in ' + M.top + ' - ' + fmt(M.ext[2] - M.ext[0]) + ' x ' + fmt(M.ext[3] - M.ext[1]) + (um ? ' um' : ' units'); }
(async function () {
  M = await (await fetch('d/meta.json')).json(); dens = new Uint8Array(await (await fetch('d/dens.bin')).arrayBuffer());
  all = !M.masters.some((m) => m[1]);        // nothing has an outline of its own: show everything
  $('ttl').textContent = M.title; document.title = M.title; units(); fit();
  const mk = $('marks');
  if (M.marks.length) { const h = document.createElement('h3'); h.textContent = M.marks.length + ' marked'; mk.appendChild(h); }
  M.marks.forEach((m) => { const d = document.createElement('div'); d.className = 'it'; d.textContent = m.label; const s = document.createElement('small'); s.textContent = m.note; d.appendChild(s); d.onclick = () => { goBox(m.box); at((m.box[0] + m.box[2]) / 2, (m.box[1] + m.box[3]) / 2); }; mk.appendChild(d); });
  let drag = null, moved = 0; const pts = new Map();
  cv.addEventListener('pointerdown', (e) => { cv.setPointerCapture(e.pointerId); pts.set(e.pointerId, [e.offsetX, e.offsetY]); drag = [e.offsetX, e.offsetY]; moved = 0; });
  cv.addEventListener('pointermove', (e) => {
    const r = cv.getBoundingClientRect(); $('pos').textContent = fmt(lx(e.offsetX, r)) + ', ' + fmt(ly(e.offsetY, r));
    if (!pts.has(e.pointerId)) return;
    if (pts.size === 2) { const o = [...pts.values()], before = Math.hypot(o[0][0] - o[1][0], o[0][1] - o[1][1]); pts.set(e.pointerId, [e.offsetX, e.offsetY]); const n = [...pts.values()], after = Math.hypot(n[0][0] - n[1][0], n[0][1] - n[1][1]); if (before > 0) zoom(after / before, (n[0][0] + n[1][0]) / 2, (n[0][1] + n[1][1]) / 2); moved = 9; return; }
    view.cx -= (e.offsetX - drag[0]) / view.s; view.cy += (e.offsetY - drag[1]) / view.s; moved += Math.abs(e.offsetX - drag[0]) + Math.abs(e.offsetY - drag[1]); drag = [e.offsetX, e.offsetY]; pts.set(e.pointerId, drag); draw();
  });
  const up = (e) => { if (pts.has(e.pointerId) && pts.size === 1 && moved < 4) { const r = cv.getBoundingClientRect(); at(lx(e.offsetX, r), ly(e.offsetY, r)); } pts.delete(e.pointerId); };
  cv.addEventListener('pointerup', up); cv.addEventListener('pointercancel', (e) => pts.delete(e.pointerId));
  cv.addEventListener('wheel', (e) => { e.preventDefault(); zoom(Math.exp(-e.deltaY * 0.0015), e.offsetX, e.offsetY); }, { passive: false });
  $('zi').onclick = () => zoom(1.6); $('zo').onclick = () => zoom(1 / 1.6); $('fit').onclick = () => { fit(); draw(); };
  $('um').onclick = () => { um = !um; units(); };
  const allBtn = () => { $('all').textContent = all ? 'all cells' : 'outlined cells'; }; allBtn();
  $('all').onclick = () => { all = !all; allBtn(); draw(); };
  $('go').addEventListener('keydown', (e) => { if (e.key !== 'Enter') return; const p = e.target.value.split(/[ ,]+/).map(Number); if (p.length < 2 || p.some(isNaN)) return; const x = um ? p[0] * M.unit : p[0], y = um ? p[1] * M.unit : p[1]; goBox([x, y, x, y]); at(x, y); });
  addEventListener('resize', draw);
  // a link can point at a place: index.html#at=X,Y in layout units
  const h = /at=(-?[\d.]+),(-?[\d.]+)/.exec(location.hash);
  if (h) { const x = Number(h[1]), y = Number(h[2]); goBox([x, y, x, y]); at(x, y); } else draw();
})().catch((e) => { $('info').textContent = 'Could not load the data: ' + e + '. Open this page through a web server, not as a file.'; });
</script></body></html>
'''


class Stop(Exception):
    pass


def is_sqlite(path):
    try:
        with open(path, 'rb') as f:
            return f.read(15) == b'SQLite format 3'
    except OSError:
        return False


def read_marks(path):
    """Overlapping pairs of a "verify.py overlap" report: [{'label', 'note', 'box'}]."""
    out = []
    try:
        lines = open(path, errors='replace').read().splitlines()
    except OSError as e:
        raise Stop('cannot read %s: %s' % (path, e))
    for ln in lines:
        c = ln.split('\t')
        if len(c) >= 13 and c[0].isdigit():
            try:
                box = [int(v) for v in c[9:13]]
            except ValueError:
                continue
            out.append({'label': '%s / %s' % (c[4] or c[1], c[8] or c[5]), 'note': '%s and %s overlap by %s' % (c[1], c[5], c[0]), 'box': box})
    return out


def build(db, out, parent=None, marks=(), title=None):
    """Write the page and its data for the placements of one parent cell. Returns a summary dict."""
    c = sqlite3.connect(db)
    try:
        tabs = set(r[0] for r in c.execute("select name from sqlite_master where type='table'"))
        if not {'cell', 'place', 'meta'} <= tabs:
            raise Stop('%s is not a placement table made by table.py or "table export" (tables found: %s)' % (db, ', '.join(sorted(tabs)) or 'none'))
        meta = dict(c.execute('select key, value from meta'))
        top = parent or meta['top']
        row = c.execute('select id from cell where name = ?', (top,)).fetchone()
        if not row:
            raise Stop('no cell named %s' % top)
        cells = {i: n for i, n in c.execute('select id, name from cell')}
        outlined = {i: int(b == 1) for i, b in c.execute('select id, box_src from cell')}
        rows = c.execute('select child, ifnull(name, \'\'), x0, y0, x1, y1 from place where parent = ? order by y0, x0, child, name', (row[0],)).fetchall()
    finally:
        c.close()
    if not rows:
        raise Stop('%s places no cells' % top)
    x0 = min(r[2] for r in rows); y0 = min(r[3] for r in rows); x1 = max(r[4] for r in rows); y1 = max(r[5] for r in rows)
    if min(x0, y0) < -2 ** 31 or max(x1, y1) >= 2 ** 31:
        raise Stop('coordinates do not fit 32 bits')
    n = len(rows); nc = max(1, min(64, int(math.ceil(math.sqrt(n / 8000.0)))))
    cw = -(-(x1 - x0 + 1) // nc); ch = -(-(y1 - y0 + 1) // nc)
    ids = sorted(set(r[0] for r in rows)); mi = {cid: k for k, cid in enumerate(ids)}
    if len(ids) > 65535:
        raise Stop('more than 65535 cell types under %s' % top)
    d = os.path.join(out, 'd')
    if os.path.isdir(d):
        shutil.rmtree(d)
    os.makedirs(d)
    bufs = [bytearray() for _ in range(nc * nc)]; names = [[] for _ in range(nc * nc)]; dens = [0] * (PX * PX); big = []
    sx = (x1 - x0 + 1) / float(PX); sy = (y1 - y0 + 1) / float(PX); maxw = maxh = 1; typ = []
    for child, nm, ax, ay, bx, by in rows:
        w, h = bx - ax, by - ay
        if w > 65535 or h > 65535 or w > 4 * cw or h > 4 * ch:       # too large for a tile row: kept in meta, always drawn
            big.append([ax, ay, bx, by, mi[child], nm]); continue
        k = ((ay - y0) // ch) * nc + (ax - x0) // cw
        bufs[k] += ROW.pack(ax, ay, w, h, mi[child], 0); names[k].append(nm.replace('\n', ' '))
        if outlined.get(child):
            dens[(PX - 1 - min(PX - 1, int((ay - y0) / sy))) * PX + min(PX - 1, int((ax - x0) / sx))] += 1
        maxw = max(maxw, w); maxh = max(maxh, h)
        if outlined.get(child):
            typ.append(max(w, h))
    for k in range(nc * nc):
        with open(os.path.join(d, 'c_%d.bin' % k), 'wb') as f:
            f.write(bufs[k])
        with open(os.path.join(d, 'n_%d.txt' % k), 'w') as f:
            f.write('\n'.join(names[k]))
    ref = sorted(v for v in dens if v)
    mx = ref[int(len(ref) * 0.995)] if ref else 1
    with open(os.path.join(d, 'dens.bin'), 'wb') as f:
        f.write(bytes(bytearray(min(255, max(1, int(round(255.0 * v / mx)))) if v else 0 for v in dens)))
    title = title or '%s: placed cells' % top
    info = {'title': title, 'ext': [x0, y0, x1, y1], 'nc': nc, 'cw': cw, 'ch': ch, 'px': PX, 'unit': float(meta.get('grid_per_um') or 1), 'n': n, 'top': top,
            'boundary': meta.get('boundary', ''), 'masters': [[cells[i], outlined.get(i, 0)] for i in ids], 'big': big, 'maxw': maxw, 'maxh': maxh,
            'typical': sorted(typ)[len(typ) // 2] if typ else max(maxw, maxh), 'marks': list(marks)}
    with open(os.path.join(d, 'meta.json'), 'w') as f:
        json.dump(info, f)
    with open(os.path.join(out, 'index.html'), 'w') as f:
        f.write(PAGE.replace('__TITLE__', title.replace('&', '&amp;').replace('<', '&lt;')))
    return {'placements': n, 'tiles': nc * nc, 'in_tiles': n - len(big), 'large': len(big), 'cell_types': len(ids), 'marks': len(marks), 'top': top,
            'bytes': sum(len(b) for b in bufs), 'outlined_types': sum(1 for i in ids if outlined.get(i)), 'boundary': meta.get('boundary', '')}


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    ap.add_argument('source'); ap.add_argument('out')
    ap.add_argument('--boundary'); ap.add_argument('--parent'); ap.add_argument('--marks'); ap.add_argument('--title'); ap.add_argument('--work')
    a = ap.parse_args(argv)
    tmp = None
    try:
        if not os.path.isfile(a.source):
            raise Stop('no such file: %s' % a.source)
        marks = read_marks(a.marks) if a.marks else []
        if is_sqlite(a.source):
            db = a.source
        else:
            if not a.boundary:
                raise Stop('%s is a layout: give --boundary, the layer that holds the outline of a cell (for example 100.0)' % a.source)
            sys.path.insert(0, HERE)
            import verify
            try:
                work = verify.work_dir(a.work)
                db, tmp, _ = verify.build_db(verify.as_oas(a.source, work), verify.layer(a.boundary, '--boundary'), work)
            except verify.CannotJudge as e:
                raise Stop(str(e))
        s = build(db, a.out, a.parent, marks, a.title)
    except Stop as e:
        sys.stderr.write('error: %s\n' % e)
        return 2
    finally:
        if tmp:
            shutil.rmtree(tmp, ignore_errors=True)
    if not s['outlined_types']:
        sys.stderr.write('warning: no cell placed in %s has a shape on the boundary layer %s; every box is only the extent of what the cell contains. Is the boundary layer right?\n' % (s['top'], s['boundary']))
    print('wrote %s/index.html: %d placements of %d cell types under %s, %d tiles (%.1f MB), %d very large, %d marks' % (
        a.out, s['placements'], s['cell_types'], s['top'], s['tiles'], s['bytes'] / 1e6, s['large'], s['marks']))
    print('open it through a web server, for example:  cd %s && python3 -m http.server' % a.out)
    return 0


if __name__ == '__main__':
    sys.exit(main())
__TABLE_SH_END_OF_VIEW_PY__
cat > "$1/SKILL.md" <<'__TABLE_SH_END_OF_SKILL_MD__'
---
name: layout-verify
description: Three fixed screens for a layout sign-off flow (plus a static page that shows where the cells are), each with a written rule, a one-line PASS / FAIL and an exit code - (1) do placed cells overlap inside one parent (before DRC), (2) does the metal agree with the names on it - 0 short, 0 open, 0 floating label, with labels from the layout, a text file or a DEF (before LVS, or when there is no LVS tool), (3) did a change add violations between two KLayout DRC reports. For the judge of a verification stage; not a full DRC or LVS. Use for "do any cells overlap", "check for opens and shorts", "does the layout match the DEF", "did DRC get worse", "check-drc / check-lvs stage".
---
# layout-verify: three screens for a sign-off flow

For the judge of a verification stage: each command reads files, applies a fixed rule and prints `PASS ...` or `FAIL ...` on its
first line. The judge reads that line and the exit code, never an agent's summary.

    V=<this folder>/verify.py

| exit code | meaning |
|---|---|
| 0 | pass |
| 1 | fail (the report lists the findings) |
| 2 | **no verdict**: wrong boundary layer, no labels to compare, unreadable file, report could not be written. 2 is not a pass |

## Where they sit in a flow

    layout -> (1) overlap -> run DRC -> (3) drcdiff -> (2) connect -> run LVS -> check LVS

(1) and (2) take about a second each and stop obvious mistakes before the expensive tools run; (3) is the rule of a check-DRC stage.
After the layout is changed all three run again, not only the one that failed.

## (1) Do placed cells overlap

```sh
python3 $V overlap LAYOUT --boundary 100.0 [--parent CELL] [--out REPORT]
```

- Rule: under one parent (the top cell unless --parent is given), two cells that have a boundary shape must not overlap with area.
  Sharing an edge is fine.
- `--boundary` is LAYER.DATATYPE (`100.0` above is only an example; `100/0` is read the same way). It must be the layer that holds
  the outline of a cell in your technology: the one where every standard cell has exactly
  one rectangle (look it up in the layer map of the technology; it is not the same number everywhere). With the wrong layer nothing
  can be compared and the result is 2, never a pass.
- Cells without a boundary shape (vias, a block of power routing) are not compared; the third line of the report says how many
  cell types were left out.

## (2) Does the metal agree with the names

```sh
python3 $V connect LAYOUT --metal M1=L/D --metal M2=L/D --via V1=L/D:M1:M2 \
        --def DESIGN.def --def-scale N [--out REPORT]
```

`L/D` stands for the layer and datatype numbers of your technology, `L/T` for a text layer and text type.

Labels (which point should belong to which net) come from one of three places; the first two can be mixed with the third:

| source | option | when |
|---|---|---|
| routing in a DEF | `--def FILE --def-scale N` | after place and route: both ends of every wire piece and every via of every net become labels, so the DEF is the reference. N = layout units per DEF unit (both files state their units) |
| text file | `--labels FILE [--labels-scale N]` | your own points, one per line: `METAL<tab>x<tab>y<tab>NAME` |
| texts in the layout | `--label L/T=M1 [--label-depth N]` | the layout has pin texts. Names in deeper cells repeat, so usually add `--label-depth 0` or `1` |

- Rule: on one metal layer, shapes that overlap or share a piece of edge are connected (one corner point is not enough); a via must
  overlap the metal below and above with area. Short = two names on one group, open = one name on two groups, floating = a label on
  no shape of its layer. All three must be 0.
- Layer names in the DEF must be the names given with `--metal` (`M1`, `M2`, ...); points on other layers are left out and counted
  in the report, and when none match the result is 2.
- Real outlines (polygons, trapezoids, bent paths) are used by default. `--box` treats every shape as its box and reports false
  shorts; use it only to reproduce an old result.
- It only tells what is joined and what is apart. It does not recognise devices and does not compare netlists. Do not add the layers
  below the first metal (contacts, diffusion): through the transistors everything becomes one group.

Only convert a DEF to a label file: `python3 $V points DESIGN.def OUT.tsv`

## (3) Did a change add DRC violations

```sh
python3 $V drcdiff BASE.lyrdb NEW.lyrdb [--allow RULE ...] [--out REPORT]
```

- Rule: a violation that is in NEW and not in BASE (same rule, cell and coordinates) is new; 0 new ones is a pass. Rules given with
  `--allow` are not counted.
- Why the difference and not the total: the base often has violations of its own (rules of the deck that do not fit the flow). What
  matters is what this change added.
- Both reports must come from the same deck with the same options.

## The three as one gated flow

```sh
python3 <this folder>/flow.py CASE.json --out DIR [--keep-going]
```

`CASE.json` says what to check (layout, boundary layer, the two DRC reports, metal and via layers, DEF); `drc` and `connect` may be
left out, and that gate is then recorded as not configured. The order is fixed: overlap, drcdiff, connect. **A gate that fails or
cannot judge stops the flow**: the gates after it are recorded as blocked, never as passed. `--keep-going` runs them anyway to see
everything at once; the verdict stays with the first gate that did not pass.

Written to DIR: one report per gate (`01_overlap.txt` ..., first line PASS / FAIL), `flow.json` (every gate: status, verdict line,
seconds, command, report file) and `loop.json` (the same as steps for a flow view). Exit code: 0 every configured gate passed,
1 a gate failed, 2 a gate could not judge or the case file is wrong.

## See where the cells are: a static page

```sh
python3 <this folder>/view.py LAYOUT_OR_DB OUT_DIR [--boundary 100.0] [--parent CELL] [--marks REPORT] [--title TEXT]
```

- Takes a layout (then `--boundary` is needed and the table is built first) or a database already built by `table.py` /
  `table export`. Writes `OUT_DIR/index.html` and a folder `d/`; there is no server-side code. The data is cut into tiles and the
  page only loads the tiles on screen.
- Zoomed out it shows a density map; zoomed in, one box per cell. Click a cell for its type, name and box; type `x,y` to go to a
  point and list the cells on it.
- `--marks` takes a report written by `verify.py overlap`: every overlapping pair becomes a red box and a line in a list; clicking
  the line goes there. A link can point at a place: `index.html#at=X,Y` (layout units), so a finding in a report can link to it.
- Cells without an outline shape of their own (vias, routing blocks) are hidden until switched on in the page. With the wrong
  boundary layer the page is still written, with a warning.
- Open the page through a web server (for example `python3 -m http.server` in OUT_DIR), not as a file.

## Input formats and speed

- A `.gds` layout is converted first with KLayout (it must be on PATH, or set `KLAYOUT`); the converted file is kept in the work
  folder for the next run. Other layouts are read directly.
- On first use `table.c` and `check.c` next to `verify.py` are compiled (into `--work` or `~/.cache/layout-verify`). Without a
  compiler `table.py` and `check.py` are used: same result, much slower (hundreds of times on a block with a few million shapes).
  The first line of every report says which was used.
- The four programs also work on their own: `table.*` builds placement tables and answers queries, `check.*` is the connectivity
  check (`check.py` also has `trace` to follow one net and `--why A B` to show how two names are joined).

## Limits

- Not DRC: no width or spacing rules. Not LVS: no devices. It stops what is plainly placed wrong or plainly connected wrong.
- Power nets are not in the NETS section of a DEF, so `--def` does not check them; use texts in the layout or list points yourself.
- Slanted paths are their box; polygons that cross themselves are not supported; at most 16 layers.
__TABLE_SH_END_OF_SKILL_MD__
}
MANIFEST='table.py 155818 6a99aa2c730458559cfb14dc03a7218e80a522cfb87a28ec5430a0dfdc9ac309
table.c 125877 5426d0e3779497adb4f933b631bfb384dcaee2e3e5eb1a24942d75a7dc4de6da
check.py 40192 e1c2e7b6519b6aab182d9d4c10ff8d91844bb21bdffc409044694221b9c5de79
check.c 43067 b877bda5cc6170562ff2bf2282fedf8128c4523182ae1763eb237631ddcd674c
verify.py 20101 21bd20dae30b8953c9de8672e45c4211d301309bc7f0af0cb8a49e56efc309ca
flow.py 7523 e24270d62563da4a719eb430eb55e54eba1f1eea9c517e8c23cefd6773652fca
view.py 21204 51c3978edcba977d87f349f381c29d65e6edbcd016569e02df275a6531e48727
SKILL.md 8097 c061787f76e8494119640acedbe59f63e9e1d483f8c04f0ae251fefafaf1fd7f'

if [ "${LIST:-0}" = 1 ]; then
  printf '%s\n' "$MANIFEST"; exit 0
fi
DIR=${DIR:-table-tools}
mkdir -p "$DIR"
write_all "$DIR"
bad=0
printf '%s\n' "$MANIFEST" | while read -r name size want; do
  got=$(sum_of "$DIR/$name")
  if [ "$got" = none ]; then echo "  $name  written (no checksum tool here, not checked)"
  elif [ "$got" = "$want" ]; then echo "  $name  ok"
  else echo "  $name  DAMAGED: checksum differs" >&2; exit 1; fi
done || bad=1
if [ "$bad" = 1 ]; then echo "table.sh: the files in $DIR are not what this script carries; nothing was compiled" >&2; exit 1; fi
if [ "$BUILD" = 0 ]; then echo "written to $DIR (not compiled)"; exit 0; fi
CC=
for c in cc gcc clang; do if command -v "$c" >/dev/null 2>&1; then CC=$c; break; fi; done
if [ -z "$CC" ]; then
  echo "no C compiler found: use the Python programs"
  echo "  python3 $DIR/table.py --help"
  echo "  python3 $DIR/check.py --help"
  echo "  python3 $DIR/verify.py overlap|connect|drcdiff ...      verdicts for a flow; read $DIR/SKILL.md"
  echo "  python3 $DIR/view.py LAYOUT_OR_DB OUT_DIR                a static page that shows where the cells are"
  exit 0
fi
build() {  # build OUT SOURCE : try the fullest variant first
  out=$1; src=$2; shift 2
  for flags in "$@"; do
    # shellcheck disable=SC2086
    if $CC -O2 -o "$DIR/$out.tmp" $(echo "$flags" | sed 's/|.*//') "$DIR/$src" $(echo "$flags" | sed 's/#.*//; s/.*|//') 2>/dev/null; then
      mv "$DIR/$out.tmp" "$DIR/$out"; echo "  $out  built ($(echo "$flags" | sed 's/.*#//'))"; return 0
    fi
  done
  rm -f "$DIR/$out.tmp"; echo "  $out  NOT built: $CC could not compile $src" >&2; return 1
}
ok=0
build table table.c "-DWITH_SQLITE|-lz -lpthread -lsqlite3#zlib, SQLite export" "|-lz -lpthread#zlib, no SQLite export" "-DNO_ZLIB|-lpthread#built-in inflate, no SQLite export" || ok=1
build check check.c "|-lz -lpthread#zlib" "-DNO_ZLIB|-lpthread#built-in inflate" || ok=1
if [ "$ok" = 1 ]; then echo "table.sh: some programs were not built; the Python programs in $DIR still work" >&2; exit 1; fi
echo "ready in $DIR:"
echo "  $DIR/table build LAYOUT OUT.odb [--shapes 68/20,69/20]      then: at / region / flat / shapes / export"
echo "  $DIR/check LAYOUT --metal M1=68/20 --metal M2=69/20 --via VIA1=68/44:M1:M2 --label 68/5=M1 --exact"
echo "  python3 $DIR/table.py --help      python3 $DIR/check.py --help"
echo "  python3 $DIR/verify.py overlap|connect|drcdiff ...      verdicts for a flow; read $DIR/SKILL.md"
echo "  python3 $DIR/view.py LAYOUT_OR_DB OUT_DIR                a static page that shows where the cells are"
