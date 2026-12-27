import importlib.util
import pathlib
import unittest

spec = importlib.util.spec_from_file_location("ranking_app", pathlib.Path(__file__).parents[1] / "lambda/app.py")
app = importlib.util.module_from_spec(spec)
spec.loader.exec_module(app)


class RankingTests(unittest.TestCase):
    def setUp(self):
        self.rows = [{"SK": f"REMINDER#{i}", "text": f"Task {i}", "status": "ACTIVE"} for i in range(12)]

    def test_weighted_selection_and_reasons(self):
        self.rows[0]["dueAt"] = "2026-12-20T20:00:00Z"
        self.rows[1]["priority"] = 1
        recent = [{"selectionDate": day, "deferredIds": ["2"]} for day in ("2026-12-25", "2026-12-26")]
        counts = [0] * 12
        for seed in range(300):
            tasks = app.daily_selection_items(str(seed), "2026-12-27", self.rows, recent)
            for task in tasks:
                index = int(task["externalId"])
                counts[index] += 1
                if index < 3:
                    self.assertEqual(task["reason"], ["Overdue", "High priority", "Previously set aside"][index])
        self.assertGreater(min(counts[:3]), max(counts[3:]))

    def test_future_repeat_is_ineligible_even_for_a_short_list(self):
        self.rows[0].update(recurrence={"frequency": "weekly"}, dueAt="2027-01-01T20:00:00Z")
        self.assertEqual(app.daily_selection_items("u", "2026-12-27", self.rows[:1]), [])
        self.assertEqual(len(app.daily_selection_items("u", "2027-01-01", self.rows[:1])), 1)
