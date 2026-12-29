import unittest

from validation.reconcile_search_exports import compare


class TestReconciliation(unittest.TestCase):
    def test_scoped_mismatches_and_timestamp_review(self):
        scope = dict(account_id=1, assistant_id=2, dataset_id="A", fingerprint="v1")
        rails = [dict(scope, document_id=i, eligible=True) for i in range(7)]
        remote = [
            dict(scope, document_id=i, enabled=True, archived=False, indexing_status="completed")
            for i in range(7)
        ]
        remote[0]["account_id"] = 2
        remote[1]["enabled"] = False
        remote[2]["archived"] = True
        remote[3]["fingerprint"] = "v2"
        remote[4]["updated_at"] = "different"
        del remote[5]["fingerprint"]
        result = compare(rails, remote)
        self.assertEqual(
            result["counts"],
            dict(
                missing_remote=1,
                unexpected_remote=1,
                unavailable_remote=2,
                revision_mismatch=1,
                timestamp_review=1,
                unverified_revision=1,
                aligned=1,
            ),
        )
        self.assertEqual(len(result["review"]), 7)
        self.assertNotIn("fingerprint", result["review"][0])

    def test_duplicate_identity_is_not_silently_overwritten(self):
        item = dict(account_id=1, assistant_id=2, dataset_id="A", document_id=1, eligible=True)
        with self.assertRaises(ValueError):
            compare([item, item], [])

    def test_strict_metadata_types_and_empty_identities(self):
        item = dict(account_id=1, assistant_id=2, dataset_id="A", document_id=1, eligible=True)
        for change in (
            {"eligible": "false"},
            {"document_id": True},
            {"account_id": None},
            {"dataset_id": " "},
            {"assistant_id": {}},
            {"text": "excluded"},
            {"updated_at": 123},
        ):
            with self.subTest(change=change), self.assertRaises(ValueError):
                compare([item | change], [])
        with self.assertRaises(ValueError):
            compare({}, [])
        with self.assertRaises(ValueError):
            compare([], [dict(item, enabled=True)])

    def test_counts_only_omits_all_ids_and_normalizes_timestamp_offsets(self):
        base = dict(account_id=1, assistant_id=2, dataset_id="A", document_id="d", fingerprint="v")
        rails = dict(base, eligible=True, updated_at="2025-01-03T00:00:00Z")
        dify = dict(
            base,
            enabled=True,
            archived=False,
            indexing_status="completed",
            updated_at="2025-01-03T02:00:00+02:00",
        )
        self.assertEqual(compare([rails], [dify], counts_only=True), {"counts": {"aligned": 1}})
        dify["updated_at"] = "2025-01-03T00:00:00"
        result = compare([rails], [dify], counts_only=True)
        self.assertEqual(result, {"counts": {"timestamp_review": 1}})
        dify["fingerprint"] = " "
        self.assertEqual(compare([rails], [dify])["counts"], {"unverified_revision": 1})
