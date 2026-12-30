#!/usr/bin/env python3
"""Story DX.5: every image the lab and the tests name is pinned by digest and approved.

    check_images.py [--root .]

Reads every file under hack/lab/, hack/test-cluster/ and test/ (not Markdown, not hack/lab/.state/ or test/openshift/.report/), finds each
image reference, and judges it:

  approved  named with its registry and by digest, and the digest is on Stakater's approved list:
            stakater/hardened-images approved/images.yaml, at the commit pinned in hack/hardened-images.env.
            The rule and its reasons are those of that repository's `scripts/approved.sh check`.
  platform  its repository is in the "Platform images" table of docs/test-images.md
  exempt    the exact reference is in the "Exemptions" table of docs/test-images.md, until its date
  refused   anything else: one line each, "path:line: reference: reason"

Exit 1 on a refused reference, on a stale table row, and on a scan that finds no reference at all; exit 2 when the
approved list can't be read. APPROVED_LIST=<file> (YAML or JSON, approved.sh's own setting) reads the list from a
file instead of the pinned commit. Standard library only, and yq to read the list's YAML.
"""

import argparse
import collections
import datetime
import http.client
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

SCOPE = ("hack/lab", "hack/test-cluster", "test")
SKIP_DIRS = ("hack/lab/.state", "test/openshift/.report")
TABLE = "docs/test-images.md"
PIN = "hack/hardened-images.env"
LIST_URL = "https://raw.githubusercontent.com/stakater/hardened-images/{commit}/approved/images.yaml"
MAX_DAYS = 90
RETRY_WAITS = (2, 4, 8)  # seconds before the 2nd, 3rd and 4th try of the list's fetch

Found = collections.namedtuple("Found", "path line ref")
Row = collections.namedtuple("Row", "key why follow_up until line")


class ListError(Exception):
    """The approved list can't be read."""


# ---------------------------------------------------------------- the rule (approved.sh check, why_not)

def split_ref(ref):
    """(repository, tag, digest) of a reference, as approved.sh splits it."""
    name, _, digest = ref.partition("@")
    if ":" in name.rsplit("/", 1)[-1]:
        repo, tag = name.rsplit(":", 1)
    else:
        repo, tag = name, ""
    return repo, tag, digest


def repository(ref):
    return split_ref(ref)[0]


def why_not(ref, approved):
    """Why ref is not approved, or None if it is."""
    repo, tag, digest = split_ref(ref)
    if "." not in repo.split("/", 1)[0]:
        return "no registry named (a reference must say where it comes from)"
    if tag == "latest":
        return "tag latest (approve a digest, not a moving tag)"
    if not digest:
        return "not pinned by digest" + (f" (tag {tag} only)" if tag else "")
    entries = [e for e in approved.get("images") or [] if e.get("repository") == repo]
    if not entries:
        return f"not on the approved list ({repo})"
    if digest in (entries[0].get("dmap") or {}):
        return None
    return f"digest not approved for {entries[0].get('name')} ({digest})"


# ---------------------------------------------------------------- the scan

FORMS = (
    re.compile(r"""(?:^\s*(?:-\s+)?|[{,]\s*)image:\s*["']?([^\s"',}\]#]+)"""),  # YAML: image: x, { image: "x" }
    re.compile(r"""["']image["']\s*:\s*["']([^"']+)["']"""),               # JSON and Python: "image": "x"
    re.compile(r"""--image(?:=|\s+)["']?([^\s"']+)"""),                    # kubectl or oc: --image=x
    re.compile(r"""\b[A-Z0-9_]*(?:IMAGE|HUB)\s*=(?!=)\s*["']?([^\s"';)]+)"""),  # NODE_IMAGE=x, ECHO_IMAGE = "x"
    re.compile(r"""\$\{[A-Z0-9_]*(?:IMAGE|HUB):-([^}]+)\}"""),            # ${CURL_IMAGE:-x}
    re.compile(r"""(?<![A-Za-z0-9._/:-])([a-z0-9][a-z0-9._/:-]*@sha256:[0-9a-f]{64})"""),  # pinned, anywhere
)
DEFAULT = re.compile(r"\$\{\w+:-(.*)\}")
REF = re.compile(r"[a-z0-9][a-z0-9._/-]*(?::[0-9]+/[a-z0-9._/-]+)?(?::\w[\w.-]*)?(?:@sha256:[0-9a-f]{64})?")


def reference(value):
    """The image reference in a matched value, or None for a variable, a template or anything else."""
    m = DEFAULT.fullmatch(value)
    if m:
        value = m.group(1)
    value = value.strip("\"'")
    return value if REF.fullmatch(value) else None


def scan(root):
    """Every image reference in the scope, in file and line order."""
    found = []
    for top in SCOPE:
        for dirpath, dirnames, filenames in os.walk(os.path.join(root, top)):
            rel_dir = os.path.relpath(dirpath, root).replace(os.sep, "/")
            dirnames[:] = sorted(d for d in dirnames if f"{rel_dir}/{d}" not in SKIP_DIRS and d != "__pycache__")
            for name in sorted(filenames):
                if name.endswith(".md"):
                    continue
                rel = f"{rel_dir}/{name}"
                try:
                    with open(os.path.join(dirpath, name), encoding="utf-8") as f:
                        text = f.read()
                except UnicodeDecodeError:  # a binary file names no image in a form we read
                    continue
                for n, line in enumerate(text.splitlines(), 1):
                    seen = []
                    for form in FORMS:
                        for m in form.finditer(line):
                            ref = reference(m.group(1))
                            if ref and ref not in seen:
                                seen.append(ref)
                                found.append(Found(rel, n, ref))
    return found


# ---------------------------------------------------------------- docs/test-images.md

def read_table(root):
    """({platform repository: Row}, {exempt reference: Row}, [errors])."""
    path = os.path.join(root, TABLE)
    if not os.path.isfile(path):
        return {}, {}, [f"{TABLE}: missing; it holds the platform list and the exemptions"]
    platform, exempt, errors, section = {}, {}, [], None
    with open(path, encoding="utf-8") as f:
        lines = f.read().splitlines()
    for n, line in enumerate(lines, 1):
        if line.startswith("## "):
            title = line[3:].strip().lower()
            section = "platform" if title.startswith("platform") else "exempt" if title.startswith("exemption") else None
            continue
        if section is None or not line.startswith("|"):
            continue
        cells = [c.strip() for c in line.strip().strip("|").split("|")]
        m = re.fullmatch(r"`([^`]+)`", cells[0])
        if not m:  # the header and the separator
            continue
        key = m.group(1)
        if section == "platform":
            platform[key] = Row(key, cells[1] if len(cells) > 1 else "", "", "", n)
        elif len(cells) != 4:
            errors.append(f"{TABLE}:{n}: an exemption row has four cells: image, why, follow-up, until")
        else:
            exempt[key] = Row(key, cells[1], cells[2], cells[3], n)
    return platform, exempt, errors


def check_rows(platform, exempt, found, approved, today):
    errors = []
    named = {f.ref for f in found}
    repos = {repository(r) for r in named}
    for key, row in platform.items():
        if key not in repos:
            errors.append(f"{TABLE}:{row.line}: platform {key}: no file names it; remove the row")
    limit = today + datetime.timedelta(days=MAX_DAYS)
    for key, row in exempt.items():
        where = f"{TABLE}:{row.line}: exemption {key}"
        until = None
        if re.fullmatch(r"\d{4}-\d{2}-\d{2}", row.until):
            try:
                until = datetime.date.fromisoformat(row.until)
            except ValueError:
                pass
        if until is None:
            errors.append(f"{where}: until must be a date, YYYY-MM-DD, got {row.until!r}")
        elif until < today:
            errors.append(f"{where}: expired on {until}; end it, or renew it with a reason")
        elif until > limit:
            errors.append(f"{where}: until {until} is more than {MAX_DAYS} days ahead (at most {limit})")
        if not row.follow_up:
            errors.append(f"{where}: no follow-up; name the story or the step that ends it")
        if key not in named:
            errors.append(f"{where}: no file names it; remove the row")
        elif why_not(key, approved) is None:
            errors.append(f"{where}: approved now; remove the row")
    return errors


# ---------------------------------------------------------------- the check

def check(root, approved, today):
    """([errors], summary): the scan judged against the approved list and docs/test-images.md."""
    found = scan(root)
    platform, exempt, errors = read_table(root)
    if not found:
        errors.append(f"found no image reference in {', '.join(SCOPE)}: the scan is broken")
    counts = collections.Counter()
    for f in found:
        reason = why_not(f.ref, approved)
        if reason is None:
            counts["approved"] += 1
        elif repository(f.ref) in platform:
            counts["platform"] += 1
        elif f.ref in exempt:
            counts["exempt"] += 1
        else:
            counts["refused"] += 1
            errors.append(f"{f.path}:{f.line}: {f.ref}: {reason}")
    errors += check_rows(platform, exempt, found, approved, today)
    lines = [f"exempt until {r.until}: {r.key} ({r.follow_up})" for r in exempt.values()]
    lines.append(f"check_images: {len(found)} image references in {len({f.path for f in found})} files: "
                 f"{counts['approved']} approved, {counts['platform']} platform, {counts['exempt']} exempt, "
                 f"{counts['refused']} refused")
    return errors, "\n".join(lines)


# ---------------------------------------------------------------- the approved list

def pinned_commit(root):
    try:
        with open(os.path.join(root, PIN), encoding="utf-8") as f:
            text = f.read()
    except OSError as e:
        raise ListError(f"{PIN}: {e.strerror}") from e
    m = re.search(r"^HARDENED_IMAGES_COMMIT=([0-9a-f]{40})\s*$", text, re.M)
    if not m:
        raise ListError(f"{PIN}: needs HARDENED_IMAGES_COMMIT=<a full commit of stakater/hardened-images>")
    return m.group(1)


def parse_list(text, where):
    try:
        obj = json.loads(text)
    except ValueError:
        try:
            p = subprocess.run(["yq", "-o=json", "."], input=text, capture_output=True, text=True)
        except FileNotFoundError as e:
            raise ListError(f"{where}: needs yq to read YAML (make charts needs it too)") from e
        if p.returncode:
            raise ListError(f"{where}: yq could not read it: {p.stderr.strip()}")
        obj = json.loads(p.stdout)
    if not isinstance(obj, dict) or not isinstance(obj.get("images"), list) or not obj["images"]:
        raise ListError(f"{where}: not an approved list (no images)")
    return obj


def fetch(url, urlopen=urllib.request.urlopen, sleep=time.sleep):
    """The text at url. An HTTP status of 500 or more, a 429 or a network error (a timeout, a reset connection, a
    body cut short) is tried again after each wait of RETRY_WAITS; any other HTTP error fails at once."""
    tries = len(RETRY_WAITS) + 1
    for n in range(tries):
        if n:
            sleep(RETRY_WAITS[n - 1])
        try:
            with urlopen(url, timeout=60) as r:
                return r.read().decode("utf-8")
        except urllib.error.HTTPError as e:
            if e.code < 500 and e.code != 429:
                raise ListError(f"cannot fetch {url}: {e}") from e
            error = e
        except (OSError, http.client.HTTPException) as e:  # URLError, TimeoutError, ConnectionResetError, IncompleteRead
            error = e
    raise ListError(f"cannot fetch {url} in {tries} tries; the last: {error}") from error


def load_approved(root, env):
    """The approved list: APPROVED_LIST, or approved/images.yaml at the pinned commit (kept in the temp dir)."""
    local = env.get("APPROVED_LIST")
    if local:
        try:
            with open(local, encoding="utf-8") as f:
                return parse_list(f.read(), local)
        except OSError as e:
            raise ListError(f"APPROVED_LIST {local}: {e.strerror}") from e
    commit = pinned_commit(root)
    cache = os.path.join(tempfile.gettempdir(), "hardened-images-approved", f"{commit}.json")
    if os.path.isfile(cache):
        with open(cache, encoding="utf-8") as f:
            return parse_list(f.read(), cache)
    url = LIST_URL.format(commit=commit)
    obj = parse_list(fetch(url), url)
    os.makedirs(os.path.dirname(cache), exist_ok=True)
    tmp = f"{cache}.{os.getpid()}"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(obj, f)
    os.replace(tmp, cache)
    return obj


def main(argv=None, env=None):
    env = os.environ if env is None else env
    ap = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    ap.add_argument("--root", default=".")
    ap.add_argument("--today", type=datetime.date.fromisoformat, default=datetime.date.today(), help=argparse.SUPPRESS)
    args = ap.parse_args(argv)
    try:
        approved = load_approved(args.root, env)
        source = f"APPROVED_LIST {env['APPROVED_LIST']}" if env.get("APPROVED_LIST") else \
            f"hardened-images {pinned_commit(args.root)}"
    except ListError as e:
        print(f"check_images: {e}", file=sys.stderr)
        return 2
    errors, summary = check(args.root, approved, args.today)
    for e in errors:
        print(e)
    print(f"{summary}; approved list: {source}")
    if errors:
        print(f"check_images: {len(errors)} problem(s). The rule and how to pass it: {TABLE}", file=sys.stderr)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
