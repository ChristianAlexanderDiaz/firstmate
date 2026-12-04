#!/usr/bin/env python3
"""Implementation of bin/fm-auto-merge.sh; that script's header owns the contract.

Usage: fm-auto-merge.py CONFIG_DIR DATA_DIR STATE_DIR BIN_DIR <subcommand> [args...]

The wrapper resolves the machine's root home and passes its config and data
directories, this home's state directory, and the bin directory holding
fm-github-read.sh. Everything here is deterministic: the deny list is fixed
path globs and keyword patterns, and no model judges anything.
"""

import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import time

CONFIG_NAME = "auto-merge.json"
LEDGER_NAME = "auto-merge.jsonl"
LEDGER_LOCK = ".auto-merge.lock"
SCHEMA = 1
MODES = ("off", "shadow")
CATEGORIES = ("migration", "money", "auth", "prod-config", "data-deletion", "design")
VERDICTS = ("would-auto-merge", "needs-you", "unknown")
AUTHORITIES = ("attended", "away", "external", "yolo", "away-grant")
WOULD, NEEDS, UNKNOWN = VERDICTS
GITHUB_PR = re.compile(
    r"https://github\.com/([A-Za-z0-9]|[A-Za-z0-9][A-Za-z0-9-]{0,37}[A-Za-z0-9])/([A-Za-z0-9._-]{1,100})/pull/([1-9][0-9]*)")
HEAD = re.compile(r"[0-9a-f]{40}|[0-9a-f]{64}")
TASK_ID = re.compile(r"[A-Za-z0-9_-][A-Za-z0-9._-]*")
MAX_PATTERN = 256
MAX_REASONS = 12
GITHUB_FILES_CAP = 3000
MIN_DECIDED = 5
BOARD_PROJECTS = 6

# The shipped deny list. A project's config may only add to it, never remove
# from it, so no project entry can exempt a category. Path globs match the
# changed path (with no "/", the file name at any depth; "**" spans folders);
# keywords are case-insensitive regular expressions matched against each
# added or removed line and each changed path, except in test files.
DEFAULT_RULES = {
    "migration": {
        "paths": ["**/migrations/**", "**/migration/**", "**/migrate/**", "*.sql",
                  "*.prisma", "**/supabase/schemas/**", "**/alembic/**", "**/drizzle/**",
                  "**/db/schema.*", "structure.sql"],
        "keywords": [r"\b(create|alter|drop|rename)\s+(table|column|index|schema|type|enum|function"
                     r"|policy|trigger|extension|view|database|sequence)\b"],
    },
    "money": {
        "paths": [],
        "keywords": [r"stripe", r"webhook", r"billing", r"payment", r"payout", r"refund",
                     r"entitlement", r"invoice", r"paypal", r"revenuecat", r"lemon\s?squeezy"],
    },
    "auth": {
        "paths": ["**/auth/**", "**/(auth)/**", "auth.*", "*-auth.*", "*_auth.*", "*.auth.*",
                  "**/oauth/**", "**/sso/**", "*.pem", "*.key", "*.p12", "*.pfx", "*.p8", "*.jks",
                  "*.keystore", "*.mobileprovision", "id_rsa*", "id_ed25519*", "id_ecdsa*",
                  "**/secrets/**", ".secrets*", "*secret*", "*credential*", "service-account*.json",
                  "serviceaccount*.json", "**/.github/workflows/**", "**/.github/actions/**",
                  "codeowners", ".gitlab-ci.yml", ".no-mistakes.yaml", "**/.no-mistakes/**",
                  "**/.greptile/**", "firestore.rules", "storage.rules", "database.rules.json"],
        "keywords": [r"passw(or)?d", r"secret", r"api[-_ ]?key", r"private[-_ ]?key",
                     r"access[-_ ]?token", r"refresh[-_ ]?token", r"client[-_ ]?secret",
                     r"service[-_ ]?role", r"\bjwt\b", r"oauth", r"\bsign[-_ ]?(in|up|out)\b",
                     r"\blog[-_ ]?(in|out)\b", r"supabase\.auth\b", r"\bauth\.(uid|jwt|role|users)\b",
                     r"row[-_ ]level[-_ ]security", r"\bsecurity\s+definer\b",
                     r"\b(grant|revoke)\s+(all|select|insert|update|delete|usage|execute)\b",
                     r"\bcors\b", r"csrf", r"\bpermissions?:"],
    },
    "prod-config": {
        "paths": [".env", ".env.*", "*.env", "**/.env/**", "vercel.json", "netlify.toml", "fly.toml",
                  "render.yaml", "railway.json", "railway.toml", "wrangler.toml", "wrangler.json",
                  "app.yaml", "procfile", "dockerfile*", "*.dockerfile", "docker-compose*",
                  "compose.yaml", "compose.yml", "*.tf", "*.tfvars", "**/terraform/**", "**/k8s/**",
                  "**/kubernetes/**", "**/helm/**", "**/supabase/config.toml", "next.config.*",
                  "eas.json", "app.config.*", "firebase.json", ".firebaserc", "serverless.yml",
                  "serverless.yaml", "cdk.json", "*production*", "**/config/prod/**"],
        "keywords": [r"process\.env\b", r"import\.meta\.env\b", r"\bdeno\.env\b",
                     r"\b(next|vite|expo)_public_"],
    },
    "data-deletion": {
        "paths": [],
        "keywords": [r"\bdrop\s+(table|column|schema|database|view|function|policy|trigger|type|index|bucket)\b",
                     r"\btruncate\s+table\b", r"\btruncate\s+\"?[a-z_][\w.\"]*\s*(;|cascade\b|restart\b)",
                     r"\bdelete\s+from\b", r"\.delete\(\s*\)", r"\.delete\(\s*\{", r"\bdelete_?many\b",
                     r"\bdelete_all\b", r"\bdestroy_all\b", r"\.remove\(\s*\[", r"\bdelete_?objects?\b",
                     r"\bdelete_?bucket\b", r"\bempty_?bucket\b", r"\bdelete_?user\b",
                     r"\bexport\s+(async\s+)?function\s+delete\b", r"\brm\s+-[a-z]*(rf|fr)[a-z]*\b",
                     r"\brmtree\b", r"\bfs\.rm(sync)?\(", r"\bshred\b",
                     r"\bgit\s+(clean\s+-[a-z]*f|reset\s+--hard|push\s+(-f\b|--force))",
                     r"\bdropdb\b", r"\bflush(all|db)\b", r"\bwipe\b"],
    },
    "design": {
        "paths": ["vision.md", "**/brand/**", "**/branding/**", "design-tokens*", "**/design-tokens/**"],
        "keywords": [],
    },
}

TEST_PATH = re.compile(
    r"(^|/)(tests?|__tests__|specs?|fixtures|__fixtures__|__mocks__|testdata|e2e)(/|$)"
    r"|\.(test|spec)\.[^/]+$|_test\.[^/]+$|(^|/)test_[^/]+\.py$|\.snap$", re.I)


class Refusal(Exception):
    """A request this command refuses; the message names what is wrong."""


class ReadFailure(Exception):
    """A forge read that produced no usable observation."""


def now():
    return int(time.time())


def die(message, code=1):
    print("error: " + message, file=sys.stderr)
    sys.exit(code)


# --- configuration ---------------------------------------------------------

def glob_regex(pattern):
    """Compile one path glob: no "/" matches the file name at any depth."""
    text = pattern[1:] if pattern.startswith("/") else pattern
    if text.endswith("/"):
        text += "**"
    anchored = "/" in text
    out, i = [], 0
    while i < len(text):
        if text.startswith("**/", i):
            out.append("(?:.*/)?")
            i += 3
        elif text.startswith("**", i):
            out.append(".*")
            i += 2
        elif text[i] == "*":
            out.append("[^/]*")
            i += 1
        elif text[i] == "?":
            out.append("[^/]")
            i += 1
        else:
            out.append(re.escape(text[i]))
            i += 1
    return anchored, re.compile("^" + "".join(out) + "$", re.I)


def check_pattern_list(where, value, keywords):
    if not isinstance(value, list):
        raise Refusal("%s must be a list" % where)
    for item in value:
        if not isinstance(item, str) or not item.strip() or len(item) > MAX_PATTERN \
                or any(ch in item for ch in "\0\n\r"):
            raise Refusal("%s holds an empty, overlong, or multi-line entry" % where)
        if keywords:
            try:
                re.compile(item, re.I)
            except re.error as error:
                raise Refusal("%s keyword %r is not a valid pattern: %s" % (where, item, error))
    return value


def load_config(config_dir):
    """Return the validated config, or None when the file is absent."""
    path = Path(config_dir) / CONFIG_NAME
    try:
        info = os.lstat(path)
    except FileNotFoundError:
        return None
    except OSError as error:
        raise Refusal("%s cannot be read: %s" % (path, error))
    if not stat.S_ISREG(info.st_mode):
        raise Refusal("%s must be a regular file, not a link or folder" % path)
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, ValueError) as error:
        raise Refusal("%s is not readable JSON: %s" % (path, error))
    if not isinstance(data, dict):
        raise Refusal("%s must hold one JSON object" % path)
    extra = set(data) - {"schemaVersion", "defaultMode", "projects"}
    if extra:
        raise Refusal("%s has unknown keys: %s" % (path, ", ".join(sorted(extra))))
    if data.get("schemaVersion") != SCHEMA:
        raise Refusal("%s needs \"schemaVersion\": %d" % (path, SCHEMA))
    default = data.get("defaultMode", "off")
    if default not in MODES:
        raise Refusal("%s defaultMode must be one of %s" % (path, ", ".join(MODES)))
    projects = data.get("projects", {})
    if not isinstance(projects, dict):
        raise Refusal("%s projects must be an object keyed by project name" % path)
    for name, entry in projects.items():
        where = "%s project %r" % (path, name)
        if not name or not isinstance(entry, dict):
            raise Refusal("%s must be an object" % where)
        extra = set(entry) - {"mode", "deny"}
        if extra:
            raise Refusal("%s has unknown keys: %s" % (where, ", ".join(sorted(extra))))
        mode = entry.get("mode", default)
        if mode == "on":
            raise Refusal("%s mode on is not available yet: no merge gate consults the rule,"
                          " so only off and shadow are accepted" % where)
        if mode not in MODES:
            raise Refusal("%s mode must be one of %s" % (where, ", ".join(MODES)))
        deny = entry.get("deny", {})
        if not isinstance(deny, dict):
            raise Refusal("%s deny must be an object keyed by category" % where)
        for category, lists in deny.items():
            if category not in CATEGORIES:
                raise Refusal("%s names unknown category %r (known: %s)"
                              % (where, category, ", ".join(CATEGORIES)))
            if not isinstance(lists, dict) or set(lists) - {"paths", "keywords"}:
                raise Refusal("%s deny %s takes only paths and keywords" % (where, category))
            check_pattern_list("%s deny %s paths" % (where, category), lists.get("paths", []), False)
            check_pattern_list("%s deny %s keywords" % (where, category), lists.get("keywords", []), True)
    return {"defaultMode": default, "projects": projects}


def project_mode(config, project):
    if config is None:
        return "off"
    entry = config["projects"].get(project, {})
    return entry.get("mode", config["defaultMode"])


def effective_rules(config, project):
    rules = {}
    extra = {} if config is None else config["projects"].get(project, {}).get("deny", {})
    for category in CATEGORIES:
        base = DEFAULT_RULES[category]
        add = extra.get(category, {})
        rules[category] = {
            "paths": list(base["paths"]) + [p for p in add.get("paths", []) if p not in base["paths"]],
            "keywords": list(base["keywords"]) + [k for k in add.get("keywords", []) if k not in base["keywords"]],
        }
    return rules


def rules_digest(rules):
    canonical = json.dumps(rules, sort_keys=True, separators=(",", ":"))
    return "sha256:" + hashlib.sha256(canonical.encode("utf-8")).hexdigest()


class Matcher:
    def __init__(self, rules):
        self.paths = [(category, pattern) + glob_regex(pattern)
                      for category in CATEGORIES for pattern in rules[category]["paths"]]
        self.keywords = [(category, pattern, re.compile(pattern, re.I))
                         for category in CATEGORIES for pattern in rules[category]["keywords"]]


# --- the change ------------------------------------------------------------

class FileChange:
    def __init__(self, path, old_path=None, status="modified"):
        self.path = path
        self.old_path = old_path
        self.status = status
        self.lines = []
        self.complete = True
        self.blob = None

    def paths(self):
        return [p for p in (self.old_path, self.path) if p]


def unquote_git_path(text):
    if not (len(text) >= 2 and text[0] == '"' and text[-1] == '"'):
        return text
    raw, out, i = text[1:-1], bytearray(), 0
    simple = {"n": 10, "t": 9, "r": 13, '"': 34, "\\": 92, "a": 7, "b": 8, "f": 12, "v": 11}
    while i < len(raw):
        ch = raw[i]
        if ch == "\\" and i + 1 < len(raw):
            nxt = raw[i + 1]
            if nxt in simple:
                out.append(simple[nxt])
                i += 2
                continue
            if re.match(r"[0-7]{3}", raw[i + 1:i + 4]):
                out.append(int(raw[i + 1:i + 4], 8))
                i += 4
                continue
        out.extend(ch.encode("utf-8"))
        i += 1
    return out.decode("utf-8", "replace")


def header_path(text, prefix):
    text = unquote_git_path(text.rstrip("\t").strip())
    if text == "/dev/null":
        return None
    return text[len(prefix):] if text.startswith(prefix) else text


def parse_unified_diff(text):
    """Parse a diff in git's format (git diff, gh pr diff) into file changes."""
    files, current, in_hunk = [], None, False
    for raw in text.splitlines():
        if raw.startswith("diff --git "):
            current = FileChange(None)
            files.append(current)
            in_hunk = False
            header = raw[len("diff --git "):]
            if not header.startswith('"'):
                halves = [i for i in range(len(header)) if header.startswith(" b/", i)]
                for i in halves:
                    if header[:i] == "a/" + header[i + 3:]:
                        halves = [i]
                        break
                if halves and header.startswith("a/"):
                    current.old_path = header[2:halves[0]]
                    current.path = header[halves[0] + 3:]
            continue
        if current is None:
            continue
        if not in_hunk:
            if raw.startswith("--- "):
                current.old_path = header_path(raw[4:], "a/")
                if current.old_path is None:
                    current.status = "added"
            elif raw.startswith("+++ "):
                current.path = header_path(raw[4:], "b/")
                if current.path is None:
                    current.status = "removed"
                    current.path = current.old_path
            elif raw.startswith("rename from "):
                current.old_path = unquote_git_path(raw[len("rename from "):])
                current.status = "renamed"
            elif raw.startswith("rename to "):
                current.path = unquote_git_path(raw[len("rename to "):])
                current.status = "renamed"
            elif raw.startswith("new file mode"):
                current.status = "added"
            elif raw.startswith("deleted file mode"):
                current.status = "removed"
            elif raw.startswith("@@"):
                in_hunk = True
            continue
        if raw.startswith("+"):
            current.lines.append(("+", raw[1:]))
        elif raw.startswith("-"):
            current.lines.append(("-", raw[1:]))
    for change in files:
        if change.path is None:
            change.path = change.old_path
        # Like GitHub's listing, only a rename keeps a second name.
        if change.status != "renamed" or change.old_path == change.path:
            change.old_path = None
    files = [change for change in files if change.path]
    if not files and text.strip():
        raise ReadFailure("the input is not a diff in git's format")
    return files


def parse_github_files(pages):
    """Parse GitHub's pull request files listing (a --slurp array of pages)."""
    if not isinstance(pages, list):
        raise ReadFailure("GitHub returned an unexpected files listing")
    entries = []
    for page in pages:
        if not isinstance(page, list):
            raise ReadFailure("GitHub returned an unexpected files page")
        entries.extend(page)
    files = []
    for entry in entries:
        if not isinstance(entry, dict) or not isinstance(entry.get("filename"), str):
            raise ReadFailure("GitHub returned a file entry without a name")
        status = entry.get("status", "modified")
        old = entry.get("previous_filename") if isinstance(entry.get("previous_filename"), str) else None
        change = FileChange(entry["filename"], old, status if isinstance(status, str) else "modified")
        patch = entry.get("patch")
        if isinstance(patch, str):
            for raw in patch.splitlines():
                if raw.startswith("+"):
                    change.lines.append(("+", raw[1:]))
                elif raw.startswith("-"):
                    change.lines.append(("-", raw[1:]))
        else:
            # GitHub omits the patch of a binary file and of one too large to
            # show. A binary file reports no added or removed lines; anything
            # else without a patch could not be read in full.
            counted = entry.get("additions", 0) or entry.get("deletions", 0)
            change.complete = not counted
            change.blob = entry.get("sha") if isinstance(entry.get("sha"), str) else None
        files.append(change)
    return files, len(entries) >= GITHUB_FILES_CAP


def fingerprint(files):
    """A digest of what the change adds and removes, unmoved by a rebase."""
    canonical = sorted(
        [change.old_path or "", change.path, change.status,
         ["%s%s" % line for line in change.lines], change.blob or ""]
        for change in files)
    blob = json.dumps(canonical, sort_keys=True, separators=(",", ":"))
    return "sha256:" + hashlib.sha256(blob.encode("utf-8")).hexdigest()


# --- classification --------------------------------------------------------

def deny_reasons(matcher, files):
    reasons, seen = [], set()

    def hit(category, kind, pattern, path, line=None):
        key = (category, pattern, path)
        if key in seen:
            return
        seen.add(key)
        reason = {"gate": "deny", "category": category, "match": kind, "pattern": pattern, "file": path}
        if line is not None:
            reason["line"] = line[:160]
        reasons.append(reason)

    for change in files:
        for path in change.paths():
            name = path.rsplit("/", 1)[-1]
            for category, pattern, anchored, regex in matcher.paths:
                if regex.match(path if anchored else name):
                    hit(category, "path", pattern, path)
        if any(TEST_PATH.search(path) for path in change.paths()):
            continue
        for category, pattern, regex in matcher.keywords:
            for path in change.paths():
                if regex.search(path):
                    hit(category, "keyword", pattern, path)
            for sign, text in change.lines:
                if regex.search(text):
                    hit(category, "keyword", pattern, change.path, sign + text)
                    break
    return reasons


def verdict_of(reasons):
    if any(reason["gate"] == "read" for reason in reasons):
        return UNKNOWN
    return NEEDS if reasons else WOULD


def summarize(reasons):
    categories = sorted({r["category"] for r in reasons if r["gate"] == "deny"},
                        key=CATEGORIES.index)
    gates = sorted({r["gate"] for r in reasons})
    return categories, gates


def classify(matcher, files, mode, reviewed, truncated):
    reasons = []
    if truncated or any(not change.complete for change in files):
        reasons.append({"gate": "read", "detail": "part of the change was too large to read"})
    reasons.extend(deny_reasons(matcher, files))
    if not reviewed:
        if mode == "direct-PR":
            detail = "no separate review is recorded for this exact version"
        elif mode == "no-mistakes":
            detail = "the validation pipeline did not report this exact version ready"
        else:
            detail = "this delivery mode has no independent review"
        reasons.append({"gate": "review", "detail": detail})
    return reasons


def result_object(reasons, change=None, head=None):
    verdict = verdict_of(reasons)
    categories, gates = summarize(reasons)
    result = {"verdict": verdict, "categories": categories, "gates": gates,
              "reasons": reasons[:MAX_REASONS], "reasonCount": len(reasons)}
    if change:
        result["change"] = change
    if head:
        result["head"] = head
    return result


# --- task records, forge reads, and the ledger -----------------------------

def read_meta(state_dir, task):
    if not TASK_ID.fullmatch(task):
        raise Refusal("invalid task id")
    path = Path(state_dir) / (task + ".meta")
    try:
        info = os.lstat(path)
    except OSError:
        raise Refusal("task %s has no readable record" % task)
    if not stat.S_ISREG(info.st_mode):
        raise Refusal("task %s record is not a regular file" % task)
    values = {}
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        if "=" in line:
            key, value = line.split("=", 1)
            values[key] = value
    project = values.get("project", "").rstrip("/")
    if not project:
        raise Refusal("task %s record names no project" % task)
    values["project_name"] = project.rsplit("/", 1)[-1]
    return values


def github_parts(url):
    match = GITHUB_PR.fullmatch(url or "")
    if not match or "--" in match.group(1) or match.group(2) in (".", ".."):
        return None
    return match.group(1), match.group(2), match.group(3)


class Forge:
    def __init__(self, bin_dir):
        self.reader = str(Path(bin_dir) / "fm-github-read.sh")

    def run(self, *args):
        try:
            result = subprocess.run([self.reader, *args], stdout=subprocess.PIPE,
                                    stderr=subprocess.PIPE, text=True, timeout=120)
        except (OSError, subprocess.TimeoutExpired) as error:
            raise ReadFailure("GitHub read could not run: %s" % error)
        if result.returncode == 75:
            raise ReadFailure("GitHub reads are waiting on the rate limit")
        if result.returncode:
            detail = (result.stderr.strip().splitlines() or ["exit %d" % result.returncode])[-1]
            raise ReadFailure("GitHub read failed: %s" % detail[:200])
        return result.stdout

    def head(self, url):
        value = self.run("fresh-head", url).strip()
        if not HEAD.fullmatch(value):
            raise ReadFailure("GitHub returned no head version")
        return value

    def files(self, url):
        owner, repo, number = github_parts(url)
        endpoint = "repos/%s/%s/pulls/%s/files?per_page=100" % (owner, repo, number)
        try:
            pages = json.loads(self.run("fresh", "api", endpoint, "--paginate", "--slurp"))
        except ValueError:
            raise ReadFailure("GitHub returned an unreadable files listing")
        return parse_github_files(pages)

    def state(self, url):
        try:
            data = json.loads(self.run("read", "pr", "view", url, "--json", "state,mergedAt,headRefOid"))
        except ValueError:
            raise ReadFailure("GitHub returned an unreadable pull request state")
        if not isinstance(data, dict) or data.get("state") not in ("OPEN", "CLOSED", "MERGED"):
            raise ReadFailure("GitHub returned no pull request state")
        return data


def read_exact(forge, url, expected=None):
    """Read the change at one head; the head is read on both sides of the files."""
    before = forge.head(url)
    if expected and before != expected:
        raise ReadFailure("the change is now at another version")
    files, truncated = forge.files(url)
    after = forge.head(url)
    if after != before:
        raise ReadFailure("the change moved to another version while it was read")
    return before, files, truncated


def ledger_path(data_dir):
    return Path(data_dir) / LEDGER_NAME


def ledger_rows(data_dir):
    path = ledger_path(data_dir)
    try:
        info = os.lstat(path)
    except FileNotFoundError:
        return [], 0
    if not stat.S_ISREG(info.st_mode):
        raise Refusal("%s must be a regular file" % path)
    rows, bad = [], 0
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        if not line.strip():
            continue
        try:
            row = json.loads(line)
        except ValueError:
            bad += 1
            continue
        if isinstance(row, dict) and row.get("v") == 1 and isinstance(row.get("event"), str):
            rows.append(row)
        else:
            bad += 1
    return rows, bad


def ledger_append(data_dir, row):
    directory = Path(data_dir)
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    if directory.is_symlink() or not directory.is_dir():
        raise Refusal("%s must be a folder" % directory)
    line = (json.dumps(row, sort_keys=True, separators=(",", ":")) + "\n").encode("utf-8")
    flags = os.O_CREAT | getattr(os, "O_NOFOLLOW", 0)
    lock = os.open(directory / LEDGER_LOCK, os.O_RDWR | flags, 0o600)
    try:
        fcntl.flock(lock, fcntl.LOCK_EX)
        fd = os.open(ledger_path(directory), os.O_WRONLY | os.O_APPEND | flags, 0o600)
        try:
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
                raise Refusal("%s must be a single-link regular file" % ledger_path(directory))
            os.write(fd, line)
            os.fsync(fd)
        finally:
            os.close(fd)
    finally:
        os.close(lock)


def reviewed_for(rows, mode, url, head, ready_now):
    """The independent-review gate for one exact head of one change."""
    if mode == "no-mistakes":
        return ready_now or any(r.get("event") == "tag" and r.get("source") == "ready"
                                and r.get("pr") == url and r.get("head") == head for r in rows)
    if mode == "direct-PR":
        return any(r.get("event") == "review" and r.get("result") == "clean"
                   and r.get("pr") == url and r.get("head") == head for r in rows)
    return False


# --- subcommands -----------------------------------------------------------

def cmd_policy(ctx, args):
    if len(args) != 1:
        raise Refusal("usage: policy <project>")
    print(project_mode(load_config(ctx["config"]), args[0]))


def cmd_rules(ctx, args):
    if len(args) != 1:
        raise Refusal("usage: rules <project>")
    rules = effective_rules(load_config(ctx["config"]), args[0])
    print(json.dumps({"project": args[0], "digest": rules_digest(rules), "rules": rules}, indent=2))


def cmd_classify(ctx, args):
    if not args:
        raise Refusal("usage: classify <project> --mode <mode> [--reviewed] < diff")
    project, mode, reviewed, rest = args[0], None, False, args[1:]
    while rest:
        if rest[0] == "--mode" and len(rest) >= 2:
            mode, rest = rest[1], rest[2:]
        elif rest[0] == "--reviewed":
            reviewed, rest = True, rest[1:]
        else:
            raise Refusal("unknown classify option %r" % rest[0])
    if mode not in ("no-mistakes", "direct-PR", "local-only"):
        raise Refusal("classify needs --mode no-mistakes, direct-PR, or local-only")
    rules = effective_rules(load_config(ctx["config"]), project)
    try:
        files = parse_unified_diff(sys.stdin.read())
    except ReadFailure as error:
        reasons = [{"gate": "read", "detail": str(error)}]
        print(json.dumps(result_object(reasons), sort_keys=True))
        return 1
    # A what-if reading: the pipeline is no-mistakes' review, while direct-PR
    # work needs --reviewed to stand for a recorded separate review.
    passed = reviewed if mode == "direct-PR" else mode == "no-mistakes"
    reasons = classify(Matcher(rules), files, mode, passed, False)
    result = result_object(reasons, fingerprint(files))
    print(json.dumps(result, sort_keys=True))
    return 0 if result["verdict"] == WOULD else 1


def tag_task(ctx, task, meta, config, source, expected_head=None):
    """Classify a task's recorded change and append its tag row."""
    project = meta["project_name"]
    url = meta.get("pr", "")
    mode = meta.get("mode", "")
    rules = effective_rules(config, project)
    row = {"v": 1, "event": "tag", "at": now(), "task": task, "project": project, "pr": url or None,
           "mode": mode, "yolo": meta.get("yolo", "off") or "off", "policy": project_mode(config, project),
           "rules": rules_digest(rules), "source": source, "head": None, "change": None}
    if not url:
        raise Refusal("task %s has no recorded change to tag" % task)
    if github_parts(url) is None:
        reasons = [{"gate": "forge", "detail": "firstmate reads only GitHub changes for this rule"}]
    else:
        try:
            head, files, truncated = read_exact(ctx["forge"], url, expected_head)
        except ReadFailure as error:
            reasons = [{"gate": "read", "detail": str(error)}]
        else:
            rows, _ = ledger_rows(ctx["data"])
            ready_now = source == "ready"
            reviewed = reviewed_for(rows, mode, url, head, ready_now)
            reasons = classify(Matcher(rules), files, mode, reviewed, truncated)
            row["head"], row["change"] = head, fingerprint(files)
    result = result_object(reasons)
    row.update(verdict=result["verdict"], categories=result["categories"], gates=result["gates"],
               reasons=result["reasons"], reasonCount=result["reasonCount"])
    ledger_append(ctx["data"], row)
    return row


def cmd_tag(ctx, args):
    if len(args) != 1:
        raise Refusal("usage: tag <task-id>")
    config = load_config(ctx["config"])
    if config is None:
        return 0
    meta = read_meta(ctx["state"], args[0])
    if project_mode(config, meta["project_name"]) == "off":
        return 0
    row = tag_task(ctx, args[0], meta, config, "ready")
    print("%s %s %s%s" % (row["verdict"], row["project"], row["pr"],
                          (" (" + ", ".join(row["categories"] + [g for g in row["gates"] if g != "deny"]) + ")")
                          if row["verdict"] != WOULD else ""))
    return 0


def cmd_review(ctx, args):
    if len(args) != 4 or args[2] not in ("clean", "findings"):
        raise Refusal("usage: review <task-id> <head> clean|findings <report-file>")
    task, head, result, report = args
    if not HEAD.fullmatch(head):
        raise Refusal("the head must be a full commit id")
    config = load_config(ctx["config"])
    meta = read_meta(ctx["state"], task)
    if project_mode(config, meta["project_name"]) == "off":
        raise Refusal("the auto-merge rule is off for %s, so there is nothing to record" % meta["project_name"])
    if meta.get("mode") != "direct-PR":
        raise Refusal("a separate review is recorded only for direct-PR work")
    url = meta.get("pr", "")
    if github_parts(url) is None:
        raise Refusal("task %s has no recorded GitHub change" % task)
    path = Path(report)
    try:
        info = os.lstat(path)
    except OSError:
        raise Refusal("the review report %s does not exist" % report)
    if not stat.S_ISREG(info.st_mode):
        raise Refusal("the review report must be a regular file")
    digest = hashlib.sha256(path.read_bytes()).hexdigest()
    ledger_append(ctx["data"], {"v": 1, "event": "review", "at": now(), "task": task,
                                "project": meta["project_name"], "pr": url, "head": head,
                                "result": result, "report": str(path.resolve()), "reportSha256": digest})
    row = tag_task(ctx, task, meta, config, "review", head)
    print("%s %s %s" % (row["verdict"], row["project"], row["pr"]))
    return 0


def cmd_landed(ctx, args):
    if len(args) != 3:
        raise Refusal("usage: landed <task-id> <pr-url> <authority>")
    task, url, authority = args
    authority = authority or "attended"
    if authority not in AUTHORITIES:
        raise Refusal("unknown merge authority %r" % authority)
    config = load_config(ctx["config"])
    if config is None:
        return 0
    meta = read_meta(ctx["state"], task)
    if project_mode(config, meta["project_name"]) == "off":
        return 0
    ledger_append(ctx["data"], {"v": 1, "event": "landed", "at": now(), "task": task,
                                "project": meta["project_name"], "pr": url, "authority": authority,
                                "yolo": meta.get("yolo", "off") or "off"})
    return 0


def cmd_check(ctx, args):
    if len(args) != 3:
        raise Refusal("usage: check <task-id> <pr-url> <head>")
    task, url, head = args
    if not HEAD.fullmatch(head):
        raise Refusal("the head must be a full commit id")
    config = load_config(ctx["config"])
    meta = read_meta(ctx["state"], task)
    if meta.get("pr") != url:
        raise Refusal("task %s records a different change than %s" % (task, url))
    rules = effective_rules(config, meta["project_name"])
    if github_parts(url) is None:
        result = result_object([{"gate": "forge", "detail": "firstmate reads only GitHub changes for this rule"}])
    else:
        try:
            _, files, truncated = read_exact(ctx["forge"], url, head)
        except ReadFailure as error:
            result = result_object([{"gate": "read", "detail": str(error)}], head=head)
        else:
            rows, _ = ledger_rows(ctx["data"])
            reviewed = reviewed_for(rows, meta.get("mode", ""), url, head, False)
            reasons = classify(Matcher(rules), files, meta.get("mode", ""), reviewed, truncated)
            result = result_object(reasons, fingerprint(files), head)
    print(json.dumps(result, sort_keys=True))
    return 0 if result["verdict"] == WOULD else 1


# --- the comparison --------------------------------------------------------

def compare(ctx, since):
    rows, bad = ledger_rows(ctx["data"])
    rows = [r for r in rows if isinstance(r.get("at"), int) and r["at"] >= since]
    by_pr = {}
    for row in rows:
        url = row.get("pr")
        if isinstance(url, str) and url:
            by_pr.setdefault(url, []).append(row)
    changes = []
    for url, group in sorted(by_pr.items()):
        group.sort(key=lambda r: r["at"])
        tags = [r for r in group if r.get("event") == "tag"]
        if not tags:
            continue
        ready = [r for r in tags if r.get("source") == "ready"] or tags
        first = next((r for r in ready if r.get("head")), ready[0])
        if not isinstance(first.get("project"), str) or not first["project"]:
            continue
        decisive = [r for r in tags if r.get("head") and r.get("head") == first.get("head")] or [first]
        tag = decisive[-1]
        landed = [r for r in group if r.get("event") == "landed"]
        entry = {"pr": url, "project": first.get("project"), "task": first.get("task"),
                 "verdict": tag.get("verdict"), "categories": tag.get("categories", []),
                 "gates": tag.get("gates", []), "yolo": first.get("yolo", "off"),
                 "authority": landed[-1].get("authority") if landed else None}
        entry["outcome"], entry["call"] = outcome_of(ctx, url, tag, entry)
        entry["match"] = match_of(entry)
        changes.append(entry)
    projects = {}
    for entry in changes:
        summary = projects.setdefault(entry["project"], {
            "project": entry["project"], "changes": 0, "decided": 0, "matched": 0, "missed": 0,
            "extraAsks": 0, "notJudged": 0, "firstmateCalls": 0, "open": 0, "askCategories": {}})
        summary["changes"] += 1
        key = {"matched-safe": "matched", "matched-asked": "matched", "missed": "missed",
               "extra-ask": "extraAsks"}.get(entry["match"])
        if key:
            summary[key] += 1
            summary["decided"] += 1
        elif entry["match"] == "firstmate-call":
            summary["firstmateCalls"] += 1
        elif entry["match"] == "open":
            summary["open"] += 1
        else:
            summary["notJudged"] += 1
        if entry["match"] == "extra-ask":
            for name in entry["categories"] + [g for g in entry["gates"] if g != "deny"]:
                summary["askCategories"][name] = summary["askCategories"].get(name, 0) + 1
    for summary in projects.values():
        summary["recommend"] = "yes" if summary["decided"] >= MIN_DECIDED and not summary["missed"] else "no"
    return {"since": since, "unreadableRows": bad, "projects": sorted(projects.values(), key=lambda s: (-s["decided"], s["project"])),
            "changes": changes}


def outcome_of(ctx, url, tag, entry):
    """The final state of one change and whose call it was."""
    if github_parts(url) is None:
        return "unknown", None
    try:
        state = ctx["forge"].state(url)
    except ReadFailure:
        return "unknown", None
    if state["state"] == "OPEN":
        return "open", None
    if state["state"] == "CLOSED":
        return "turned-down", "captain"
    firstmate = entry["yolo"] == "on" or entry["authority"] in ("away", "yolo", "away-grant")
    if not tag.get("change"):
        return "landed", "firstmate" if firstmate else "captain"
    try:
        files, truncated = ctx["forge"].files(url)
    except ReadFailure:
        return "landed", "firstmate" if firstmate else "captain"
    if truncated:
        return "landed", "firstmate" if firstmate else "captain"
    same = fingerprint(files) == tag["change"]
    return ("landed-as-shown" if same else "changed-first"), ("firstmate" if firstmate else "captain")


def match_of(entry):
    if entry["outcome"] == "open":
        return "open"
    if entry["call"] == "firstmate":
        return "firstmate-call"
    if entry["verdict"] not in (WOULD, NEEDS) or entry["outcome"] in ("unknown", "landed"):
        return "not-judged"
    accepted = entry["outcome"] == "landed-as-shown"
    if entry["verdict"] == WOULD:
        return "matched-safe" if accepted else "missed"
    return "extra-ask" if accepted else "matched-asked"


def cmd_compare(ctx, args):
    since = parse_since(args)
    print(json.dumps(compare(ctx, since), indent=2, sort_keys=True))


def parse_since(args):
    if not args:
        return 0
    if len(args) == 2 and args[0] == "--since" and re.fullmatch(r"[0-9]{1,12}", args[1]):
        return int(args[1])
    raise Refusal("usage: [--since <epoch-seconds>]")


# --- the comparison board --------------------------------------------------

CATEGORY_WORDS = {
    "migration": "database changes", "money": "money", "auth": "sign-in and keys",
    "prod-config": "live settings", "data-deletion": "deleting data", "design": "design calls",
    "review": "no separate review", "read": "could not read it", "forge": "another code host",
}


def display_name(project):
    """A project name in board words: no code marks, no run-together humps."""
    words = re.sub(r"(?<=[a-z0-9])(?=[A-Z])", " ", project)
    return re.sub(r"[\s_/\\`.]+", " ", words).strip() or "project"


def question_key(project, used):
    base = "project-" + (re.sub(r"[^A-Za-z0-9.-]+", "-", project).strip("-.").lower() or "x")
    base = base[:120]
    key, n = base, 2
    while key in used:
        key, n = "%s-%d" % (base, n), n + 1
    used.add(key)
    return key


def board_payload(report, picture_file):
    projects = [p for p in report["projects"] if p["decided"]]
    if not projects:
        raise Refusal("nothing to compare yet: no change has both a tag and your call")
    used, changes, questions = set(), [], []
    for summary in projects:
        name = display_name(summary["project"])
        key = question_key(summary["project"], used)
        changes.append({"question": key})
        if summary["missed"]:
            why = "It marked a change safe that you then changed or stopped."
        elif summary["decided"] < MIN_DECIDED:
            why = "There were too few of your calls to trust it yet."
        else:
            why = "Every change it marked safe is one you landed as it was."
        asked = ", ".join("%s (%d)" % (CATEGORY_WORDS.get(k, k), v) for k, v in
                          sorted(summary["askCategories"].items(), key=lambda kv: (-kv[1], kv[0]))[:3])
        note = ("%d of your calls judged: %d matched, %d marked safe that you changed or stopped, %d asked"
                " you about a change you landed as it was." % (summary["decided"], summary["matched"],
                                                               summary["missed"], summary["extraAsks"]))
        if asked:
            note += " Those asks came from " + asked + "."
        questions.append({
            "key": key,
            "question": "Should firstmate land safe changes in %s on its own?" % name,
            "options": [
                {"value": "yes", "label": "Yes", "detail": "Safe changes in %s land without asking you first." % name},
                {"value": "no", "label": "No", "detail": "Every change in %s keeps waiting for your word." % name},
            ],
            "recommended": summary["recommend"],
            "why": why,
            "note": note,
            "requires_explicit": ["merge"],
        })
    changes.append({"say": "Changes about money, sign-in, data, live settings or design always wait for you."})
    detail = ["Comparison of the auto-merge rule's shadow tags with the captain's calls."]
    for summary in report["projects"]:
        detail.append("%s: %d tagged, %d judged, %d matched, %d missed, %d extra asks, %d firstmate calls,"
                      " %d open, %d not judged" % (summary["project"], summary["changes"], summary["decided"],
                                                   summary["matched"], summary["missed"], summary["extraAsks"],
                                                   summary["firstmateCalls"], summary["open"], summary["notJudged"]))
    for entry in report["changes"]:
        if entry["match"] in ("missed", "extra-ask"):
            detail.append("%s %s: tagged %s (%s), outcome %s" % (
                entry["match"], entry["pr"], entry["verdict"],
                ", ".join(entry["categories"] + [g for g in entry["gates"] if g != "deny"]) or "clean",
                entry["outcome"]))
    payload = {
        "schema": "fm-plan-board.v3",
        "ticket": "TOOL-186",
        "title": "safe changes that land on their own",
        "tldr": ("For a week firstmate marked each finished change as safe to land alone or as one for you,"
                 " while you decided as usual. This shows how often its marks matched your calls in each project."),
        "words": {"quote": "if Kun agrees, let's just do this auto-merge strategy", "from": "You, on Dec 3"},
        "plans": [{
            "changes": changes,
            "seen": "safe changes in the projects you picked land on their own, and you get one line about each.",
            "touches": ["Which finished changes wait for you"],
            "wont": ["Land money, sign-in, data or design changes without you"],
            "risk": ["A change marked safe could still be one you would have changed."],
            "undo": ["Any project can go back to asking you first."],
            "done": ["A safe change in a picked project lands without asking you",
                     "A risky change in that project still waits for your word"],
            "proof": "The first safe change that lands on its own, and a risky one that still asks you.",
            "questions": questions,
        }],
        "builder_detail": "\n".join(detail),
    }
    picture = board_picture(projects[:BOARD_PROJECTS])
    if picture:
        payload["picture"] = {
            "caption": "How its marks matched your calls",
            "file": picture_file,
            "alt": "One bar per project shows how many of your calls its marks matched or missed.",
        }
    return payload, picture


def board_picture(projects):
    top, row_height, left, right = 56, 26, 170, 512
    widest = max(p["decided"] for p in projects) or 1
    marks = ['<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 640 216">']
    legend = [("matched", "var(--accent)", "Matched your call"),
              ("missed", "var(--ink)", "Marked safe, you changed it"),
              ("extra", "var(--soft)", "Asked you, you landed it")]
    for i, (key, colour, label) in enumerate(legend):
        x = 8 + i * 210
        marks.append('<g id="pic-legend-%s"><title>%s</title>'
                     '<rect x="%d" y="12" width="12" height="12" fill="%s"/>'
                     '<text x="%d" y="23" font-size="12" fill="currentColor">%s</text></g>'
                     % (key, label, x, colour, x + 18, label))
    for i, summary in enumerate(projects):
        y = top + i * row_height
        name = display_name(summary["project"])[:26]
        marks.append('<text x="8" y="%d" font-size="12" fill="currentColor">%s</text>' % (y + 14, escape(name)))
        x = left
        for key, colour, count in (("matched", "var(--accent)", summary["matched"]),
                                   ("missed", "var(--ink)", summary["missed"]),
                                   ("extra", "var(--soft)", summary["extraAsks"])):
            if not count:
                continue
            width = max(2, round((right - left) * count / widest))
            marks.append('<rect id="pic-%s-%d" x="%d" y="%d" width="%d" height="16" fill="%s">'
                         '<title>%s: %d</title></rect>' % (key, i, x, y + 2, width, colour, escape(name), count))
            x += width
        marks.append('<text x="520" y="%d" font-size="12" fill="currentColor">%d of %d matched</text>'
                     % (y + 14, summary["matched"], summary["decided"]))
    marks.append("</svg>")
    return "\n".join(marks) + "\n"


def escape(text):
    return text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace('"', "&quot;")


def cmd_board(ctx, args):
    if not args:
        raise Refusal("usage: board <out-dir> [--since <epoch-seconds>]")
    out = Path(args[0])
    since = parse_since(args[1:])
    payload, picture = board_payload(compare(ctx, since), "picture.svg")
    out.mkdir(mode=0o700, parents=True, exist_ok=True)
    if picture:
        (out / "picture.svg").write_text(picture, encoding="utf-8")
    (out / "payload.json").write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
    print(str(out / "payload.json"))
    return 0


COMMANDS = {"policy": cmd_policy, "rules": cmd_rules, "classify": cmd_classify, "tag": cmd_tag,
            "review": cmd_review, "landed": cmd_landed, "check": cmd_check, "compare": cmd_compare,
            "board": cmd_board}


def main(argv):
    if len(argv) < 5 or argv[4] not in COMMANDS:
        die("usage: fm-auto-merge.sh <%s> ..." % "|".join(COMMANDS), 2)
    ctx = {"config": argv[0], "data": argv[1], "state": argv[2], "forge": Forge(argv[3])}
    try:
        return COMMANDS[argv[4]](ctx, argv[5:]) or 0
    except Refusal as error:
        die(str(error), 2 if str(error).startswith("usage:") else 1)
    except (OSError, ReadFailure) as error:
        die(str(error))


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
