"""Table-driven tests for check_method.py (docs/method.md, "Enforced by")."""

import os
import tempfile
import textwrap
import unittest
from datetime import date, timedelta

import check_method as cm

ROADMAP_HEAD = "# Roadmap\n\n"
TODAY = date(2026, 12, 22)
ACCEPTANCE = (
    "# Acceptance\n\n"
    "**AC-X-1 — One.** *(L)* A caller is refused.\n\n"
    "**AC-X-2 — Two.** *(R)* As AC-X-1, rendered.\n"
)
CITES_BOTH = 'expect("AC-X-1", "one")\nexpect("AC-X-2", "two")\n'
CITES_ONE = 'expect("AC-X-1", "one")\n'


def story(code, status, done=True, extra=""):
    marker = cm.STATUSES[status]
    body = f"**Story {code} — Title** {marker} *{status}*\n\nAs a user, I want x.\n"
    if done:
        body += "\nDone: it works.\n"
    return body + extra + "\n"


def adr(status, body="## Context\n\nWhy.\n"):
    return f"# ADR-0001: Title\n\n- **Status:** {status}\n- **Date:** 2026-10-03\n\n{body}"


def adr_index(status):
    return (
        "# ADRs\n\n| # | Decision | Status |\n|---|---|---|\n"
        f"| [0001](0001-title.md) | Title | {status} |\n"
    )


def plan(code):
    return f"# {code} — Title\n\nStory: `docs/roadmap.md` {code} (👍 Approved).\n"


def row(scenario="AC-X-2", code="C.0", expires=TODAY + timedelta(days=30)):
    return f"| {scenario} | {code} | {expires} | No test yet. |"


def exemptions(*rows):
    head = "# Test exemptions\n\n| Scenario | Story | Expires | Why |\n|---|---|---|---|\n"
    return head + "".join(r + "\n" for r in rows)


def cited_once(**more):
    """AC-X-1 named by the lab checks, AC-X-2 by nothing yet; more files on top."""
    return {"hack/lab/lib/checks.py": CITES_ONE, **more}


class Repo:
    """A throwaway repo layout: {relative path: content}."""

    def __init__(self, files):
        self.dir = tempfile.TemporaryDirectory()
        for path, content in files.items():
            full = os.path.join(self.dir.name, path)
            os.makedirs(os.path.dirname(full), exist_ok=True)
            with open(full, "w", encoding="utf-8") as f:
                f.write(textwrap.dedent(content))

    def __enter__(self):
        return self.dir.name

    def __exit__(self, *exc):
        self.dir.cleanup()


def base_files(**override):
    files = {
        "docs/roadmap.md": ROADMAP_HEAD + story("C.0", "Draft") + story("C.1", "Draft", done=False),
        "docs/adr/0001-title.md": adr("Proposed"),
        "docs/adr/README.md": adr_index("Proposed"),
        "docs/planning/TEMPLATE.md": "# {Story code} — {short title}\n",
        "docs/acceptance.md": ACCEPTANCE,
        "hack/lab/lib/checks.py": CITES_BOTH,
    }
    files.update(override)
    return files


class RepoChecks(unittest.TestCase):
    CASES = [
        # (name, file overrides, expected substring of an error, or None for clean)
        ("clean draft roadmap", {}, None),
        (
            "unknown status",
            {"docs/roadmap.md": ROADMAP_HEAD + "**Story C.0 — Title** 📝 *Sketch*\n\nDone: x\n"},
            "unknown status",
        ),
        (
            "a story line in another form",
            {"docs/roadmap.md": ROADMAP_HEAD + "**Story C.0 - Title** 📝 *Draft*\n\nDone: x\n"},
            "not in the form",
        ),
        (
            "marker does not match status",
            {"docs/roadmap.md": ROADMAP_HEAD + "**Story C.0 — Title** ✅ *Draft*\n\nDone: x\n"},
            "marker",
        ),
        (
            "approved story needs a Done line",
            {"docs/roadmap.md": ROADMAP_HEAD + story("C.0", "Approved", done=False)},
            "Done:",
        ),
        (
            "draft brief without Done line is fine",
            {"docs/roadmap.md": ROADMAP_HEAD + story("C.0", "Draft", done=False)},
            None,
        ),
        (
            "two stories in progress",
            {
                "docs/roadmap.md": ROADMAP_HEAD + story("C.0", "In progress") + story("C.1", "In progress"),
                "docs/planning/C0.md": plan("C.0"),
                "docs/planning/C1.md": plan("C.1"),
            },
            "one story at a time",
        ),
        (
            "in progress without a planning doc",
            {"docs/roadmap.md": ROADMAP_HEAD + story("C.0", "In progress")},
            "no planning doc",
        ),
        (
            "in progress with a planning doc",
            {
                "docs/roadmap.md": ROADMAP_HEAD + story("C.0", "In progress"),
                "docs/planning/C0.md": plan("C.0"),
            },
            None,
        ),
        (
            "done story must link its planning doc",
            {
                "docs/roadmap.md": ROADMAP_HEAD + story("C.0", "Done"),
                "docs/planning/C0.md": plan("C.0"),
            },
            "link its planning doc",
        ),
        (
            "done story linking its planning doc",
            {
                "docs/roadmap.md": ROADMAP_HEAD
                + story("C.0", "Done", extra="Plan: [C.0](planning/C0.md)\n"),
                "docs/planning/C0.md": plan("C.0"),
            },
            None,
        ),
        (
            "duplicate story code",
            {"docs/roadmap.md": ROADMAP_HEAD + story("C.0", "Draft") + story("C.0", "Draft")},
            "duplicate",
        ),
        (
            "planning doc without a Story line",
            {"docs/planning/C0.md": "# C.0 — Title\n\nNo story here.\n"},
            "Story:",
        ),
        (
            "planning doc citing an unknown story",
            {"docs/planning/C9.md": plan("C.9")},
            "unknown story C.9",
        ),
        (
            "adr without a status",
            {"docs/adr/0001-title.md": "# ADR-0001: Title\n\n## Context\n"},
            "Status",
        ),
        (
            "adr with an unknown status",
            {"docs/adr/0001-title.md": adr("Maybe"), "docs/adr/README.md": adr_index("Maybe")},
            "unknown ADR status",
        ),
        (
            "adr superseded by a missing adr",
            {
                "docs/adr/0001-title.md": adr("Superseded by ADR-0007"),
                "docs/adr/README.md": adr_index("Superseded by ADR-0007"),
            },
            "ADR-0007",
        ),
        (
            "adr index out of sync with the file",
            {"docs/adr/README.md": adr_index("Accepted")},
            "index",
        ),
        # Every acceptance scenario names its test (DX.4).
        ("a scenario no test names", cited_once(), "AC-X-2 is named by no test"),
        ("named by a render check", cited_once(**{"hack/chart-render-tests.sh": "# 9. check — AC-X-2: rendered\n"}), None),
        ("named by a render case", cited_once(**{"hack/render-fixtures/cases.yaml": "# AC-X-2\n- name: x\n"}), None),
        ("named by another lab check file", cited_once(**{"hack/lab/lib/chart_checks.py": 'expect("AC-X-2", "two")\n'}), None),
        ("named by an OpenShift check", cited_once(**{"test/openshift/gateway.bats": '@test "AC-X-2: refused" {\n}\n'}), None),
        ("named only by the lab runner, not a test", cited_once(**{"hack/lab/lab.sh": "# AC-X-2\n"}), "AC-X-2 is named by no test"),
        ("a longer id is not a citation", {"hack/lab/lib/checks.py": 'expect("AC-X-12")\nexpect("AC-X-2")\n'}, "AC-X-1 is named by no test"),
        ("an id only in prose is not a scenario", {"docs/acceptance.md": ACCEPTANCE + "\nAC-X-3 comes later.\n"}, None),
        ("acceptance.md defines no scenario", {"docs/acceptance.md": "# Acceptance\n\nAC-X-1 in prose only.\n"}, "no scenario"),
        ("an exempted scenario", cited_once(**{"docs/test-exemptions.md": exemptions(row())}), None),
        ("an exemption on its last day", cited_once(**{"docs/test-exemptions.md": exemptions(row(expires=TODAY))}), None),
        (
            "an expired exemption",
            cited_once(**{"docs/test-exemptions.md": exemptions(row(expires=TODAY - timedelta(days=1)))}),
            "AC-X-2 expired",
        ),
        (
            "an exemption 90 days ahead",
            cited_once(**{"docs/test-exemptions.md": exemptions(row(expires=TODAY + timedelta(days=90)))}),
            None,
        ),
        (
            "an exemption more than 90 days ahead",
            cited_once(**{"docs/test-exemptions.md": exemptions(row(expires=TODAY + timedelta(days=91)))}),
            "more than 90 days",
        ),
        (
            "an exemption with an unknown story",
            cited_once(**{"docs/test-exemptions.md": exemptions(row(code="C.9"))}),
            "unknown story C.9",
        ),
        (
            "an exemption for an id that is not a scenario",
            cited_once(**{"docs/test-exemptions.md": exemptions(row(), row(scenario="AC-X-7"))}),
            "AC-X-7 is not a scenario",
        ),
        ("a stale exemption", {"docs/test-exemptions.md": exemptions(row())}, "delete its row"),
        (
            "an exemption row not in the form",
            cited_once(**{"docs/test-exemptions.md": exemptions("| AC-X-2 | C.0 | 19 March 2027 | No test yet. |")}),
            "not in the form",
        ),
        (
            "an exemption with a date that does not exist",
            cited_once(**{"docs/test-exemptions.md": exemptions(row(expires="2027-02-30"))}),
            "not a date",
        ),
        ("a scenario exempted twice", cited_once(**{"docs/test-exemptions.md": exemptions(row(), row())}), "more than one row"),
    ]

    def test_cases(self):
        for name, override, want in self.CASES:
            with self.subTest(name), Repo(base_files(**override)) as root:
                errors = cm.check_repo(root, today=TODAY)
                if want is None:
                    self.assertEqual(errors, [], name)
                else:
                    self.assertTrue(any(want in e for e in errors), f"{name}: {errors}")


class AdrImmutability(unittest.TestCase):
    CASES = [
        # (name, base content, head content, expected substring or None)
        ("proposed adr may change", adr("Proposed"), adr("Proposed", "## Context\n\nNew.\n"), None),
        ("proposed to accepted", adr("Proposed"), adr("Accepted"), None),
        (
            "accepted adr body edited",
            adr("Accepted"),
            adr("Accepted", "## Context\n\nRewritten.\n"),
            "immutable",
        ),
        ("accepted adr superseded", adr("Accepted"), adr("Superseded by ADR-0002"), None),
        (
            "accepted adr superseded and edited",
            adr("Accepted"),
            adr("Superseded by ADR-0002", "## Context\n\nRewritten.\n"),
            "immutable",
        ),
        ("accepted adr deleted", adr("Accepted"), None, "deleted"),
        ("accepted adr status reverted", adr("Accepted"), adr("Proposed"), "immutable"),
    ]

    def test_cases(self):
        for name, base, head, want in self.CASES:
            with self.subTest(name):
                errors = cm.check_adr_change("docs/adr/0001-title.md", base, head)
                if want is None:
                    self.assertEqual(errors, [], name)
                else:
                    self.assertTrue(any(want in e for e in errors), f"{name}: {errors}")


class PrCitesStory(unittest.TestCase):
    CASES = [
        ("cites a known story", "Implements C.1.", None),
        ("cites C.0 in prose", "The first story to approve is **C.0**.", None),
        ("explicit no-story reason", "No story: repo housekeeping.", None),
        ("no-story without a reason", "No story:", "story"),
        ("cites nothing", "Fix typo.", "story"),
        ("cites an unknown story", "Implements C.42.", "story"),
    ]

    def test_cases(self):
        for name, body, want in self.CASES:
            with self.subTest(name):
                errors = cm.check_pr_body(body, {"C.0", "C.1"})
                if want is None:
                    self.assertEqual(errors, [], name)
                else:
                    self.assertTrue(any(want in e for e in errors), f"{name}: {errors}")


class RelativeLinks(unittest.TestCase):
    CASES = [
        ("link resolves", {"docs/a.md": "[b](b.md)\n", "docs/b.md": "# B\n"}, None),
        ("broken link", {"docs/a.md": "[b](missing.md)\n"}, "missing.md"),
        ("anchor is stripped", {"docs/a.md": "[b](b.md#x)\n", "docs/b.md": "# B\n"}, None),
        ("external links are skipped", {"docs/a.md": "[x](https://example.com)\n"}, None),
        ("pure anchors are skipped", {"docs/a.md": "[x](#top)\n"}, None),
        ("links in code fences are skipped", {"docs/a.md": "```\n[x](nope.md)\n```\n"}, None),
    ]

    def test_cases(self):
        for name, files, want in self.CASES:
            with self.subTest(name), Repo(files) as root:
                errors = cm.check_links(root)
                if want is None:
                    self.assertEqual(errors, [], name)
                else:
                    self.assertTrue(any(want in e for e in errors), f"{name}: {errors}")


if __name__ == "__main__":
    unittest.main()
