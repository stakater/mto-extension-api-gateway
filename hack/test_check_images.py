"""Tests for hack/check_images.py (story DX.5). Each guard has a test that fails without it.

Offline: the approved list is a fixture, in the shape of stakater/hardened-images approved/images.yaml.
"""

import contextlib
import datetime
import http.client
import io
import json
import os
import sys
import tempfile
import unittest
import urllib.error

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import check_images as ci  # noqa: E402

D1 = "sha256:" + "1" * 64
D2 = "sha256:" + "2" * 64
APPROVED = {"images": [
    {"name": "ubi-micro", "source": "redhat", "repository": "registry.access.redhat.com/ubi9/ubi-micro",
     "dmap": {D1: ["9.9-1"]}},
    {"name": "valkey", "source": "factory", "repository": "ghcr.io/stakater/ubi/valkey", "dmap": {D1: ["9.2.2-2"]}},
]}
TODAY = datetime.date(2026, 12, 22)
MICRO = f"registry.access.redhat.com/ubi9/ubi-micro:9.9-1@{D1}"
HTTPBIN = f"ghcr.io/mccutchen/go-httpbin:2.15.0@{D1}"

TABLE = """# Images the tests run

## Platform images

| Repository | Why |
|---|---|
| `kindest/node` | The kind node. |

## Exemptions

| Image | Why | Follow-up | Until |
|---|---|---|---|
{rows}
"""
HTTPBIN_ROW = f"| `{HTTPBIN}` | No build. | Ask for a factory build. | 2027-03-22 |"


def tree(files):
    root = tempfile.mkdtemp()
    for rel, text in files.items():
        path = os.path.join(root, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as f:
            f.write(text)
    return root


class WhyNot(unittest.TestCase):
    """The rule and the words of hardened-images scripts/approved.sh check."""

    def test_approved(self):
        self.assertIsNone(ci.why_not(MICRO, APPROVED))

    def test_approved_without_a_tag(self):
        self.assertIsNone(ci.why_not(f"registry.access.redhat.com/ubi9/ubi-micro@{D1}", APPROVED))

    def test_no_registry(self):
        want = "no registry named (a reference must say where it comes from)"
        self.assertEqual(ci.why_not("python:3.12.7-alpine", APPROVED), want)
        self.assertEqual(ci.why_not("kindest/node:v1.33.12", APPROVED), want)
        self.assertEqual(ci.why_not(f"envoyproxy/ratelimit:5ae0682e@{D1}", APPROVED), want)

    def test_tag_latest(self):
        self.assertEqual(ci.why_not(f"registry.access.redhat.com/ubi9/ubi-micro:latest@{D1}", APPROVED),
                         "tag latest (approve a digest, not a moving tag)")

    def test_not_pinned(self):
        self.assertEqual(ci.why_not("ghcr.io/mccutchen/go-httpbin:2.15.0", APPROVED),
                         "not pinned by digest (tag 2.15.0 only)")
        self.assertEqual(ci.why_not("registry.access.redhat.com/ubi9/ubi", APPROVED), "not pinned by digest")

    def test_not_on_the_list(self):
        self.assertEqual(ci.why_not(HTTPBIN, APPROVED), "not on the approved list (ghcr.io/mccutchen/go-httpbin)")

    def test_digest_not_approved(self):
        self.assertEqual(ci.why_not(f"registry.access.redhat.com/ubi9/ubi-micro:9.9-1@{D2}", APPROVED),
                         f"digest not approved for ubi-micro ({D2})")

    def test_registry_with_a_port(self):
        self.assertEqual(ci.why_not(f"registry.example.com:5000/x@{D1}", APPROVED),
                         "not on the approved list (registry.example.com:5000/x)")


class Scan(unittest.TestCase):
    def refs(self, files):
        return [(f.path, f.line, f.ref) for f in ci.scan(tree(files))]

    def one(self, text, path="hack/lab/x.yaml"):
        return [r for _, _, r in self.refs({path: text})]

    def test_yaml_image_key_with_its_line(self):
        self.assertEqual(self.refs({"hack/lab/a.yaml": "spec:\n  containers:\n    - name: c\n      image: ghcr.io/x/y:1\n"}),
                         [("hack/lab/a.yaml", 4, "ghcr.io/x/y:1")])

    def test_yaml_flow_mapping_quoted(self):
        self.assertEqual(self.one('    - { name: c, image: "python:3.12.7-alpine", command: ["sleep"] }\n'),
                         ["python:3.12.7-alpine"])
        self.assertEqual(self.one("containers: [{ name: h, image: ghcr.io/a/b:2, ports: [] }]\n"), ["ghcr.io/a/b:2"])

    def test_yaml_list_item(self):
        self.assertEqual(self.one("containers:\n- image: ghcr.io/a/b:3\n  name: c\n"), ["ghcr.io/a/b:3"])

    def test_prose_is_not_yaml(self):
        self.assertEqual(self.one('c.expect("AC-1", "alice changes the image: refused", got)\n', "hack/lab/lib/x.py"), [])

    def test_a_comment_after_the_image_and_one_line_per_reference(self):
        self.assertEqual(self.one(f"image: quay.io/k/k:1@{D1}  # multi-arch index\n"), [f"quay.io/k/k:1@{D1}"])

    def test_json_and_python_dicts(self):
        self.assertEqual(self.one('obj = {"name": "c", "image": "busybox"}\n', "hack/lab/lib/x.py"), ["busybox"])

    def test_image_flag(self):
        self.assertEqual(self.one('run("debug", "--image=busybox", "--", "true")\n', "hack/lab/lib/x.py"), ["busybox"])
        self.assertEqual(self.one('oc run p --image "ghcr.io/a/b:1"\n', "hack/test-cluster/x.sh"), ["ghcr.io/a/b:1"])

    def test_assignments_to_image_and_hub_names(self):
        self.assertEqual(self.one("NODE_IMAGE=${NODE_IMAGE:-kindest/node:v1.33.12}\n", "hack/lab/lab.sh"),
                         ["kindest/node:v1.33.12"])
        self.assertEqual(self.one("ISTIO_HUB=${ISTIO_HUB:-docker.io/istio}\n", "hack/lab/lab.sh"), ["docker.io/istio"])
        self.assertEqual(self.one('ECHO_IMAGE = "ghcr.io/a/b:1"\n', "hack/lab/lib/x.py"), ["ghcr.io/a/b:1"])

    def test_the_default_of_an_image_variable(self):
        self.assertEqual(self.one('printf x "$p" "${CURL_IMAGE:-registry.access.redhat.com/ubi9/ubi}" "$d"\n',
                                  "hack/test-cluster/x.sh"), ["registry.access.redhat.com/ubi9/ubi"])
        self.assertEqual(self.one('oc run p --image="${CURL_IMAGE:-registry.access.redhat.com/ubi9/ubi}"\n',
                                  "hack/test-cluster/x.sh"), ["registry.access.redhat.com/ubi9/ubi"])

    def test_the_default_of_any_variable_in_an_image_field(self):
        self.assertEqual(self.one('oc run p --image="${POD:-ghcr.io/a/b:1}"\n', "hack/test-cluster/x.sh"), ["ghcr.io/a/b:1"])

    def test_a_reference_pinned_by_digest_anywhere(self):
        self.assertEqual(self.one(f'args: [--from, "quay.io/a/b@{D1}"]\n'), [f"quay.io/a/b@{D1}"])

    def test_variables_and_templates_are_not_references(self):
        self.assertEqual(self.one("image: $TO_IMAGE\n"), [])
        self.assertEqual(self.one('  | sed -E "s#image: [^ ]*x[^ ]*#image: $TO_IMAGE#"\n', "hack/lab/lab.sh"), [])
        self.assertEqual(self.one("image: {{ .Values.image | quote }}\n"), [])
        self.assertEqual(self.one('run(f"--image={IDLE_IMAGE}")\n', "hack/lab/lib/x.py"), [])
        self.assertEqual(self.one('{"name": "c", "image": ECHO_IMAGE}\n', "hack/lab/lib/x.py"), [])
        self.assertEqual(self.one("image: *backend-image\n"), [])
        self.assertEqual(self.one('oc run p --image="$(cat image.txt)"\n', "hack/test-cluster/x.sh"), [])

    def test_reads_only_the_scope(self):
        self.assertEqual(self.refs({"hack/lab/README.md": "image: busybox\n",
                                    "hack/lab/.state/x.yaml": "image: busybox\n",
                                    "test/openshift/.report/tap.txt": "image: busybox\n",
                                    "hack/render-fixtures/x.yaml": "image: busybox\n",
                                    "charts/c/values.yaml": "image: busybox\n"}), [])

    def test_every_scope_directory(self):
        self.assertEqual(sorted(p for p, _, _ in self.refs({"hack/lab/a.yaml": "image: busybox\n",
                                                             "hack/test-cluster/b.sh": "x --image=busybox\n",
                                                             "test/e2e/c.yaml": "image: busybox\n"})),
                         ["hack/lab/a.yaml", "hack/test-cluster/b.sh", "test/e2e/c.yaml"])


class Check(unittest.TestCase):
    def check(self, rows=HTTPBIN_ROW, extra=None, today=TODAY, table=True):
        files = {"hack/lab/a.yaml": f"image: {MICRO}\nimage: kindest/node:v1.33.12\nimage: {HTTPBIN}\n"}
        if table:
            files["docs/test-images.md"] = TABLE.format(rows=rows)
        files.update(extra or {})
        return ci.check(tree(files), APPROVED, today)

    def assertOneError(self, errors, *parts):
        self.assertEqual(len(errors), 1, errors)
        for p in parts:
            self.assertIn(p, errors[0])

    def test_a_clean_tree(self):
        errors, summary = self.check()
        self.assertEqual(errors, [])
        self.assertIn("1 approved, 1 platform, 1 exempt, 0 refused", summary)

    def test_a_refused_image_names_its_file_line_and_reason(self):
        errors, _ = self.check(extra={"hack/lab/b.yaml": "x: 1\nimage: python:3.12.7-alpine\n"})
        self.assertEqual(errors, ["hack/lab/b.yaml:2: python:3.12.7-alpine: no registry named "
                                  "(a reference must say where it comes from)"])

    def test_each_use_of_a_refused_image(self):
        errors, summary = self.check(extra={"hack/lab/b.yaml": "image: busybox\nimage: busybox\n"})
        self.assertEqual([e.split(":")[1] for e in errors], ["1", "2"])
        self.assertIn("2 refused", summary)

    def test_a_platform_repository_passes_with_any_tag(self):
        errors, _ = self.check(extra={"hack/lab/b.yaml": "image: kindest/node:v9.9.9\n"})
        self.assertEqual(errors, [])

    def test_an_exemption_covers_only_its_exact_reference(self):
        other = HTTPBIN.replace(D1, D2)
        errors, _ = self.check(extra={"hack/lab/b.yaml": f"image: {other}\n"})
        self.assertOneError(errors, "hack/lab/b.yaml:1", other, "not on the approved list")

    def test_a_row_past_its_date(self):
        errors, _ = self.check(today=datetime.date(2027, 3, 23))
        self.assertOneError(errors, "docs/test-images.md", HTTPBIN, "expired on 2027-03-22")

    def test_a_row_ending_on_the_90th_day_is_allowed(self):
        errors, _ = self.check()
        self.assertEqual(errors, [])

    def test_a_row_more_than_90_days_ahead(self):
        errors, _ = self.check(rows=HTTPBIN_ROW.replace("2027-03-22", "2027-03-23"))
        self.assertOneError(errors, HTTPBIN, "more than 90 days ahead")

    def test_a_row_with_no_date(self):
        errors, _ = self.check(rows=HTTPBIN_ROW.replace("2027-03-22", "soon"))
        self.assertOneError(errors, HTTPBIN, "YYYY-MM-DD")

    def test_a_row_with_a_missing_cell(self):
        errors, _ = self.check(rows=f"| `{HTTPBIN}` | No build. | 2027-03-22 |")
        self.assertTrue(any("four cells" in e for e in errors), errors)

    def test_a_row_with_no_follow_up(self):
        errors, _ = self.check(rows=HTTPBIN_ROW.replace("Ask for a factory build.", " "))
        self.assertOneError(errors, HTTPBIN, "no follow-up")

    def test_a_row_for_an_image_no_file_names(self):
        stale = f"| `ghcr.io/a/gone:1@{D1}` | Gone. | Remove. | 2027-01-01 |"
        errors, _ = self.check(rows=HTTPBIN_ROW + "\n" + stale)
        self.assertOneError(errors, "ghcr.io/a/gone:1", "no file names it")

    def test_a_row_for_an_image_that_is_approved_now(self):
        errors, _ = self.check(rows=HTTPBIN_ROW + f"\n| `{MICRO}` | Was not. | Remove. | 2027-01-01 |")
        self.assertOneError(errors, MICRO, "approved now")

    def test_a_platform_repository_no_file_names(self):
        table = TABLE.replace("| `kindest/node` | The kind node. |",
                              "| `kindest/node` | The kind node. |\n| `quay.io/gone/router` | Gone. |")
        errors, _ = self.check(extra={"docs/test-images.md": table.format(rows=HTTPBIN_ROW)})
        self.assertOneError(errors, "quay.io/gone/router", "no file names it")

    def test_a_tree_with_no_reference_is_a_broken_scan(self):
        errors, _ = ci.check(tree({"docs/test-images.md": TABLE.format(rows=""), "hack/lab/a.yaml": "x: 1\n"}),
                             APPROVED, TODAY)
        self.assertTrue(any("no image reference" in e for e in errors), errors)

    def test_no_table(self):
        errors, _ = self.check(table=False)
        self.assertTrue(any("docs/test-images.md" in e for e in errors), errors)


class ApprovedList(unittest.TestCase):
    def test_the_pinned_commit(self):
        sha = "a" * 40
        root = tree({"hack/hardened-images.env": f"# comment\nHARDENED_IMAGES_COMMIT={sha}\n"})
        self.assertEqual(ci.pinned_commit(root), sha)

    def test_a_pin_that_is_not_a_full_commit(self):
        root = tree({"hack/hardened-images.env": "HARDENED_IMAGES_COMMIT=main\n"})
        with self.assertRaises(ci.ListError):
            ci.pinned_commit(root)

    def test_approved_list_names_a_local_file(self):
        root = tree({"list.json": json.dumps(APPROVED)})
        self.assertEqual(ci.load_approved(root, {"APPROVED_LIST": os.path.join(root, "list.json")}), APPROVED)

    def test_a_list_with_no_images(self):
        root = tree({"list.json": json.dumps({"other": []})})
        with self.assertRaises(ci.ListError):
            ci.load_approved(root, {"APPROVED_LIST": os.path.join(root, "list.json")})


URL = ci.LIST_URL.format(commit="a" * 40)
LIST = json.dumps(APPROVED)


def http_error(code):
    return urllib.error.HTTPError(URL, code, "Backend.max_conn reached" if code == 503 else "error", {}, None)


class CutShort(io.BytesIO):
    """A body the peer closes part way: read() raises IncompleteRead, as http.client does."""

    def read(self, *args):
        raise http.client.IncompleteRead(b'{"images": [', 4096)


class Server:
    """A fake urlopen: it gives each request the next answer, an error to raise, the body or a body to answer with."""

    def __init__(self, *answers):
        self.answers, self.requests, self.waits = list(answers), 0, []

    def urlopen(self, url, timeout):
        self.requests += 1
        answer = self.answers.pop(0)
        if isinstance(answer, Exception):
            raise answer
        return io.BytesIO(answer.encode("utf-8")) if isinstance(answer, str) else answer

    def fetch(self):
        return ci.fetch(URL, urlopen=self.urlopen, sleep=self.waits.append)


class Fetch(unittest.TestCase):
    """The approved list's fetch tries again after an error a later try can cure, and only then."""

    def test_a_503_then_the_list(self):
        server = Server(http_error(503), LIST)
        self.assertEqual(server.fetch(), LIST)
        self.assertEqual(server.requests, 2)

    def test_a_429_a_timeout_and_a_reset_connection_are_tried_again(self):
        server = Server(http_error(429), urllib.error.URLError(TimeoutError("timed out")),
                        ConnectionResetError(104, "Connection reset by peer"), LIST)
        self.assertEqual(server.fetch(), LIST)
        self.assertEqual(server.requests, 4)

    def test_a_body_cut_short_is_tried_again(self):
        server = Server(CutShort(), LIST)
        self.assertEqual(server.fetch(), LIST)
        self.assertEqual(server.requests, 2)

    def test_a_body_cut_short_on_every_try_is_a_list_error(self):
        server = Server(*[CutShort() for _ in range(4)])
        with self.assertRaises(ci.ListError) as cm:
            server.fetch()
        self.assertEqual((server.requests, server.waits), (4, [2, 4, 8]))
        self.assertIn(URL, str(cm.exception))

    def test_a_404_fails_at_once(self):
        server = Server(http_error(404), LIST)
        with self.assertRaises(ci.ListError) as cm:
            server.fetch()
        self.assertEqual((server.requests, server.waits), (1, []))
        self.assertIn(f"{URL}: HTTP Error 404", str(cm.exception))

    def test_a_503_on_every_try_fails_after_four_tries(self):
        server = Server(*[http_error(503)] * 5)
        with self.assertRaises(ci.ListError) as cm:
            server.fetch()
        self.assertEqual((server.requests, server.waits), (4, [2, 4, 8]))
        self.assertIn(URL, str(cm.exception))
        self.assertIn("HTTP Error 503: Backend.max_conn reached", str(cm.exception))


class Main(unittest.TestCase):
    def run_main(self, extra):
        files = {"hack/lab/a.yaml": f"image: {MICRO}\nimage: kindest/node:v1\nimage: {HTTPBIN}\n",
                 "docs/test-images.md": TABLE.format(rows=HTTPBIN_ROW),
                 "list.json": json.dumps(APPROVED)}
        files.update(extra)
        root = tree(files)
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = ci.main(["--root", root, "--today", "2026-12-22"], {"APPROVED_LIST": os.path.join(root, "list.json")})
        return rc, out.getvalue() + err.getvalue()

    def test_exit_0_when_clean(self):
        rc, out = self.run_main({})
        self.assertEqual(rc, 0, out)
        self.assertIn("0 refused", out)

    def test_exit_1_and_each_refused_image(self):
        rc, out = self.run_main({"hack/lab/b.yaml": "image: busybox\n"})
        self.assertEqual(rc, 1)
        self.assertIn("hack/lab/b.yaml:1: busybox: no registry named", out)


if __name__ == "__main__":
    unittest.main()
