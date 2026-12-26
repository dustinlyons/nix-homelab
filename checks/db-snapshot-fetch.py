import contextlib
import io
import json
import pathlib
import tempfile
import unittest
from unittest import mock

import gcs_fetch

PREFIX = "db-backups/production/"
DEC_18 = PREFIX + "conductly-2026-12-18_100005.sql.gz"
DEC_25_NOON = PREFIX + "conductly-2026-12-25_170008.sql.gz"
DEC_25_EVENING = PREFIX + "conductly-2026-12-25_220006.sql.gz"

# December 25, 2026: a storage-class change gave a week-old backup the latest `updated` time.
OBJECTS = [
    {"name": DEC_18, "size": "3", "updated": "2026-12-25T22:02:57.227Z"},
    {"name": DEC_25_EVENING, "size": "3", "updated": "2026-12-25T22:00:40.000Z"},
    {"name": DEC_25_NOON, "size": "3", "updated": "2026-12-25T17:00:41.000Z"},
    {"name": PREFIX + "conductly-manual.sql.gz", "size": "3", "updated": "2026-12-26T00:00:00.000Z"},
    {"name": PREFIX + "conductly-2026-99-99_000000.sql.gz", "size": "3", "updated": "2026-12-26T00:00:00.000Z"},
]


class Response:
    def __init__(self, data=None, body=b""):
        self.data, self.body = data, body

    def __enter__(self):
        return self

    def __exit__(self, *_):
        return False

    def raise_for_status(self):
        pass

    def json(self):
        return self.data

    def iter_content(self, chunk_size):
        yield self.body


class FetchTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = pathlib.Path(tmp.name)
        (self.dir / "key.json").write_text("{}")
        self.downloaded = []

    def run_fetch(self, *args, objects=OBJECTS):
        def get(url, params, **_):
            if params.get("alt") == "media":
                self.downloaded.append(url)
                return Response(body=b"sql")
            return Response({"items": objects})

        out = io.StringIO()
        argv = ["gcs_fetch.py", str(self.dir / "key.json"), "bucket", PREFIX, *args]
        with (
            mock.patch.object(gcs_fetch, "mint_token", return_value="token"),
            mock.patch.object(gcs_fetch.requests, "get", get),
            mock.patch("sys.argv", argv),
            contextlib.redirect_stdout(out),
            contextlib.redirect_stderr(io.StringIO()),
        ):
            code = gcs_fetch.main()
        return code, json.loads(out.getvalue()) if out.getvalue() else None

    def test_picks_the_latest_backup_when_an_old_one_was_touched(self):
        code, result = self.run_fetch("check", DEC_25_NOON, "")
        self.assertEqual((code, result["object"], result["newer_loaded"]), (0, DEC_25_EVENING, ""))
        self.assertEqual(result["taken_epoch"], 1798236006)

    def test_reports_a_newer_loaded_backup(self):
        code, result = self.run_fetch("check", DEC_25_NOON, DEC_25_EVENING, objects=OBJECTS[:1])
        self.assertEqual((code, result["object"], result["newer_loaded"]), (0, DEC_18, DEC_25_EVENING))

    def test_allows_reloading_the_same_backup_and_a_first_run(self):
        for loaded in ([DEC_25_EVENING, DEC_25_EVENING], ["", ""], ["unreadable"], []):
            _, result = self.run_fetch("check", *loaded)
            self.assertEqual(result["newer_loaded"], "", loaded)

    def test_downloads_the_backup_that_was_checked(self):
        dest = self.dir / "raw"
        code, result = self.run_fetch("download", str(dest), DEC_25_NOON)
        self.assertEqual((code, result["object"], dest.read_bytes()), (0, DEC_25_NOON, b"sql"))
        self.assertIn("conductly-2026-12-25_170008", self.downloaded[0])

    def test_fails_when_the_checked_backup_is_gone_or_nothing_is_dated(self):
        code, _ = self.run_fetch("download", str(self.dir / "raw"), PREFIX + "conductly-2026-12-24_100000.sql.gz")
        self.assertEqual((code, self.downloaded), (1, []))
        code, _ = self.run_fetch("check", objects=OBJECTS[3:])
        self.assertEqual(code, 1)


if __name__ == "__main__":
    unittest.main()
