#!/usr/bin/env python3
"""Do a new set of the analyzer's libraries give the same answers, as fast?

Before a change to Analyzer/requirements.lock or the Python version ships, run
this on the NAS's own CPU (a J4125, no AVX), once with the old lock and once
with the new, over real photos with faces. See NAS-ANALYSIS.md section 8 for
the whole procedure. If decoded pixels, scene vectors and face templates all
match (cosine 0.9999 or better), the update needs no ANALYZER_VERSION bump.

Runs the analyzer's own code paths (analyzer.core: _photo, Analyzer._faces,
Analyzer._scene) over a folder of photos and records what they produce and how
long each step takes. Run it once in each venv (old lock, new lock), then
compare the two JSON files.

  # 1. measure (use the venv's python; set nothing else):
  VENV/bin/python compare_library_sets.py run \
      --analyzer-dir  <repo>/Analyzer \
      --models        <dir holding the three .onnx files> \
      --manifest      <repo>/Analyzer/models.json \
      --out           old.json \
      PHOTOS_DIR [MORE_DIRS_OR_FILES ...]

  # 2. compare (either venv's python; needs only numpy):
  VENV/bin/python compare_library_sets.py compare old.json new.json [--out compare.json]

Options for `run`:
  --threads N      ANALYZER_THREADS (default 2, as in the image)
  --repeat N       timed passes per photo; the median is kept (default 3)
  --limit N        stop after N photos
  --low-score S    YuNet score threshold for the second face pass (default 0.3).
                   Faces found below the analyzer's 0.8 are run through SFace
                   too, so templates can be compared even where few faces are
                   confident. Runtime drift only; not a detection-quality test.
  --no-pixels      don't save decoded pixels (then pixel diff is skipped)

Files are recognized by content (Pillow's format sniffing, restricted to the
analyzer's own PHOTO_FORMATS), not by extension; videos and everything else
are skipped. The photos are only read. Decoded pixels go next to the JSON in
<out>.pixels/ (uint8 .npy, up to ~5 MB per photo; delete when done).

The JSON holds face templates, which are biometric data (NAS-ANALYSIS.md
section 6). Run it on the NAS, keep its output in a folder only you can read,
never copy it off, and delete it once compared. The comparison holds only
statistics.

Needs only the analyzer's own libraries (numpy, Pillow, pillow-heif, OpenCV,
ONNX Runtime). ORT_DISABLE_TELEMETRY is set before anything is imported.
"""
import os

os.environ["ORT_DISABLE_TELEMETRY"] = "1"  # before any import of onnxruntime

import argparse
import base64
import hashlib
import json
import platform
import statistics
import sys
import time


def b64(a):
    import numpy as np
    return base64.b64encode(np.ascontiguousarray(a, dtype=np.float32).tobytes()).decode()


def unb64(s):
    import numpy as np
    return np.frombuffer(base64.b64decode(s), dtype=np.float32)


def gather(paths, core):
    from PIL import Image
    seen, out = set(), []
    for root in paths:
        if os.path.isfile(root):
            candidates = [root]
        else:
            candidates = []
            for d, _, files in os.walk(root):
                for f in sorted(files):
                    if not f.startswith("."):
                        candidates.append(os.path.join(d, f))
        for p in sorted(candidates):
            real = os.path.realpath(p)
            if real in seen or not os.path.isfile(real) or os.path.getsize(real) < 2048:
                continue
            try:
                with Image.open(real, formats=core._OPENABLE) as im:
                    fmt = im.format
            except Exception:
                continue
            seen.add(real)
            out.append((real, fmt))
    return out


def run(args):
    os.environ["ANALYZER_THREADS"] = str(args.threads)
    os.environ["ANALYZER_MODELS"] = args.models
    os.environ["ANALYZER_MANIFEST"] = args.manifest
    sys.path.insert(0, args.analyzer_dir)
    import cv2
    import numpy as np
    import onnxruntime as ort
    import PIL
    import pillow_heif
    from analyzer import core

    versions = {
        "numpy": np.__version__, "onnxruntime": ort.__version__, "opencv": cv2.__version__,
        "pillow": PIL.__version__, "pillow_heif": pillow_heif.__version__,
        "libheif": pillow_heif.libheif_version(), "python": platform.python_version(),
        "platform": platform.platform(), "machine": platform.machine(),
        "threads": core.THREADS,
    }
    print("measuring with", json.dumps(versions), flush=True)

    # The roots only gate requests that arrive over the socket; this calls
    # the decode and model steps directly.
    analyzer = core.Analyzer(args.models, args.manifest, [os.getcwd()])
    photos = gather(args.paths, core)
    if args.limit:
        photos = photos[: args.limit]
    print("%d photos" % len(photos), flush=True)

    pixel_dir = args.out + ".pixels"
    if not args.no_pixels:
        os.makedirs(pixel_dir, exist_ok=True)

    def low_faces(bgr):
        """Every YuNet detection at the low threshold, each through SFace."""
        height, width = bgr.shape[:2]
        det = analyzer.detector
        det.setScoreThreshold(args.low_score)
        det.setInputSize((width, height))
        _, found = det.detect(bgr)
        det.setScoreThreshold(core.FACE_SCORE)
        rows = []
        if found is None:
            return rows
        for row in sorted(found.tolist(), key=lambda r: (-round(r[14], 5), round(r[1], 2), round(r[0], 2))):
            if min(row[2], row[3]) < core.MIN_FACE_PX or len(rows) >= core.MAX_FACES_PER_FRAME:
                continue
            aligned = analyzer.recognizer.alignCrop(bgr, np.asarray(row, dtype=np.float32))
            feat = analyzer.recognizer.feature(aligned).astype(np.float32).ravel()
            rows.append({"box": [round(v, 3) for v in row[:4]], "score": round(row[14], 6), "embedding": b64(feat)})
        return rows

    # Warm-up on the first photo: model load, allocator and thread-pool start-up.
    if photos:
        rgb = core._photo(photos[0][0])
        analyzer._scene(rgb)
        analyzer._faces(cv2.cvtColor(rgb, cv2.COLOR_RGB2BGR))

    results = []
    t_start = time.perf_counter()
    for i, (path, fmt) in enumerate(photos):
        rec = {"path": path, "name": os.path.basename(path), "format": fmt,
               "bytes": os.path.getsize(path)}
        try:
            decode, faces_t, scene_t = [], [], []
            for _ in range(args.repeat):
                t0 = time.perf_counter()
                rgb = core._photo(path)
                t1 = time.perf_counter()
                bgr = cv2.cvtColor(rgb, cv2.COLOR_RGB2BGR)
                found = analyzer._faces(bgr)
                t2 = time.perf_counter()
                scene = analyzer._scene(rgb)
                t3 = time.perf_counter()
                decode.append(t1 - t0)
                faces_t.append(t2 - t1)
                scene_t.append(t3 - t2)
            rec["width"], rec["height"] = int(rgb.shape[1]), int(rgb.shape[0])
            rec["pixels_sha256"] = hashlib.sha256(rgb.tobytes()).hexdigest()
            if not args.no_pixels:
                np.save(os.path.join(pixel_dir, "%05d.npy" % i), rgb)
            rec["scene"] = b64(scene)
            rec["faces"] = [{"box": f["box"], "score": f["score"], "size": f["size"], "embedding": f["embedding"]}
                            for f in found]
            rec["faces_low"] = low_faces(bgr)
            rec["ms"] = {
                "decode": round(statistics.median(decode) * 1000, 2),
                "faces": round(statistics.median(faces_t) * 1000, 2),
                "scene": round(statistics.median(scene_t) * 1000, 2),
            }
            rec["ms"]["total"] = round(sum(rec["ms"].values()), 2)
        except core.Rejected as e:
            rec["error"] = str(e)
        results.append(rec)
        if (i + 1) % 10 == 0 or i + 1 == len(photos):
            print("  %d/%d  %.0f s" % (i + 1, len(photos), time.perf_counter() - t_start), flush=True)

    ok = [r for r in results if "error" not in r]
    summary = {k: round(statistics.median(r["ms"][k] for r in ok), 2) for k in ("decode", "faces", "scene", "total")} if ok else {}
    print("median ms per photo:", json.dumps(summary), flush=True)
    with open(args.out, "w") as f:
        json.dump({"versions": versions, "args": {"repeat": args.repeat, "low_score": args.low_score},
                   "median_ms": summary, "photos": results}, f)
    print("wrote", args.out)


# ---------------------------------------------------------------- compare

def iou(a, b):
    ax0, ay0, ax1, ay1 = a[0], a[1], a[0] + a[2], a[1] + a[3]
    bx0, by0, bx1, by1 = b[0], b[1], b[0] + b[2], b[1] + b[3]
    iw, ih = max(0.0, min(ax1, bx1) - max(ax0, bx0)), max(0.0, min(ay1, by1) - max(ay0, by0))
    inter = iw * ih
    union = a[2] * a[3] + b[2] * b[3] - inter
    return inter / union if union > 0 else 0.0


def cos(a, b):
    import numpy as np
    return float(np.dot(a, b) / (np.linalg.norm(a) * np.linalg.norm(b)))


def match_faces(fa, fb):
    """Greedy by IoU, best first. Returns (pairs, unmatched_a, unmatched_b)."""
    cands = sorted(((iou(a["box"], b["box"]), i, j) for i, a in enumerate(fa) for j, b in enumerate(fb)), reverse=True)
    ua, ub, pairs = set(range(len(fa))), set(range(len(fb))), []
    for v, i, j in cands:
        if v < 0.3:
            break
        if i in ua and j in ub:
            ua.discard(i); ub.discard(j); pairs.append((v, fa[i], fb[j]))
    return pairs, len(ua), len(ub)


def stats(values):
    import numpy as np
    if not values:
        return None
    v = np.asarray(values, dtype=np.float64)
    return {"n": int(v.size), "min": float(v.min()), "median": float(np.median(v)), "max": float(v.max())}


def compare(args):
    import numpy as np
    A, B = json.load(open(args.old)), json.load(open(args.new))
    pa = {p["path"]: p for p in A["photos"] if "error" not in p}
    pb = {p["path"]: p for p in B["photos"] if "error" not in p}
    common = [k for k in pa if k in pb]
    out = {"old": A["versions"], "new": B["versions"], "photos_compared": len(common),
           "only_in_old": len(pa) - len(common), "only_in_new": len(pb) - len(common)}

    # pixels
    pix = {}
    for k in common:
        a, b = pa[k], pb[k]
        fmt = "HEIF" if a["format"] == "HEIF" else ("JPEG" if a["format"] in ("JPEG", "MPO") else a["format"])
        g = pix.setdefault(fmt, {"n": 0, "identical": 0, "shape_mismatch": 0, "max_abs_diff": 0, "mean_abs_diff_max": 0.0})
        g["n"] += 1
        if (a["width"], a["height"]) != (b["width"], b["height"]):
            g["shape_mismatch"] += 1
            continue
        if a["pixels_sha256"] == b["pixels_sha256"]:
            g["identical"] += 1
            continue
        da = os.path.join(args.old + ".pixels", "%05d.npy" % A["photos"].index(a))
        db = os.path.join(args.new + ".pixels", "%05d.npy" % B["photos"].index(b))
        if os.path.exists(da) and os.path.exists(db):
            d = np.abs(np.load(da).astype(np.int16) - np.load(db).astype(np.int16))
            g["max_abs_diff"] = max(g["max_abs_diff"], int(d.max()))
            g["mean_abs_diff_max"] = max(g["mean_abs_diff_max"], float(d.mean()))
    out["pixels"] = pix

    # scene vectors
    sc = [cos(unb64(pa[k]["scene"]), unb64(pb[k]["scene"])) for k in common]
    out["scene_cosine"] = stats(sc)
    out["scene_cosine_below_0.9999"] = int(sum(1 for c in sc if c < 0.9999))

    # faces
    for key, label in (("faces", "faces_at_0.8"), ("faces_low", "faces_low_threshold")):
        count_same = 0
        ious, scores, embs = [], [], []
        total_a = total_b = unmatched_a = unmatched_b = 0
        for k in common:
            fa, fb = pa[k][key], pb[k][key]
            total_a += len(fa); total_b += len(fb)
            count_same += int(len(fa) == len(fb))
            pairs, ua, ub = match_faces(fa, fb)
            unmatched_a += ua; unmatched_b += ub
            for v, x, y in pairs:
                ious.append(v)
                scores.append(abs(x["score"] - y["score"]))
                embs.append(cos(unb64(x["embedding"]), unb64(y["embedding"])))
        out[label] = {"faces_old": total_a, "faces_new": total_b, "photos_same_count": count_same,
                      "unmatched_old": unmatched_a, "unmatched_new": unmatched_b,
                      "box_iou": stats(ious), "abs_score_diff": stats(scores), "template_cosine": stats(embs)}

    # timings (median over photos of per-photo medians)
    t = {}
    for step in ("decode", "faces", "scene", "total"):
        ma = statistics.median(pa[k]["ms"][step] for k in common)
        mb = statistics.median(pb[k]["ms"][step] for k in common)
        t[step] = {"old_ms": round(ma, 2), "new_ms": round(mb, 2), "ratio_new_over_old": round(mb / ma, 3) if ma else None}
    out["timing_median_ms"] = t
    out["timing_sum_s"] = {"old": round(sum(pa[k]["ms"]["total"] for k in common) / 1000, 2),
                           "new": round(sum(pb[k]["ms"]["total"] for k in common) / 1000, 2)}
    print(json.dumps(out, indent=2))
    if args.out:
        with open(args.out, "w") as f:
            json.dump(out, f, indent=2)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("run")
    r.add_argument("--analyzer-dir", required=True)
    r.add_argument("--models", required=True)
    r.add_argument("--manifest", required=True)
    r.add_argument("--out", required=True)
    r.add_argument("--threads", type=int, default=2)
    r.add_argument("--repeat", type=int, default=3)
    r.add_argument("--limit", type=int, default=0)
    r.add_argument("--low-score", type=float, default=0.3)
    r.add_argument("--no-pixels", action="store_true")
    r.add_argument("paths", nargs="+")
    c = sub.add_parser("compare")
    c.add_argument("old")
    c.add_argument("new")
    c.add_argument("--out")
    args = ap.parse_args()
    run(args) if args.cmd == "run" else compare(args)


if __name__ == "__main__":
    main()
