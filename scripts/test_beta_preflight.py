import tempfile
import unittest
from pathlib import Path

from beta_preflight import REQUIRED_FILES, run_synthetic_checks, validate_repository, validate_synthetic_account


class BetaPreflightTests(unittest.TestCase):
    def test_synthetic_accounts_are_isolated(self):
        self.assertEqual(run_synthetic_checks(), [])

    def test_rejects_foreign_owner_row(self):
        account = {"subject": "pilot-a", "owner_rows": [{"owner": "pilot-b"}], "archive_prefix": "users/pilot-a/events/"}
        self.assertIn("owner row crosses the synthetic account boundary", validate_synthetic_account(account))

    def test_rejects_wrong_archive_prefix(self):
        account = {"subject": "pilot-a", "owner_rows": [], "archive_prefix": "users/pilot-b/events/"}
        self.assertIn("archive prefix is not derived from the synthetic subject", validate_synthetic_account(account))

    def test_reports_missing_repository_files(self):
        with tempfile.TemporaryDirectory() as directory:
            errors = validate_repository(Path(directory))
        self.assertEqual(len(errors), len(REQUIRED_FILES))


if __name__ == "__main__":
    unittest.main()
