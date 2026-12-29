# SPDX-License-Identifier: GPL-3.0-only
import io
import unittest
from contextlib import redirect_stdout
from unittest.mock import patch

import check_pr
import commit_identity as identity


class PrivacyTest(unittest.TestCase):
    def test_contributors_and_publisher(self):
        identity.check_identity(b"Contributor <contributor@example.org>")
        identity.check_identity(b"GitHub <noreply@github.com>")
        identity.check_identity(identity.OWNER + b" <" + identity.ADDRESS + b">")
        for bad in (b"Maintainer <user@workstation>", b"Other <" + identity.ADDRESS + b">",
                    identity.OWNER + b" <maintainer@example.org>", b"Name <user@host." + b"local>"):
            with self.assertRaises(ValueError):
                identity.check_identity(bad)
            with self.assertRaises(ValueError):
                identity.check_message(b"subject\n\nCo-authored-by: " + bad)

    def test_status_is_for_the_pinned_head_and_never_contains_private_values(self):
        base, intermediate, head = "a" * 40, "b" * 40, "c" * 40
        pr = {"number": 1, "base": {"sha": base, "repo": {"full_name": check_pr.REPO}},
              "head": {"sha": head}}
        good = b"author Jane <jane@example.org> 1 +0000\ncommitter Jan <jan@example.org> 1 +0000\n\nhello"
        bad = good.replace(b"jan@example.org", b"jan@privatehost")
        for commits, state in (((good, good), "success"), ((bad, good), "failure"), ((good, bad), "failure")):
            with patch.object(check_pr, "git") as git, patch.object(check_pr, "report") as report:
                git.side_effect = [b"", head.encode(), (intermediate + "\n" + head).encode(), *commits]
                with redirect_stdout(io.StringIO()) as out:
                    check_pr.check_pr(".", pr)
                self.assertEqual(report.call_args.args[:2], (head, state))
                self.assertNotIn("privatehost", str(report.call_args_list) + out.getvalue())
                self.assertEqual(git.call_args_list[2].args[-1], f"{base}..{head}")
        with patch.object(check_pr, "git", side_effect=[b"", intermediate.encode()]), \
                patch.object(check_pr, "report") as report, redirect_stdout(io.StringIO()):
            self.assertFalse(check_pr.check_pr(".", pr))
            self.assertEqual(report.call_args.args[:2], (head, "error"))


if __name__ == "__main__":
    unittest.main()
