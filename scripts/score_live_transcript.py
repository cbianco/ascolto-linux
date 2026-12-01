#!/usr/bin/env python3
"""Score a live call's JSONL captions against hand-corrected reference text.

The live runtime writes `live-translation.jsonl` while a call runs:

  {"event":"live_translation_start", ...}
  {"event":"live_translation","channel":"MIC|SYS","start_s":..,"end_s":..,
   "turn":n,"text":"<source text>", ...}
  {"event":"refined","channel":"MIC|SYS","model":"<name>",
   "turns":[{"turn":n,"text":"<corrected text>"}]}

`live_translation` events are the drafts: the text field holds the source
speech. A `refined` event replaces the draft text of the turns it lists, and the
latest `refined` event for a turn wins; its `model` names the refiner so several
models can be scored side by side. Draft events may carry a `turn` id (their
channel's ordinal); without one the scorer numbers the channel's drafts in file
order, starting at 1.

A reference file is UTF-8 text with optional leading headers
`# channel: SYS|MIC` (default SYS), `# start_s: <float>` and
`# end_s: <float>` (default whole call); the remaining lines are the corrected
reference text. A caption belongs to a reference when its channel matches and
its midpoint lies inside [start_s, end_s].

Text is normalized with the shared corpus normalizer (NFKC, casefold, punctuation
to spaces) and Italian digit tokens 0-100 are then written as words, so "28" and
"ventotto" are the same token. WER is whitespace-word Levenshtein; totals are
micro-averaged over reference words, never averaged over references. A reference
channel with no captions in range scores as all deletions.

Usage:
  python3 scripts/score_live_transcript.py --jsonl live.jsonl --reference ref.txt
  python3 scripts/score_live_transcript.py --jsonl live.jsonl --reference a.txt \
      --reference b.txt --json
"""
import argparse
import json
import math
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from score_nemotron_eval import edit_counts, normalize  # noqa: E402

CHANNELS = ("SYS", "MIC")

# Italian cardinal words 0-19; 20-99 compose a tens word with a unit word and
# 100 is "cento".
_ONES = (
    "zero", "uno", "due", "tre", "quattro", "cinque", "sei", "sette", "otto", "nove",
    "dieci", "undici", "dodici", "tredici", "quattordici", "quindici", "sedici",
    "diciassette", "diciotto", "diciannove",
)
_TENS = {
    20: "venti", 30: "trenta", 40: "quaranta", 50: "cinquanta",
    60: "sessanta", 70: "settanta", 80: "ottanta", 90: "novanta",
}


def italian_numeral(token):
    """Translate a digit token 0-100 to its Italian word, else return None.

    Elision follows the standard spelling: venti+uno -> ventuno,
    venti+otto -> ventotto, and an accented final "tre" is written plain
    ("tre") because normalization removes accents from the reference too.
    """
    if not isinstance(token, str) or not token.isdigit():
        return None
    value = int(token)
    if value < 0 or value > 100:
        return None
    if value <= 19:
        return _ONES[value]
    if value == 100:
        return "cento"
    tens, unit = divmod(value, 10)
    word = _TENS[tens * 10]
    if unit == 0:
        return word
    if unit in (1, 8):
        word = word[:-1]
    return word + _ONES[unit]


def normalize_text(text):
    """Shared normalization followed by 0-100 numerals written as Italian words."""
    if not isinstance(text, str):
        text = ""
    return " ".join(italian_numeral(token) or token for token in normalize(text).split())


def _endpoint(value, name):
    try:
        number = float(value)
    except (TypeError, ValueError):
        raise ValueError("Invalid %s value: %r" % (name, value))
    if not math.isfinite(number) or number < 0:
        raise ValueError("Invalid %s value: %r" % (name, value))
    return number


def parse_reference(text, name=""):
    """Split a reference file into channel/time headers and its body text."""
    channel = "SYS"
    start_s = 0.0
    end_s = float("inf")
    body = []
    for line in text.splitlines():
        if line.lstrip().startswith("#"):
            key, _, value = line.lstrip()[1:].partition(":")
            key = key.strip().lower()
            value = value.strip()
            if key == "channel":
                channel = value.upper()
                if channel not in CHANNELS:
                    raise ValueError("Unknown reference channel: " + value)
            elif key == "start_s":
                start_s = _endpoint(value, key)
            elif key == "end_s":
                end_s = _endpoint(value, key)
            continue
        body.append(line)
    if end_s < start_s:
        raise ValueError("Reference end_s precedes start_s: " + name)
    return dict(name=name, channel=channel, start_s=start_s, end_s=end_s,
                text="\n".join(body))


def load_reference(path):
    path = Path(path)
    return parse_reference(path.read_text(encoding="utf-8"), str(path))


def load_events(path):
    events = []
    with Path(path).open(encoding="utf-8") as source:
        for number, line in enumerate(source, 1):
            if not line.strip():
                continue
            try:
                event = json.loads(line)
            except json.JSONDecodeError as error:
                raise ValueError("Invalid JSON at line %d: %s" % (number, error))
            if not isinstance(event, dict):
                raise ValueError("Expected a JSON object at line %d" % number)
            events.append(event)
    return events


def _channel_of(event):
    channel = event.get("channel")
    if isinstance(channel, str) and channel.upper() in CHANNELS:
        return channel.upper()
    return None


def collect_drafts(events):
    """Draft turns per channel: id, time range and source text, in file order."""
    drafts = {channel: [] for channel in CHANNELS}
    next_turn = {channel: 0 for channel in CHANNELS}
    for event in events:
        if event.get("event") != "live_translation":
            continue
        channel = _channel_of(event)
        text = event.get("text")
        if channel is None or not isinstance(text, str) or not text.strip():
            continue
        next_turn[channel] += 1
        turn = event.get("turn")
        if not isinstance(turn, int) or isinstance(turn, bool) or turn < 1:
            turn = next_turn[channel]
        next_turn[channel] = max(next_turn[channel], turn)
        try:
            start_s = float(event.get("start_s", 0.0))
            end_s = float(event.get("end_s", 0.0))
        except (TypeError, ValueError):
            continue
        drafts[channel].append(dict(turn=turn, start_s=start_s, end_s=end_s, text=text))
    return drafts


def collect_overrides(events):
    """Latest refinement per channel and turn: {channel or None: {turn: (model, text)}}."""
    overrides = {channel: {} for channel in CHANNELS}
    overrides[None] = {}
    for event in events:
        if event.get("event") != "refined":
            continue
        listed = event.get("turns")
        if not isinstance(listed, list):
            continue
        channel = _channel_of(event)
        model = event.get("model")
        model = model if isinstance(model, str) and model else "unspecified"
        for item in listed:
            if not isinstance(item, dict):
                continue
            turn = item.get("turn")
            text = item.get("text")
            if not isinstance(turn, int) or isinstance(turn, bool) or not isinstance(text, str):
                continue
            overrides[channel][turn] = (model, text)
    return overrides


def _override(overrides, channel, turn):
    for key in (channel, None):
        found = overrides[key].get(turn)
        if found is not None:
            return found
    return None


def _midpoint(turn):
    return (turn["start_s"] + turn["end_s"]) / 2 if turn["end_s"] >= turn["start_s"] \
        else turn["start_s"]


def select_turns(drafts, reference):
    channel = reference["channel"]
    return [turn for turn in drafts[channel]
            if reference["start_s"] <= _midpoint(turn) <= reference["end_s"]]


def measure(reference_text, hypothesis_text):
    expected = normalize_text(reference_text).split()
    actual = normalize_text(hypothesis_text).split()
    counts = edit_counts(expected, actual)
    return dict(reference_words=len(expected), hypothesis_words=len(actual),
                errors=counts["errors"], substitutions=counts["substitutions"],
                deletions=counts["deletions"], insertions=counts["insertions"],
                wer=counts["rate"])


def summarise(rows):
    totals = dict(references=len(rows), reference_words=0, hypothesis_words=0, errors=0,
                  substitutions=0, deletions=0, insertions=0, wer=None)
    for row in rows:
        for key in ("reference_words", "hypothesis_words", "errors", "substitutions",
                    "deletions", "insertions"):
            totals[key] += row[key]
    if totals["reference_words"]:
        totals["wer"] = totals["errors"] / totals["reference_words"]
    return totals


def score_reference(reference, drafts, overrides):
    selected = select_turns(drafts, reference)
    draft_text = " ".join(turn["text"] for turn in selected)
    per_turn = []
    models = []
    for turn in selected:
        found = _override(overrides, reference["channel"], turn["turn"])
        if found is None:
            per_turn.append(dict(model=None, text=turn["text"], draft=turn["text"]))
            continue
        model, text = found
        if model not in models:
            models.append(model)
        per_turn.append(dict(model=model, text=text, draft=turn["text"]))
    refined = []
    for model in models:
        # A model's row uses its own refinement where it owns the latest one and
        # the draft text everywhere else, so every row reads the whole call.
        text = " ".join(item["text"] if item["model"] == model else item["draft"]
                        for item in per_turn)
        refined.append(dict(model=model, text=text,
                            **measure(reference["text"], text)))
    if not refined:
        refined.append(dict(model=None, text=draft_text,
                            **measure(reference["text"], draft_text)))
    row = dict(reference=reference["name"], channel=reference["channel"],
               start_s=reference["start_s"],
               end_s=None if math.isinf(reference["end_s"]) else reference["end_s"],
               turns=len(selected), draft_text=draft_text,
               draft=measure(reference["text"], draft_text), refined=refined)
    return row


def score_call(jsonl_path, references):
    events = load_events(jsonl_path)
    drafts = collect_drafts(events)
    overrides = collect_overrides(events)
    rows = [score_reference(reference, drafts, overrides) for reference in references]
    totals = {}
    for channel in CHANNELS:
        channel_rows = [row for row in rows if row["channel"] == channel]
        if not channel_rows:
            continue
        block = dict(references=len(channel_rows),
                     draft=summarise([row["draft"] for row in channel_rows]),
                     refined=[])
        models = []
        for row in channel_rows:
            for entry in row["refined"]:
                if entry["model"] not in models:
                    models.append(entry["model"])
        for model in models:
            picked = [entry for row in channel_rows
                      for entry in row["refined"] if entry["model"] == model]
            block["refined"].append(dict(model=model, **summarise(picked)))
        totals[channel] = block
    return dict(schema_version=1, jsonl=str(jsonl_path),
                normalization="NFKC + casefold; apostrophes deleted; other punctuation/symbols "
                              "replaced by spaces; Italian numbers 0-100 written as words",
                estimates="WER = whitespace-word errors / reference words; totals are "
                          "micro-averaged over reference words",
                references=rows, totals=totals)


def _percentage(rate):
    return "n/a" if rate is None else "%.1f%%" % (rate * 100)


LABEL_WIDTH = 52


def _hypothesis_label(model):
    return "draft (no refinement)" if model is None else "refined:%s" % model


def _counts_line(label, counts):
    return "%-*s %8d %8d %8s %6d %4d %3d" % (
        LABEL_WIDTH, label, counts["reference_words"], counts["hypothesis_words"],
        _percentage(counts["wer"]), counts["substitutions"], counts["deletions"],
        counts["insertions"])


def _header(title):
    return "%-*s %8s %8s %8s %6s %4s %3s" % (
        LABEL_WIDTH, title, "ref", "hyp", "wer", "S", "D", "I")


def format_report(report):
    """One row per reference and hypothesis, then micro-averaged totals per channel."""
    lines = [_header("reference [channel] hypothesis")]
    for row in report["references"]:
        label = "%s [%s] %s" % (row["reference"], row["channel"], "draft")
        lines.append(_counts_line(label, row["draft"]))
        for entry in row["refined"]:
            lines.append(_counts_line("  " + _hypothesis_label(entry["model"]), entry))
    if not report["references"]:
        lines.append("(no references)")
    lines.append("")
    lines.append("Totals (micro-averaged over reference words)")
    lines.append(_header("channel hypothesis"))
    for channel in CHANNELS:
        block = report["totals"].get(channel)
        if not block:
            continue
        lines.append(_counts_line("%s draft" % channel, block["draft"]))
        for entry in block["refined"]:
            lines.append(_counts_line("%s %s" % (channel, _hypothesis_label(entry["model"])),
                                      entry))
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--jsonl", type=Path, required=True, help="Live JSONL artifact")
    parser.add_argument("--reference", type=Path, action="append", required=True,
                        help="Corrected reference text; repeat for more channels")
    parser.add_argument("--json", action="store_true", help="Print machine-readable output")
    args = parser.parse_args()
    report = score_call(args.jsonl, [load_reference(path) for path in args.reference])
    if args.json:
        print(json.dumps(report, indent=2, allow_nan=False))
    else:
        print(format_report(report))


if __name__ == "__main__":
    main()
