"""Reads the words in a screenshot: where each line is, and what it says.

PP-OCRv5 mobile, as two models: one finds lines of text, the other reads them.
Deterministic, like the rest of the analyzer: fixed thread count, fixed order,
nothing random.

The words go back to the server over the socket and nowhere else. Nothing here
logs, prints or keeps them, and what's raised never carries them. The server
decides from them whether the page is a social post, keeps only that, and
forgets the words. See NAS-ANALYSIS.md section 10.
"""
import cv2
import numpy as np
import onnxruntime as ort

# Bumped whenever the same screenshot would give different lines: a new model,
# a new size, a new rule. The server then reads its screenshots again. Apart
# from ANALYZER_VERSION, which has every photo and video analyzed again.
READER_VERSION = 1

# The picture's shorter side, in pixels, as the finder sees it. 512 is the size
# of the thumbnail the iPhones read; the larger one is a second look, asked for
# when the first saw part of a post but not whose. Larger still, and it would
# need half a gigabyte for the moment, of the container's two.
SIDE = 512
LARGE_SIDE = 768
# A page scrolled into one tall picture stops here rather than taking minutes.
MAX_LONG_SIDE = 4 * SIDE

# The finder: how sure a pixel must be to belong to a line, and a line to
# count. PP-OCR's own values, as are the reader's sizes below.
PIXEL_SCORE = 0.3
LINE_SCORE = 0.6
# The finder outlines the middle of a line. This grows it back to the letters.
UNCLIP = 1.5
MAX_LINES = 200

# The reader: lines are 48 pixels tall, a few at a time, like widths together.
LINE_HEIGHT = 48
LINE_MIN_WIDTH = 320
LINE_MAX_WIDTH = 3200
BATCH = 6
# A line it's less sure of than this is noise: an icon, a picture's texture.
WORD_SCORE = 0.5
MAX_LINE_CHARACTERS = 500

_MEAN = np.array([0.485, 0.456, 0.406], dtype=np.float32)
_STD = np.array([0.229, 0.224, 0.225], dtype=np.float32)


def box_for(width, height, large):
    """The size to fit a picture into before it's read."""
    side = LARGE_SIDE if large else SIDE
    scale = side / float(min(width, height))
    longest = min(MAX_LONG_SIDE, max(width, height) * scale)
    # Only the longer side is ever cut short, and then both shrink together.
    return (int(round(longest)), side) if width > height else (side, int(round(longest)))


def characters(path):
    """The reader's alphabet, in the order its answers count in, from the
    settings file it was published with. Read by hand: it's a plain list, and
    not worth a YAML parser in an image that opens strangers' files."""
    found = []
    inside = False
    with open(path, encoding="utf-8") as f:
        for line in f:
            if line.startswith("  character_dict:"):
                inside = True
            elif inside:
                if not line.startswith("  - "):
                    break
                value = line[4:].rstrip("\n")
                if value == "''''":
                    value = "'"
                elif len(value) >= 3 and value[0] == value[-1] and value[0] in "'\"":
                    value = value[1:-1].replace("\\\\", "\\")
                found.append(value)
    return found


class TextReader:
    def __init__(self, detector, reader, alphabet, options):
        providers = ["CPUExecutionProvider"]
        self.detector = ort.InferenceSession(detector, options, providers=providers)
        self.reader = ort.InferenceSession(reader, options, providers=providers)
        self.detector_input = self.detector.get_inputs()[0].name
        self.reader_input = self.reader.get_inputs()[0].name
        # Nothing, then the alphabet, then a space.
        self.alphabet = [""] + characters(alphabet) + [" "]
        classes = self.reader.get_outputs()[0].shape[-1]
        if isinstance(classes, int) and classes != len(self.alphabet):
            raise SystemExit("the text reader's alphabet does not fit its model")

    def read(self, rgb):
        """Every line in the picture: its text, and x, y, width and height as
        fractions of the picture from its top left."""
        bgr = cv2.cvtColor(rgb, cv2.COLOR_RGB2BGR)
        height, width = bgr.shape[:2]
        boxes = self._find(bgr)
        # Like widths together, so little of a batch is padding.
        boxes.sort(key=lambda b: ((b[2] - b[0]) / (b[3] - b[1]), b))
        lines = []
        for start in range(0, len(boxes), BATCH):
            group = boxes[start:start + BATCH]
            for (x0, y0, x1, y1), text in zip(group, self._words(bgr, group)):
                if not text:
                    continue
                # The room the finder leaves around a line, taken back off its
                # top and bottom: the server compares heights to tell a row.
                margin = (y1 - y0) * 0.2
                lines.append({
                    "text": text[:MAX_LINE_CHARACTERS],
                    "box": [
                        round(x0 / width, 6), round((y0 + margin) / height, 6),
                        round((x1 - x0) / width, 6), round((y1 - y0 - 2 * margin) / height, 6),
                    ],
                })
        lines.sort(key=lambda line: (line["box"][1], line["box"][0]))
        return lines

    def _find(self, bgr):
        height, width = bgr.shape[:2]
        # The model halves its picture five times over.
        w, h = (max(32, int(round(v / 32.0)) * 32) for v in (width, height))
        x = cv2.resize(bgr, (w, h), interpolation=cv2.INTER_LINEAR).astype(np.float32) / np.float32(255)
        x = ((x - _MEAN) / _STD).transpose(2, 0, 1)[None]
        score = self.detector.run(None, {self.detector_input: np.ascontiguousarray(x)})[0][0, 0]
        outlines, _ = cv2.findContours(
            (score > PIXEL_SCORE).astype(np.uint8), cv2.RETR_LIST, cv2.CHAIN_APPROX_SIMPLE
        )
        found = []
        for outline in outlines:
            bx, by, bw, bh = cv2.boundingRect(outline)
            if min(bw, bh) < 3:
                continue
            mask = np.zeros((bh, bw), np.uint8)
            cv2.fillPoly(mask, [outline - [bx, by]], 1)
            sure = cv2.mean(score[by:by + bh, bx:bx + bw], mask)[0]
            if sure < LINE_SCORE:
                continue
            grow = bw * bh * UNCLIP / (2.0 * (bw + bh))
            x0 = max(0.0, (bx - grow) * width / w)
            y0 = max(0.0, (by - grow) * height / h)
            x1 = min(float(width), (bx + bw + grow) * width / w)
            y1 = min(float(height), (by + bh + grow) * height / h)
            if x1 - x0 >= 2 and y1 - y0 >= 2:
                found.append((sure, (x0, y0, x1, y1)))
        found.sort(key=lambda item: (-round(item[0], 5), item[1]))
        return [box for _, box in found[:MAX_LINES]]

    def _words(self, bgr, boxes):
        crops = [
            bgr[int(y0):int(np.ceil(y1)), int(x0):int(np.ceil(x1))] for x0, y0, x1, y1 in boxes
        ]
        widths = [
            min(LINE_MAX_WIDTH, max(8, int(np.ceil(LINE_HEIGHT * c.shape[1] / float(c.shape[0])))))
            for c in crops
        ]
        batch = np.zeros((len(crops), 3, LINE_HEIGHT, max(LINE_MIN_WIDTH, max(widths))), np.float32)
        for i, (crop, width) in enumerate(zip(crops, widths)):
            line = cv2.resize(crop, (width, LINE_HEIGHT)).astype(np.float32) / np.float32(255)
            batch[i, :, :, :width] = ((line - np.float32(0.5)) / np.float32(0.5)).transpose(2, 0, 1)
        answers = self.reader.run(None, {self.reader_input: batch})[0]
        best, sure = answers.argmax(2), answers.max(2)
        texts = []
        for row, score in zip(best, sure):
            # Each step names a character or nothing; one that repeats is one
            # character seen twice.
            keep = (row > 0) & np.concatenate(([True], row[1:] != row[:-1]))
            if not keep.any() or float(score[keep].mean()) < WORD_SCORE:
                texts.append("")
            else:
                texts.append("".join(self.alphabet[i] for i in row[keep]).strip())
        return texts
