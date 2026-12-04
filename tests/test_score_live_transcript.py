"""Fixtures for the live transcript scorer: numerals, turn selection, totals."""
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


def module(name):
    specification = importlib.util.spec_from_file_location(
        name, ROOT / "scripts" / (name + ".py"))
    loaded = importlib.util.module_from_spec(specification)
    specification.loader.exec_module(loaded)
    return loaded


scorer = module("score_live_transcript")


def caption(channel, start_s, end_s, text, turn=None):
    event = dict(event="live_translation", provisional=True, channel=channel,
                 start_s=start_s, end_s=end_s, text=text)
    if turn is not None:
        event["turn"] = turn
    return event


def refined(turns, model, channel=None):
    event = dict(event="refined", turns=[dict(turn=turn, text=text) for turn, text in turns],
                 model=model)
    if channel is not None:
        event["channel"] = channel
    return event


class Numerals(unittest.TestCase):
    def test_italian_cardinals(self):
        expected = {0: "zero", 1: "uno", 16: "sedici", 17: "diciassette", 21: "ventuno",
                    28: "ventotto", 33: "trentatré", 99: "novantanove", 100: "cento"}
        for number, word in expected.items():
            self.assertEqual(scorer.italian_numeral(str(number)), word, number)

    def test_accented_compounds_agree_in_both_directions(self):
        for number, word in (("3", "tre"), ("13", "tredici"), ("23", "ventitré"),
                             ("33", "trentatré"), ("93", "novantatré")):
            self.assertEqual(scorer.measure(number, word)["errors"], 0)
            self.assertEqual(scorer.measure(word, number)["errors"], 0)
        self.assertEqual(scorer.measure("è", "e")["errors"], 1)

    def test_out_of_range_and_non_digits_are_untouched(self):
        self.assertIsNone(scorer.italian_numeral("101"))
        self.assertIsNone(scorer.italian_numeral("venti"))
        self.assertIsNone(scorer.italian_numeral("-3"))

    def test_normalization_writes_digits_as_words(self):
        self.assertEqual(scorer.normalize_text("Ho 28 mele, 3 pere e 21 noci."),
                         "ho ventotto mele tre pere e ventuno noci")
        self.assertEqual(scorer.normalize_text("centro 100 per cento"), "centro cento per cento")


class LiveTranscript(unittest.TestCase):
    def write(self, events, reference):
        directory = tempfile.mkdtemp()
        jsonl = Path(directory) / "live-translation.jsonl"
        jsonl.write_text("\n".join(json.dumps(event) for event in events) + "\n")
        reference_path = Path(directory) / "reference.txt"
        reference_path.write_text(reference, encoding="utf-8")
        return jsonl, scorer.load_reference(reference_path)

    def test_draft_concatenates_captions_of_one_channel_in_order(self):
        events = [caption("SYS", 0.0, 2.0, "buongiorno a tutti"),
                  caption("MIC", 2.0, 4.0, "ciao come va"),
                  caption("SYS", 4.0, 6.0, "tutto bene grazie")]
        jsonl, reference = self.write(events, "# channel: SYS\nbuongiorno a tutti tutto bene grazie\n")
        report = scorer.score_call(jsonl, [reference])
        row = report["references"][0]
        self.assertEqual(row["draft_text"], "buongiorno a tutti tutto bene grazie")
        self.assertEqual(row["draft"]["errors"], 0)
        self.assertEqual(row["turns"], 2)

    def test_time_range_filters_by_caption_midpoint(self):
        events = [caption("SYS", 0.0, 2.0, "prima"),
                  caption("SYS", 8.0, 10.0, "dentro"),
                  caption("SYS", 19.0, 21.0, "dopo")]
        # A 8-12 s window: "prima" midpoint 1, "dentro" midpoint 9, "dopo" 20.
        jsonl, reference = self.write(events, "# start_s: 8\n# end_s: 12\ndentro\n")
        report = scorer.score_call(jsonl, [reference])
        self.assertEqual(report["references"][0]["draft_text"], "dentro")
        self.assertEqual(report["references"][0]["draft"]["errors"], 0)

    def test_refined_overrides_per_turn_and_latest_wins(self):
        events = [caption("SYS", 0.0, 2.0, "il progetto", turn=1),
                  caption("SYS", 2.0, 4.0, "e nuovo", turn=2),
                  caption("SYS", 4.0, 6.0, "grazie", turn=3),
                  refined([(2, "è nuovo")], "first"),
                  refined([(1, "il progetto giusto"), (3, "grazie mille")], "second")]
        jsonl, reference = self.write(
            events, "# channel: SYS\nil progetto giusto è nuovo grazie mille\n")
        row = scorer.score_call(jsonl, [reference])["references"][0]
        # Each model's row keeps the draft text for turns it did not refine.
        self.assertEqual(row["draft"]["errors"], 3)
        first = [entry for entry in row["refined"] if entry["model"] == "first"][0]
        self.assertEqual(first["text"], "il progetto è nuovo grazie")
        self.assertEqual(first["errors"], 2)
        second = [entry for entry in row["refined"] if entry["model"] == "second"][0]
        self.assertEqual(second["text"], "il progetto giusto e nuovo grazie mille")
        # The unrefined turn 2 still reads "e" where the reference has "è".
        self.assertEqual(second["errors"], 1)

    def test_latest_refinement_of_a_turn_wins(self):
        events = [caption("SYS", 0.0, 2.0, "errato", turn=1),
                  refined([(1, "sbagliato")], "model-a"),
                  refined([(1, "giusto")], "model-a")]
        jsonl, reference = self.write(events, "giusto\n")
        row = scorer.score_call(jsonl, [reference])["references"][0]
        self.assertEqual(row["refined"][0]["text"], "giusto")
        self.assertEqual(row["refined"][0]["errors"], 0)

    def test_channels_are_scored_separately(self):
        events = [caption("SYS", 0.0, 2.0, "parla lui", turn=1),
                  caption("MIC", 0.0, 2.0, "parlo io", turn=1)]
        reference_text = "# channel: MIC\nparlo io\n"
        jsonl, reference = self.write(events, reference_text)
        row = scorer.score_call(jsonl, [reference])["references"][0]
        self.assertEqual(row["draft_text"], "parlo io")
        self.assertEqual(row["draft"]["errors"], 0)

    def test_missing_hypothesis_counts_as_all_deletions(self):
        events = [caption("MIC", 0.0, 2.0, "qualcosa", turn=1)]
        jsonl, reference = self.write(events, "# channel: SYS\nuno due tre\n")
        row = scorer.score_call(jsonl, [reference])["references"][0]
        self.assertEqual(row["draft"]["deletions"], 3)
        self.assertEqual(row["draft"]["errors"], 3)
        self.assertEqual(row["refined"][0]["model"], None)

    def test_models_share_the_reference_set_even_when_a_window_has_no_caption(self):
        events = [caption("SYS", 0, 1, "bad", turn=1),
                  refined([(1, "one")], "whisper", "SYS"),
                  refined([(1, "stillwrong")], "second", "SYS")]
        jsonl, first = self.write(events, "# end_s: 1\none")
        missed = scorer.parse_reference("# start_s: 2\ntwo three four", "missed")
        totals = scorer.score_call(jsonl, [first, missed])["totals"]["SYS"]
        models = {entry["model"]: entry for entry in totals["refined"]}
        self.assertEqual(set(models), {"whisper", "second"})
        for entry in (totals["draft"], *models.values()):
            self.assertEqual((entry["references"], entry["reference_words"]), (2, 4))
        self.assertEqual(models["whisper"]["wer"], 0.75)
        self.assertEqual(models["second"]["wer"], 1.0)

    def test_totals_are_micro_averaged(self):
        events = [caption("SYS", 0.0, 2.0, "uno", turn=1),
                  caption("SYS", 2.0, 4.0, "tre", turn=2)]
        references = [
            scorer.parse_reference("# channel: SYS\n# start_s: 0\n# end_s: 1\nuno\n", "short"),
            scorer.parse_reference("# channel: SYS\n# start_s: 2.5\n# end_s: 3.5\ntre quattro cinque\n", "long"),
        ]
        directory = tempfile.mkdtemp()
        jsonl = Path(directory) / "live-translation.jsonl"
        jsonl.write_text("\n".join(json.dumps(event) for event in events) + "\n")
        report = scorer.score_call(jsonl, references)
        # Short reference: 1 word, 0 errors. Long: 3 words, 2 deletions.
        totals = report["totals"]["SYS"]
        self.assertEqual(totals["references"], 2)
        self.assertEqual(totals["draft"]["reference_words"], 4)
        self.assertEqual(totals["draft"]["errors"], 2)
        self.assertAlmostEqual(totals["draft"]["wer"], 0.5)
        # Micro-averaging differs from averaging the two percentages (0% and 66%).
        self.assertEqual(totals["refined"][0]["reference_words"], 4)
        self.assertEqual(totals["refined"][0]["errors"], 2)


class Output(unittest.TestCase):
    def test_table_and_json_render(self):
        directory = tempfile.mkdtemp()
        jsonl = Path(directory) / "live.jsonl"
        jsonl.write_text(json.dumps(caption("SYS", 0.0, 2.0, "ciao", turn=1)) + "\n")
        reference = Path(directory) / "ref.txt"
        reference.write_text("# channel: SYS\nciao\n")
        report = scorer.score_call(jsonl, [scorer.load_reference(reference)])
        self.assertEqual(report["totals"]["SYS"]["draft"]["wer"], 0.0)
        text = scorer.format_report(report)
        self.assertIn("SYS", text)
        self.assertIn("draft", text)
        json.dumps(report, allow_nan=False)


if __name__ == "__main__":
    unittest.main()
