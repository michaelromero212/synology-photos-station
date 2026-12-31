"""Proves an analyzer build works before it ships.

    python -m analyzer.selftest

Checks:
- the models match their pinned hashes;
- photos decode (a HEIC with an iOS 18 HDR gain map, a rotated JPEG, a PNG
  with transparency, a JPEG cut short), and so do videos;
- the words in a screenshot are read, and where they are;
- the same file gives the same bytes twice;
- paths outside the allowed roots are refused.

With SELFTEST_REQUIRE_NO_NETWORK=1 (CI runs it under `--network none`) it also
checks that nothing outside the container can be reached. Every picture and
clip it uses is made here, from gradients. Exits non-zero on any failure.
"""
import base64
import json
import os
import shutil
import socket
import sys
import tempfile
import time

# A home of its own, so anything a library writes there can be seen: ONNX
# Runtime's telemetry, when it runs, keeps a store under the home folder.
_HOME = tempfile.mkdtemp(prefix="analyzer-selftest-home-")
os.environ["HOME"] = _HOME
os.environ["XDG_CACHE_HOME"] = os.path.join(_HOME, ".cache")

import av  # noqa: E402
import numpy as np  # noqa: E402
from PIL import Image, ImageDraw, ImageFont  # noqa: E402

from . import core  # noqa: E402

FIXTURE = os.path.abspath(os.environ.get("ANALYZER_FIXTURE", "/opt/analyzer/fixtures/hdr-gain-map.heic"))
failures = []


def check(name, condition, detail=""):
    print(("  ok    " if condition else "  FAIL  ") + name + (("  (" + detail + ")") if detail and not condition else ""))
    if not condition:
        failures.append(name)


def floats(b64, count):
    data = base64.b64decode(b64)
    values = np.frombuffer(data, dtype="<f4")
    return values if values.size == count else None


def check_frames(name, result, expect_frames=None):
    frames = result["frames"]
    if expect_frames is not None:
        check(name + ": frame count", len(frames) == expect_frames, "%d frames" % len(frames))
    for index, frame in enumerate(frames):
        scene = floats(frame["scene"], 768)
        check("%s: frame %d scene is 768 finite numbers" % (name, index),
              scene is not None and bool(np.all(np.isfinite(scene))) and float(np.linalg.norm(scene)) > 0)
        for face in frame["faces"]:
            embedding = floats(face["embedding"], 128)
            check("%s: face embedding is 128 finite numbers" % name,
                  embedding is not None and bool(np.all(np.isfinite(embedding))))


def gradient(width, height):
    yy, xx = np.mgrid[0:height, 0:width]
    return np.stack([
        (xx * 255 // max(1, width - 1)),
        (yy * 255 // max(1, height - 1)),
        ((xx + yy) * 127 // max(1, width + height - 2)),
    ], axis=-1).astype(np.uint8)


SCREEN = [(300, "Post your reply"), (900, "1,204 Reposts"), (1800, "Sample Person")]


def make_screenshot(path):
    """Three lines on a page the size of an iPhone's, in Pillow's own font."""
    page = Image.new("RGB", (1179, 2556), (255, 255, 255))
    draw = ImageDraw.Draw(page)
    font = ImageFont.load_default(56)
    for y, words in SCREEN:
        draw.text((90, y), words, font=font, fill=(20, 20, 20))
    page.save(path)


def make_video(path, seconds=12, fps=10):
    for codec in ("mpeg4", "mjpeg"):
        try:
            with av.open(path, "w") as out:
                stream = out.add_stream(codec, rate=fps)
                stream.width, stream.height, stream.pix_fmt = 320, 240, "yuv420p" if codec == "mpeg4" else "yuvj420p"
                stream.gop_size = fps  # a keyframe every second, like an iPhone
                for i in range(seconds * fps):
                    picture = np.roll(gradient(320, 240), i * 3, axis=1)
                    for packet in stream.encode(av.VideoFrame.from_ndarray(picture, format="rgb24")):
                        out.mux(packet)
                for packet in stream.encode():
                    out.mux(packet)
            return codec
        except (av.error.FFmpegError, ValueError):
            continue
    raise SystemExit("no video encoder in this PyAV build to make a test clip with")


def network_reachable():
    try:
        with socket.create_connection(("1.1.1.1", 443), timeout=2):
            return True
    except OSError:
        return False


def main():
    work = tempfile.mkdtemp(prefix="analyzer-selftest-")
    try:
        roots = [work, os.path.dirname(FIXTURE)]
        started = time.perf_counter()
        analyzer = core.Analyzer(
            os.environ.get("ANALYZER_MODELS", "/opt/analyzer/models"),
            os.environ.get("ANALYZER_MANIFEST", "/opt/analyzer/models.json"),
            roots,
        )
        print("models verified and loaded in %.1f s" % (time.perf_counter() - started))
        print(json.dumps(analyzer.health()))

        if os.environ.get("SELFTEST_REQUIRE_NO_NETWORK") == "1":
            names = sorted(name for _, name in socket.if_nameindex())
            check("no network interface but loopback", names == ["lo"], ", ".join(names))
            check("the internet is unreachable", not network_reachable())

        if os.path.exists(FIXTURE):
            heic = analyzer.analyze(FIXTURE, "photo")
            check_frames("HEIC with an HDR gain map", heic, 1)
            again = analyzer.analyze(FIXTURE, "photo")
            heic.pop("timings")
            again.pop("timings")
            check("the same HEIC gives the same bytes twice",
                  json.dumps(heic, sort_keys=True) == json.dumps(again, sort_keys=True))
        else:
            check("HEIC fixture present", os.environ.get("SELFTEST_REQUIRE_FIXTURE") != "1", FIXTURE)

        # A sideways JPEG: EXIF orientation 6 means "turn clockwise to view".
        jpeg = os.path.join(work, "rotated.jpg")
        exif = Image.Exif()
        exif[0x0112] = 6
        Image.fromarray(gradient(2400, 1600)).save(jpeg, quality=90, exif=exif.tobytes())
        rotated = analyzer.analyze(jpeg, "photo")
        check_frames("rotated JPEG", rotated, 1)
        frame = rotated["frames"][0]
        check("EXIF orientation is applied", (frame["width"], frame["height"]) == (853, 1280),
              "%dx%d" % (frame["width"], frame["height"]))

        png = os.path.join(work, "transparent.png")
        rgba = np.dstack([gradient(640, 480), np.full((480, 640), 128, dtype=np.uint8)])
        Image.fromarray(rgba, "RGBA").save(png)
        check_frames("PNG with transparency", analyzer.analyze(png, "photo"), 1)

        # A JPEG whose second half is zeros, as an old copy's tail can be. It's
        # read as far as it goes, as vips and the phones read it, not refused.
        cut = os.path.join(work, "cut-short.jpg")
        with open(jpeg, "rb") as f:
            whole = f.read()
        with open(cut, "wb") as f:
            f.write(whole[: len(whole) // 2] + bytes(len(whole) - len(whole) // 2))
        try:
            check_frames("JPEG cut short", analyzer.analyze(cut, "photo"), 1)
        except core.Rejected as r:
            check("JPEG cut short is read as far as it goes", False, r.code)

        screen = os.path.join(work, "screenshot.png")
        make_screenshot(screen)
        read = analyzer.read(screen)
        found = [line["text"] for line in read["lines"]]
        check("a screenshot's words are read", found == [words for _, words in SCREEN], repr(found))
        check("and each is where it was", len(found) == len(SCREEN) and all(
            abs(line["box"][1] * 2556 - y) < 40 and abs(line["box"][0] * 1179 - 90) < 40
            for line, (y, _) in zip(read["lines"], SCREEN)))
        again = analyzer.read(screen)
        check("the same screenshot gives the same lines twice", read["lines"] == again["lines"])
        larger = [line["text"] for line in analyzer.read(screen, large=True)["lines"]]
        check("a second, larger look reads it too", larger == found, repr(larger))
        blank = os.path.join(work, "blank.png")
        Image.new("RGB", (1179, 2556), (240, 240, 240)).save(blank)
        check("a page with no words has none", analyzer.read(blank)["lines"] == [])
        check("reading leaves the analysis models as they were",
              sorted(analyzer.health()["models"]) == ["face-detector", "face-recognizer", "scene"])

        clip = os.path.join(work, "clip.mp4")
        codec = make_video(clip)
        started = time.perf_counter()
        video = analyzer.analyze(clip, "video")
        check_frames("12 s %s clip" % codec, video, 3)
        times = [f["ms"] for f in video["frames"]]
        check("frames are in time order", times == sorted(times), str(times))
        again = analyzer.analyze(clip, "video")
        video.pop("timings")
        again.pop("timings")
        check("the same clip gives the same bytes twice",
              json.dumps(video, sort_keys=True) == json.dumps(again, sort_keys=True))
        print("video analyzed twice in %.2f s" % (time.perf_counter() - started))

        def rejected(path, kind="photo"):
            try:
                analyzer.analyze(path, kind)
            except core.Rejected as r:
                return r.code
            return None

        outside = tempfile.mkdtemp(prefix="analyzer-outside-")
        try:
            secret = os.path.join(outside, "secret.jpg")
            shutil.copy(jpeg, secret)
            link = os.path.join(work, "link.jpg")
            os.symlink(secret, link)
            check("a file outside the roots is refused", rejected(secret) == "outside-roots")
            check("a symlink out of the roots is refused", rejected(link) == "outside-roots")
            try:
                analyzer.read(link)
                refused = None
            except core.Rejected as r:
                refused = r.code
            check("for reading as well", refused == "outside-roots")
        finally:
            shutil.rmtree(outside, ignore_errors=True)
        check("a relative path is refused", rejected("rotated.jpg") == "bad-request")
        check("a directory is refused", rejected(work) == "not-a-file")
        check("a missing file is reported", rejected(os.path.join(work, "nope.jpg")) == "not-found")
        junk = os.path.join(work, "junk.jpg")
        with open(junk, "wb") as f:
            f.write(b"not an image at all" * 100)
        check("a file that isn't an image is unsupported", rejected(junk) == "unsupported")
        check("a file that isn't a video is unsupported", rejected(junk, "video") == "unsupported")
        check("an unknown kind is refused", rejected(jpeg, "audio") == "bad-request")
    finally:
        shutil.rmtree(work, ignore_errors=True)

    left = sorted(
        os.path.relpath(os.path.join(d, n), _HOME)
        for d, dirs, files in os.walk(_HOME) for n in dirs + files
        if any(k in n.lower() for k in ("microsoft", "onnxruntime", "telemetry", "1ds"))
    )
    check("ONNX Runtime keeps no telemetry", not left, ", ".join(left))
    shutil.rmtree(_HOME, ignore_errors=True)

    if failures:
        print("selftest FAILED: %d check(s)" % len(failures))
        sys.exit(1)
    print("selftest ok")


if __name__ == "__main__":
    main()
