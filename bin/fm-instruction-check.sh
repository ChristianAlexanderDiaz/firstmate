#!/usr/bin/env bash
# fm-instruction-check.sh - validate the agent-facing instruction surface.
#
# Usage:
#   bin/fm-instruction-check.sh
#   bin/fm-instruction-check.sh --root <repo> [--max-words <n>]
#
# Every rule is structural and deterministic; none keyword-lints what prose says.
#
#   budget       AGENTS.md plus the description of every .agents/skills/*/SKILL.md
#                stays at or under the always-loaded word ceiling (default 9000,
#                the ceiling VISION.md states). Words are counted as `wc -w`
#                counts them; a folded description counts each word once.
#   frontmatter  every SKILL.md opens with front matter whose `name` equals its
#                directory, with a non-empty `description`, a boolean
#                `user-invocable`, and `metadata.internal: true`.
#   triggers     every skill can be reached without its description: it is
#                user-invocable, or AGENTS.md names it in backticks, or a skill
#                that is itself reachable names it. The audit-only
#                `agent-skill-trigger-index` never makes another skill reachable.
#   pointers     every backticked repository path (`bin/`, `.agents/skills/`,
#                `.github/`, `docs/`, `skills/`, `tests/`) in AGENTS.md and the
#                skill tree exists. A token holding a placeholder (<, >, *, $,
#                {) is not a path and is skipped.
#   style        Markdown prose holds one sentence per line and no em dash.
#                Front matter, fenced and indented code, tables, headings, block
#                quotes, and HTML lines are not prose and are skipped.
#
# The Markdown set is every tracked *.md when --root is the top of a git work
# tree, otherwise every *.md below it.
#
# Output: one `fm-instruction-check: ok words=<n> limit=<n> ...` line and exit 0,
# or one `fm-instruction-check: <rule>: <path>[:<line>]: <problem>` line per
# violation on stderr and exit 1. A usage error exits 2.
set -eu

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
exec python3 - "$@" <<'PY'
from __future__ import annotations

import argparse
import re
import subprocess
import sys
from pathlib import Path

DEFAULT_MAX_WORDS = 9000
INDEX_SKILL = "agent-skill-trigger-index"
BLOCK_SCALARS = {">", ">-", ">+", "|", "|-", "|+"}
CODE_SPAN_RE = re.compile(r"`[^`]*`")
SKILL_NAME_RE = re.compile(r"`/?([a-z0-9][a-z0-9-]*)`")
POINTER_RE = re.compile(r"`((?:bin|\.agents/skills|\.github|docs|skills|tests)/[^`\s]+)`")
LIST_MARKER_RE = re.compile(r"^\s*(?:[-*+]|\d+[.)])\s+")
ABBREVIATION_RE = re.compile(r"\b(?:e\.g|i\.e|etc|vs|cf|al|approx|resp|incl|excl|fig|sec|no)\.", re.IGNORECASE)
# A sentence end inside one physical line: a word, a closing mark, or a code
# span, then a terminator, then the start of another sentence.
SENTENCE_BREAK_RE = re.compile(r"(?:[a-z]{2}|[a-z][)\]\"']|\x00)[.!?][)\]\"']*\s+(?=[A-Z\x00\[])")
EM_DASH = chr(0x2014)


def front_matter(text: str) -> dict[str, str] | None:
    """The top-level fields of a leading front-matter block, or None without one."""
    if not text.startswith("---\n"):
        return None
    end = text.find("\n---", 4)
    if end < 0:
        return None
    fields: dict[str, list[str]] = {}
    key = None
    for raw in text[4:end].split("\n"):
        if not raw.strip():
            continue
        if raw[0] in " \t":
            if key is not None:
                fields[key].append(raw.strip())
            continue
        match = re.match(r"^([A-Za-z0-9_-]+):(?:\s+(.*))?$", raw)
        if not match:
            return None
        key = match.group(1)
        value = (match.group(2) or "").strip()
        if value in BLOCK_SCALARS:
            value = ""
        if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
            value = value[1:-1]
        fields[key] = [value] if value else []
    return {name: " ".join(parts) for name, parts in fields.items()}


def word_count(text: str) -> int:
    return len(text.encode("utf-8").split())


def git(root: Path, *args: str) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["git", "-C", str(root), *args], check=False, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL
    )


def markdown_files(root: Path) -> list[Path]:
    top = git(root, "rev-parse", "--show-toplevel")
    if top.returncode == 0 and Path(top.stdout.decode("utf-8", "replace").strip()).resolve() == root:
        listed = git(root, "ls-files", "-z", "--", "*.md")
        if listed.returncode == 0:
            names = [name for name in listed.stdout.decode("utf-8", "replace").split("\0") if name]
            return sorted(root / name for name in names if (root / name).is_file())
    return sorted(path for path in root.rglob("*.md") if ".git" not in path.parts)


def prose_lines(text: str):
    """Yield (line number, line) for the lines that are Markdown prose."""
    lines = text.split("\n")
    index = 0
    if lines and lines[0] == "---":
        for end in range(1, len(lines)):
            if lines[end] == "---":
                index = end + 1
                break
    fence = None
    for number in range(index, len(lines)):
        line = lines[number]
        stripped = line.lstrip()
        marker = stripped[:3]
        if fence:
            if marker == fence:
                fence = None
            continue
        if marker in ("```", "~~~"):
            fence = marker
            continue
        if not stripped or stripped[0] in "|#><":
            continue
        if line.startswith(("    ", "\t")) and not LIST_MARKER_RE.match(line):
            continue
        yield number + 1, line


def sentence_breaks(line: str) -> list[int]:
    """Offsets in the line where a second sentence starts."""
    body = LIST_MARKER_RE.sub(lambda m: " " * len(m.group(0)), line, count=1)
    body = CODE_SPAN_RE.sub(lambda m: "\x00" * len(m.group(0)), body)
    body = ABBREVIATION_RE.sub(lambda m: m.group(0)[:-1] + " ", body)
    return [match.end() for match in SENTENCE_BREAK_RE.finditer(body)]


def check(root: Path, max_words: int) -> tuple[list[str], str]:
    problems: list[str] = []
    agents = root / "AGENTS.md"
    if not agents.is_file():
        return [f"budget: AGENTS.md: missing under {root}"], ""
    agents_text = agents.read_text(encoding="utf-8", errors="replace")
    skills_root = root / ".agents" / "skills"
    skill_files = sorted(skills_root.glob("*/SKILL.md")) if skills_root.is_dir() else []

    words = word_count(agents_text)
    skill_text: dict[str, str] = {}
    invocable: set[str] = set()
    for skill_file in skill_files:
        name = skill_file.parent.name
        rel = skill_file.relative_to(root)
        text = skill_file.read_text(encoding="utf-8", errors="replace")
        skill_text[name] = "\n".join(
            path.read_text(encoding="utf-8", errors="replace") for path in sorted(skill_file.parent.rglob("*.md"))
        )
        fields = front_matter(text)
        if fields is None:
            problems.append(f"frontmatter: {rel}: no front matter block")
            continue
        if fields.get("name") != name:
            problems.append(f"frontmatter: {rel}: name '{fields.get('name', '')}' is not the directory name '{name}'")
        description = fields.get("description", "")
        if not description:
            problems.append(f"frontmatter: {rel}: description is empty")
        words += word_count(description)
        flag = fields.get("user-invocable")
        if flag not in ("true", "false"):
            problems.append(f"frontmatter: {rel}: user-invocable must be true or false")
        if flag == "true":
            invocable.add(name)
        if not re.search(r"(?:^|\s)internal:\s*true(?:\s|$)", fields.get("metadata", "")):
            problems.append(f"frontmatter: {rel}: metadata.internal must be true")

    if words > max_words:
        problems.append(
            f"budget: AGENTS.md: the always-loaded contract is {words} words, over the {max_words}-word ceiling; "
            "prune it or move content behind a skill trigger"
        )

    names = set(skill_text)
    reachable = set(invocable) | {name for name in SKILL_NAME_RE.findall(agents_text) if name in names}
    frontier = sorted(reachable)
    while frontier:
        current = frontier.pop()
        if current == INDEX_SKILL:
            continue
        for name in SKILL_NAME_RE.findall(skill_text[current]):
            if name in names and name not in reachable:
                reachable.add(name)
                frontier.append(name)
    for name in sorted(names - reachable):
        problems.append(
            f"triggers: .agents/skills/{name}/SKILL.md: nothing reachable names `{name}`; "
            "add its load trigger to AGENTS.md or to a skill that is already reachable"
        )

    pointers = 0
    surface = [agents] + (sorted(skills_root.rglob("*.md")) if skills_root.is_dir() else [])
    for path in surface:
        rel = path.relative_to(root)
        for number, line in enumerate(path.read_text(encoding="utf-8", errors="replace").split("\n"), 1):
            for token in POINTER_RE.findall(line):
                target = token.rstrip(".,:;)").split("#", 1)[0]
                if any(mark in target for mark in "<>*${"):
                    continue
                pointers += 1
                if not (root / target).exists():
                    problems.append(f"pointers: {rel}:{number}: `{target}` does not exist")

    markdown = markdown_files(root)
    for path in markdown:
        rel = path.relative_to(root)
        for number, line in prose_lines(path.read_text(encoding="utf-8", errors="replace")):
            if EM_DASH in CODE_SPAN_RE.sub("", line):
                problems.append(f"style: {rel}:{number}: em dash; use a plain dash or reword")
            if sentence_breaks(line):
                problems.append(f"style: {rel}:{number}: more than one sentence on the line; put each on its own line")

    summary = f"words={words} limit={max_words} skills={len(skill_files)} pointers={pointers} markdown={len(markdown)}"
    return problems, summary


def main() -> int:
    parser = argparse.ArgumentParser(prog="fm-instruction-check.sh", add_help=True)
    parser.add_argument("--root", default=".")
    parser.add_argument("--max-words", type=int, default=DEFAULT_MAX_WORDS)
    args = parser.parse_args()
    if args.max_words < 0:
        parser.error("--max-words must not be negative")
    root = Path(args.root).resolve()
    if not root.is_dir():
        parser.error(f"--root {args.root} is not a directory")
    problems, summary = check(root, args.max_words)
    if problems:
        for problem in problems:
            print(f"fm-instruction-check: {problem}", file=sys.stderr)
        print(f"fm-instruction-check: {len(problems)} problem(s)", file=sys.stderr)
        return 1
    print(f"fm-instruction-check: ok {summary}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
PY
