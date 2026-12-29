import unittest
from unittest.mock import Mock

from account_inventory import inventory


class AccountInventoryTests(unittest.TestCase):
    def setUp(self):
        self.subject = "00000000-0000-4000-8000-000000000001"
        self.db = Mock(spec=["get_paginator", "get_item"])
        self.s3 = Mock(spec=["get_paginator"])
        self.row = {"PK": {"S": "USER#" + self.subject}, "SK": {"S": "INTEGRATION#sample"}}
        self.db.get_paginator.return_value.paginate.return_value = [{"Items": []}, {"Items": [self.row]}]
        self.db.get_item.return_value = {"Item": {"owner": {"S": self.subject}}}
        self.prefix = f"users/{self.subject}/events/"
        version = {"Key": self.prefix + "task.json"}
        self.s3.get_paginator.return_value.paginate.return_value = [
            {"Versions": [version]}, {"Versions": [version], "DeleteMarkers": [version]}]

    def run_inventory(self):
        return inventory(self.db, self.s3, "table", "bucket", self.subject)

    def test_counts_all_pages_and_retries_without_returning_identifiers(self):
        for _ in range(2):
            self.assertEqual(self.run_inventory(), dict(ownerRows=1, integrationIndexes=1,
                                                       archiveVersions=2, deleteMarkers=1))
        self.s3.get_paginator.return_value.paginate.assert_called_with(Bucket="bucket", Prefix=self.prefix)
        query = self.db.get_paginator.return_value.paginate.call_args.kwargs
        self.assertEqual(query["ProjectionExpression"], "PK, SK")
        self.assertEqual(query["ExpressionAttributeValues"][":pk"], self.row["PK"])

    def test_rejects_mismatched_owner_index_and_archive(self):
        self.db.get_item.return_value = {"Item": {"owner": {"S": "other"}}}
        with self.assertRaises(ValueError):
            self.run_inventory()
        self.db.get_item.return_value = {}
        self.s3.get_paginator.return_value.paginate.return_value = [{"Versions": [{"Key": "users/other/events/x"}]}]
        with self.assertRaises(ValueError):
            self.run_inventory()
        self.row["PK"]["S"] = "USER#other"
        with self.assertRaises(ValueError):
            self.run_inventory()

    def test_rejects_invalid_subject_before_access(self):
        self.subject = "../other"
        with self.assertRaises(ValueError):
            self.run_inventory()
        self.db.get_paginator.assert_not_called()
