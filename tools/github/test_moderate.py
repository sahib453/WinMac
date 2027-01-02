# WinMac by sahib453 and the WinMac contributors, https://github.com/sahib453/WinMac. GPL-3.0-or-later, credit required: see NOTICE.
"""Tests for tools/github/moderate.py (no network)."""
import contextlib
import importlib.util
import io
import unittest
from pathlib import Path
from unittest import mock

spec = importlib.util.spec_from_file_location("winmac_moderate", Path(__file__).resolve().parent / "moderate.py")
moderate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(moderate)

HOST = "https://github" + ".com/"
RULES = moderate.Rules("frobnic, zarkle\n", {"some/dependency"}, "sahib453")
PICTURE = moderate.MEDIA_TEXT


def comment(body, login="someone", kind="User"):
    return RULES.judge({"body": body, "user": {"login": login, "type": kind}}, True)


def issue(body, title="Title", login="someone"):
    return RULES.judge({"body": body, "title": title, "user": {"login": login, "type": "User"}}, False)


class Moderate(unittest.TestCase):
    def test_pictures_are_cut_and_the_report_stays(self):
        asset = HOST + "user-attachments/assets/1b2c-3d"
        for picture in (f"![shot]({asset})", f'<img width="9" alt="a > b" src="{asset}" />', asset, f"<video src='{asset}'>\n</video>",
                        HOST + "sahib453/WinMac/assets/12/ab-cd", "https://user-images.githubusercontent.com/1/2.png",
                        HOST + "user-attachments/files/12/clip.MOV"):
            action, fields, _ = comment(f"M4, 24 GB\n{picture}\nblack sky")
            self.assertEqual((action, fields), ("edit", {"body": f"M4, 24 GB\n{PICTURE}\nblack sky"}), picture)

    def test_logs_and_ordinary_text_stay(self):
        for text in (f"[play.log]({HOST}user-attachments/files/12/play.log)", "macOS 27.2.1, WinMac v0.1.19, 1.0.4", "vec![0; 4]", "",
                     "`git diff a..b`", "ab" * 31, "ab" * 40, "10.1.0.12", "unfrobnicated", None):
            self.assertEqual(comment(text)[0], "", text)

    def test_restricted_text_deletes_a_comment(self):
        for text in ("see Zarkle", "frobnic-macos", "the frobnics", "build 1.0." + "1234.5", "AB" * 32, HOST + "someone/else",
                     "github" + ".com/someone/else.git", "https://raw.githubusercontent.com/someone/else/main/x"):
            self.assertEqual(comment(text)[0], "delete", text)

    def test_allowed_links(self):
        for link in ("sahib453/other", "someone/WinMac/tree/fix", "Some/Dependency.git", "Some/dependency/releases.", "someone", "orgs/a/b",
                     "features/actions"):
            self.assertEqual(comment(HOST + link)[0], "", link)

    def test_fault_inside_a_picture_only_cuts_the_picture(self):
        self.assertEqual(comment("![zarkle](https://x.invalid/a.png) hi")[:2], ("edit", {"body": f"{PICTURE} hi"}))

    def test_issue_text_and_title_are_cut_not_deleted(self):
        link = HOST + "someone/else/issues/3"
        action, fields, reasons = issue(f"Zarkle and [x]({link}).", "zarkle crash")
        self.assertEqual((action, fields), ("edit", {"body": "[removed] and [x]([removed]).", "title": "[removed] crash"}))
        self.assertEqual(reasons, ["link to another repository", "word"])
        # Nothing left to do on its own result.
        self.assertEqual(issue(fields["body"], fields["title"])[0], "")
        self.assertEqual(issue(None)[0], "")

    def test_owner_and_bots_are_left_alone(self):
        self.assertEqual(comment("zarkle", "Sahib453")[0], "")
        self.assertEqual(comment("zarkle", "helper[bot]", "Bot")[0], "")

    def handle(self, listed, now, apply=True, is_comment=False):
        """What is sent to GitHub for a post that was listed with one text and has another now (an error: its HTTP code)."""
        def post(body):
            return {"body": body, "title": "Title", "html_url": "post", "user": {"login": "someone", "type": "User"}}

        sent = []

        def api(path, method="GET", fields=None):
            if method != "GET":
                sent.append((method, path, fields))
            elif isinstance(now, int):
                raise moderate.ApiError(now)
            return post(now)

        with mock.patch.object(moderate, "api", api), contextlib.redirect_stdout(io.StringIO()):
            return moderate.handle(RULES, "p", post(listed), is_comment, apply), sent

    def test_an_edit_made_since_the_list_is_kept(self):
        self.assertEqual(self.handle("zarkle", "zarkle"), (True, [("PATCH", "p", {"body": "[removed]"})]))
        self.assertEqual(self.handle("zarkle", "zarkle, more text"), (True, [("PATCH", "p", {"body": "[removed], more text"})]))
        self.assertEqual(self.handle("zarkle", "clean now"), (True, []))
        self.assertEqual(self.handle("zarkle", "clean now", is_comment=True), (True, []))
        self.assertEqual(self.handle("zarkle", "zarkle", is_comment=True), (True, [("DELETE", "p", None)]))

    def test_a_post_that_is_gone_or_cannot_be_read(self):
        self.assertEqual(self.handle("zarkle", 404), (True, []))
        self.assertEqual(self.handle("zarkle", 500), (False, []))

    def test_listing_only_sends_nothing(self):
        self.assertEqual(self.handle("zarkle", "zarkle", apply=False), (True, []))

    def test_no_words_set(self):
        self.assertIsNone(moderate.words_pattern(" ,\n"))

    def test_event_paths(self):
        path = moderate.event_path
        self.assertEqual(path("o/r", {"issue": {"number": 3}, "comment": {"id": 7}}), ("repos/o/r/issues/comments/7", True))
        self.assertEqual(path("o/r", {"comment": {"id": 7, "pull_request_review_id": 1}}), ("repos/o/r/pulls/comments/7", True))
        self.assertEqual(path("o/r", {"issue": {"number": 3}}), ("repos/o/r/issues/3", False))

    def test_hourly_leaves_issues_and_older_pull_requests(self):
        new, old = {"created_at": "2026-12-28T09:00:00Z"}, {"created_at": "2026-12-20T09:00:00Z"}
        self.assertTrue(moderate.hourly("pulls/comments", old))
        self.assertTrue(moderate.hourly("issues", {**new, "pull_request": {}}))
        self.assertFalse(moderate.hourly("issues", {**old, "pull_request": {}}))
        self.assertFalse(moderate.hourly("issues", new))


if __name__ == "__main__":
    unittest.main()
