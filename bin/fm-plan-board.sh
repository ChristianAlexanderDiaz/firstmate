#!/usr/bin/env bash
# fm-plan-board.sh - render and lint a ticket board in one of two fixed formats (Python 3).
#
# Usage:
#   fm-plan-board.sh build <payload.json> <board.html>
#   fm-plan-board.sh lint <board.html>
#
# build validates the payload, fills the shipped template, and lints before
# atomically replacing the destination, then stamps the live block so an open
# page keeps its state line across a rebuild (bin/fm-board-live.sh owns that
# block). It neither opens Lavish nor arms answers.
# Run lint immediately before showing an existing board. Delivery and feedback
# remain with the existing crew-hosted Lavish review workflow.
# The layout, the look and the script come from the template, and the payload
# supplies words, so boards cannot drift. The one thing drawn by hand is the
# picture. "schema" picks the format:
#   fm-plan-board.v4      a decision board: the picks a ticket waits on.
#   fm-research-brief.v1  a research brief: what a research run found.
#
# THE DECISION BOARD is read top line first, then the questions, and nothing
# else, so it holds nothing else in the open. Top to bottom, one column at every
# width: "TICKET: title" and the bottom line, one picture, what was decided for
# him, the question cards, and one closed footer. No other part exists, and no
# part may sit between the top line and the questions except the picture and the
# decided list. A reason he needs is written into the question it decides. Every
# word it shows reads at a fifth-grade level.
#
# Payload (text is plain, never HTML; fields marked optional may be left out):
#   {"schema":"fm-plan-board.v4", "ticket":"TOOL-112", "title":"what one task costs",
#    "tldr":"What this is and the bottom line, in one or two plain sentences.",
#    "picture":{"caption":"What one task costs", "file":"picture.svg",    optional
#      "alt":"One sentence that says what the picture shows.",
#      "facts":[{"big":"$3 to $9", "label":"one week apart"}]},
#    "decided":[{"key":"dollars", "say":"Costs show in dollars.",         optional
#                "why":"It is easy to change later."},
#               {"key":"free-card", "say":"The free card stays free.",
#                "vision":{"line":31, "quote":"The Basic card is free."}}],
#    "questions":[{"key":"unit", "question":"Should one finished change count as one task?",
#      "facts":["Today a task counts when its ticket closes.",
#               "Counting changes moves about 40 tasks a week."],
#      "options":[{"value":"yes", "label":"Yes", "detail":"One finished change counts as one task."},
#                 {"value":"no", "label":"No", "detail":"One closed ticket counts as one task."}],
#      "recommended":"yes", "why":"It matches how you already talk about the work.",
#      "taste":true,
#      "note":"Counts one merged PR as one task; about 40 PRs a week."}],
#    "detail":[{"title":"What could go wrong",                            optional
#               "lines":["The numbers are a best guess."]}],
#    "builder_detail":"Implementation notes and evidence belong here."}
#
# The top line. "title" says what this is and "tldr" is the bottom line: where
# it stands and what he is asked for, in at most two sentences and 30 words.
#
# Ask less. Before writing a question, settle it yourself when you can:
#   - a call he already made is never asked again. An earlier answer on this
#     ticket, a pick from an earlier round or his own note settles it: list it
#     under "decided" with a "why" that names his answer. A board that asks it
#     a second time reads as a fresh decision and undoes the first one.
#   - an obvious call, or one that is easy to undo, is yours to make. Make it
#     and list it under "decided" with its reason ("why", one plain sentence).
#   - a call the project's vision document already answers is settled by that
#     line. List it under "decided" with "vision": the line number and the
#     quoted line.
#   - only a call that is a matter of taste, or that carries risk, becomes a
#     question. Mark it "taste":true, or mark the risk with "requires_explicit"
#     (below). A question with neither mark is refused: it belongs in "decided".
# A call shows in one place only. A question that repeats a decided line, by
# sharing its key or by saying nearly the same words, is refused: drop the
# question, or drop the line when the call is truly still open. When every call
# is made, give "questions" as an empty list; the board says so and sends "go".
# "decided" is a short list, at most 8 lines, each one plain sentence ("say")
# with its reason or its vision line, one of the two. The board shows it as
# "Decided for you, say if wrong", and each line has a "Wrong?" control: he can
# mark the line and write what it should be. His mark arrives as an answer under
# the key "decided.<key>" with the selection "wrong" and his words as the note.
# Act on it before the review concludes: change the line to what he said, or ask
# it as a question when he did not say.
#
# The questions. Each is one idea in one plain sentence, asked so that Yes and
# No answer it. "facts" is the one or two facts that decide it (what is true
# today, what it costs, what changes): each one plain sentence of at most 18
# words, shown inside the card above the answers. A fact may carry the one
# number that decides. A question with no fact is refused, and so is a third
# fact: what does not decide belongs in the footer. An option is the answer
# ("label", a few words, usually Yes or No) and what happens if he picks it
# ("detail", one plain sentence); the board reads "Yes: ...", "No: ...".
# "recommended" and "why" become "My pick: Yes." and one plain sentence of
# reason. "waiting", optional, marks a question that waits on something else:
# one plain sentence that says what waits; the board shows it on hold, its
# options cannot be picked yet, and it has no "picked".
#
# Footnotes. A "note", optional on a question, is the one place on the open
# board for tool and model names, numbers with units and technical detail:
# small type under a short rule, at most 60 words.
#
# The footer. Everything else waits in one closed "More detail" section after
# the questions: "detail", optional, is 1 to 12 sections of {"title", "lines"}
# (a list of 1 to 24 lines) or {"title", "text"}, and "builder_detail" is the
# builder's own notes under them. Risk, undo, done-when, proof, what it touches,
# his own words and earlier answers all belong there. It is not held to plain
# words, and nothing he needs to answer may live only there.
#
# Each round. A rebuilt board shows only what is true now: drop a settled
# question (keep its answer with "picked" only while he may still change it),
# drop a note that an edit answered, and never stack a "what changed" section
# above the questions.
#
# Directions. Give "directions" in place of "questions" only when 2 or 3 whole
# approaches differ: each is {"key", "name", "story" (a short plain story),
# "risk" and "cost" (one plain sentence each), "questions"}, and optionally
# "recommended":true with a "why" that names the evidence. Question 1 becomes
# "Which direction?", the cards sit side by side with their rows lined up, a
# pick swaps the later questions for that direction's own, and the card's rows
# are that question's facts. At most one is recommended.
#
# Retired fields. fm-plan-board.v3 and its middle section are gone, and a
# payload that still carries one of these is refused with where it moves:
# "plans" (now "questions" or "directions"); "changes", "seen", "touches",
# "wont", "undo", "done" and "proof" (a "detail" section, or a question's
# "facts" when it decides that question); "defaults" (now "decided"); "words"
# on a decision board (a "detail" section).
#
# THE RESEARCH BRIEF, top to bottom: "TICKET: title", the answer in one plain
# line, his question in his words, one picture of the key finding, then what we
# found, what we expect, what we could not check and how sure we are, what to
# watch next, and closed notes and sources. Most briefs ask nothing: his
# feedback is a note on any line and the board conversation. Each claim is its
# own row with its own id, so a note lands on the exact claim he doubts. The mark
# beside a row says how sure it is: a dot was seen, a dashed ring is a guess, an
# open ring was not checked. From 1160 px the answer sits beside the picture and
# each source beside its fact; narrower, the page is one column.
#
# Payload:
#   {"schema":"fm-research-brief.v1", "ticket":"LIFE-58", "title":"card price after the news",
#    "answer":"The one-line answer to his question.",
#    "words":{"quote":"his question, in his words", "from":"You, on Nov 26"},
#    "picture":{...},                                 optional, same as above
#    "found":[{"claim":"One fact, one sentence.", "source":"Who says so",
#              "detail":"More, if it needs it.",      optional
#              "link":"https://...",                  optional, opens the source
#              "topic":"The card"}],                  optional, groups facts in a row
#    "expect":[{"claim":"What we think happens next.", "because":"What that leans on.",
#               "sure":"Low"}],                       optional section
#    "sure":"How sure we are overall, in a sentence or two.",
#    "unverified":[{"gap":"What we could not check.", "why":"What stopped us"}],   why optional
#    "watch":[{"when":"Fri Nov 27, 9pm", "what":"What happens or could happen.",
#              "means":"What it would tell us."}],    optional section; means optional
#    "questions":[...],                               optional, see below
#    "detail":[...],                                  optional, same as above
#    "builder_detail":"Every number, source and method belongs here."}
# "found" holds only what was seen, each with its source; anything reasoned goes
# in "expect", which the board labels a guess. "when" is a date or a trigger.
# "questions" is for a real decision the research leaves open, and most briefs
# have none. Each is written, marked and shown exactly as on a decision board,
# its own "facts" included, except that "why" is optional. A brief that asks
# follows the same order as a decision board: the questions come straight after
# the answer and the picture, and the findings follow them, so an answer never
# rests on a row he has not reached.
#
# THE PICTURE. One per board, optional, on either format, under the top line.
# Explain with the picture instead of paragraphs. The worker draws it by hand for
# that ticket as its own svg file, named by "file" beside the payload: any shape
# that explains the thing (a flow, before and after, a map, a timeline, a
# comparison, a mockup). The shell around it stays builder-made. The rules are
# fixed, and build and lint both hold the picture to the ones a program can
# check:
#   - one svg, drawn to fit the one frame: viewBox="0 0 640 216", nothing else
#     on the root, plain numbers that stay inside it. Text is 12 or larger.
#   - the page's colours only: fill and stroke are none, currentColor or
#     var(--ink), var(--soft), var(--line), var(--wash), var(--ring),
#     var(--accent), var(--on-accent), var(--page). No style, no hex, no names.
#     Classes p-soft, p-strong, p-num and p-serif set the board's type on text.
#   - shapes and words only: g, path, rect, circle, ellipse, line, polyline,
#     polygon, text, tspan, title, desc, defs, marker, clipPath. No gradients,
#     filters, patterns, scripts, links or outside files. An image is refused
#     unless the picture says "screenshot":true and the image is a real
#     screenshot embedded as a data: PNG, JPEG or WebP.
#   - short labels: at most 6 words and 40 letters each, at most 20 in all, and
#     at least one, so the picture explains itself without the text beside it.
#   - ids start with "pic-". Give each meaningful mark an id and a <title> so
#     a note can land on it.
# Three rules only a person can check: one idea per figure, no decoration or
# stock-style art, and real numbers only. "alt" is one plain sentence that says
# what the picture shows. "facts" (at most 2 of {"big","label"}) may sit under
# it. When nothing honest can be drawn, leave the picture out. In a frame under
# 520 px wide the picture keeps its size and slides sideways.
#
# Limits: 1-2 facts a question, up to 8 decided, up to 12 detail sections, up
# to 2 picture facts, at least two uniquely valued options; 1-14 found, up to 6
# expect, 1-8 unverified, up to 8 watch, up to 12 questions on a brief. Keys
# and values are 1-128 ASCII letters, digits, dots, underscores or dashes (a
# decided key at most 100); question keys direction, go and defaults, any key
# that starts with "decided.", and option value reconcile are reserved. ticket
# is an id such as TOOL-112. Every text field is nonblank.
#
# Plain words. A decision board holds every word it shows, outside a footnote,
# a quoted vision line and the closed footer, to three rules. None of PR, PRs,
# CI, API, JSON, CLI, SDK, schema, payload, sudo, repo, repos, rebase, merge,
# merged, merges, telemetry, keepalive, dotfiles, kernel, median, drift,
# backend, frontend, worktree, metadata, lint, regex, refactor, endpoint,
# stdout, stderr; no file names or slashes; at most 24 words a sentence. None of
# the tool and model words Codex, Claude, Opus, Fable, Sonnet, Haiku, GPT,
# GitHub, CI, PR, token, rate limit, ETag, poll, polling, worker, pipeline,
# no-mistakes, compaction, context: say the thing plainly and keep the name in
# a footnote. No sentence opens with an order word: First, Then, Next, After
# that, Last, Finally. question, fact, detail, why, waiting, "say", risk, cost
# and alt are one sentence each; a label and a direction's name are at most 6
# words; a story is at most 30 words and a quoted vision line 40. A research
# brief reports what was found, so its answer, claim, detail, because, gap,
# what, means, sure and alt are held to the first rule only (claim, answer, gap,
# what, means and alt one sentence each; detail and because at most 60 words,
# sure 40); its questions are held to all three.
#
# Picks already made. A question may carry "picked": an option value he already
# chose. The board then opens with that option picked, so a rebuilt board never
# loses an answer; "Use my picks" fills only the questions he has not answered.
# New boards allow two answer submissions, then open ordinary picks take their
# recommendation. FM_BOARD_ANSWER_ROUNDS sets a positive build-time limit.
# Mark each protected question with "requires_explicit":["destructive", ...]
# using destructive, irreversible, security-sensitive or merge as applicable.
# That one flag is also the risk mark above: such a pick always waits for an
# explicit option, and its card says so. A recommendation remains required,
# because "My pick:" uses it. For several directions,
# direction_requires_explicit applies the same flags to the direction pick;
# otherwise exactly one direction must be recommended. The adapter records
# rounds and settles picks automatically. A "waiting" question is not his to
# pick yet, so it is left out of the rounds: it is never settled and never holds
# the board open. Rebuilding a marked board preserves its answer display and
# frozen round limit.
#
# Answers. Each question is a keyed Lavish question, and one send delivers every
# answer in the fm-bearings-answer.v1 shape: the picked value, his own words, or
# both. A direction is answered under key direction, an empty board under go,
# and a decided line he marked wrong under decided.<key>. Lavish notes are on: a
# note can land on any words, option tiles included, because only the small pick
# control is a native input.
#
# Pre-show lint requires the page title and heading in "TICKET: title" form, the
# title section as the first block, exactly one closed detail disclosure, and
# at most one picture: one svg inside the fixed frame that passes every picture
# rule above, with no image or embed anywhere else on the page. It holds the
# page to the fixed order and refuses a long middle: anything between the top
# line and the questions other than the picture and the decided list, a top
# line over 30 words, or a decided list over 8 lines, each with the message to
# move the reason into its question or the detail into the footer. It refuses a
# question card with no deciding fact, with more than two, or with a fact over
# 18 words, a question that is marked neither taste nor risk, and a question
# that asks again what a decided line already settles. It rejects,
# in text that is visible when the board opens, code/pre tags, backticks, flags,
# paths, snake_case, camelCase, and, outside a footnote and a quoted vision
# line, these case-insensitive code words: API, JSON, YAML, HTML, CSS,
# JavaScript, TypeScript, SQL, CLI, SDK, DOM, payload, schema, backend,
# frontend, worktree, metadata, function, variable, localhost, argv, stdout,
# stderr. The names eBay, iPhone, iPad, iMessage, iCloud, iOS and macOS are not
# code. Text in a direction that is not shown and in the closed footer is not
# checked. On a decision board it also rejects, in that visible text outside a
# footnote and a quoted vision line, the tool and model words above and a line
# that opens with an order word; a research brief that asks for a pick is held
# to the same in its question pane. These heuristics supplement editorial
# review; they are not a natural-language classifier.
set -eu
if [ "${1:-}" = --help ] || [ "${1:-}" = -h ]; then
  sed -n '2,/^set -eu/p' "$0" | sed '$d;s/^# \{0,1\}//'
  exit 0
fi
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
python3 - "$ROOT/.agents/skills/crewmate-briefs/assets/plan-board-template.html" "$@" <<'PY'
import html
from html.parser import HTMLParser
import json
import os
from pathlib import Path
import re
import stat
import sys
import tempfile
import xml.etree.ElementTree as ET

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(sys.argv[1]).parents[4] / 'bin'))
from fm_board_rounds import embedded, json_text, policy, validate_policy

TICKET = r'[A-Z][A-Z0-9]{1,9}-[0-9]{1,6}'
FRAME_RULE = '.bd-frame { height: 216px;'
WIDE, TALL = 640, 216
VIEWBOX = '0 0 %d %d' % (WIDE, TALL)
PAINTS = ['none', 'currentColor'] + ['var(--%s)' % name for name in 'ink soft line wash ring accent on-accent page'.split()]
ART_TAGS = set('g path rect circle ellipse line polyline polygon text tspan title desc defs marker clipPath'.split())
ART_ATTRS = set('''id class x y x1 y1 x2 y2 cx cy r rx ry width height d points dx dy transform fill stroke stroke-width
stroke-linecap stroke-linejoin stroke-dasharray stroke-dashoffset fill-opacity stroke-opacity opacity fill-rule clip-rule
text-anchor dominant-baseline font-size font-weight font-style letter-spacing marker-start marker-mid marker-end
markerWidth markerHeight markerUnits refX refY orient clip-path clipPathUnits preserveAspectRatio vector-effect
paint-order'''.split())
ART_CLASSES = {'p-soft', 'p-strong', 'p-num', 'p-serif'}
BRANDS = r'\b(?:eBay|iPhone|iPad|iMessage|iCloud|iOS|macOS)\b'
RESERVED_KEYS = {'direction', 'go', 'defaults'}
# The top line is the title and one bottom line; a question card carries one or two facts this short.
TOP_WORDS, FACT_WORDS, DECIDED_LINES, DECIDED_WORDS = 30, 18, 8, 70
MOVE = 'move each reason into its question ("facts") and the rest into the closed footer ("detail")'
LONG_TOP = f'the top line runs long: say what this is and the bottom line in at most two sentences and {TOP_WORDS} words, and ' + MOVE
LONG_MIDDLE = 'the board runs long above the questions: only the top line, the picture and the decided list sit there; ' + MOVE
# The risk marks, most serious first, as the question card says them. bin/fm_board_rounds.py owns what they do.
# Words too common to tell two sentences apart, when checking whether a question repeats a decided line.
SMALL_WORDS = set('''should would could will shall does have with that this these those each every from into only when what
which they them their there then than your yours about after before being were been also just more most some such
very still keep make made give gets take show shows'''.split())
RISKS = (('destructive', 'Deletes something'), ('irreversible', 'Cannot be undone'),
         ('security-sensitive', 'Touches safety'), ('merge', 'Goes live'))
# What fed the middle section of fm-plan-board.v3, and where each part goes now.
MIDDLE = ('changes', 'seen', 'touches', 'wont', 'undo', 'done', 'proof')
GONE = 'The middle section is gone: write it into the question it decides ("facts"), or move it into a "detail" section in the closed footer'
RETIRED = dict({name: GONE for name in MIDDLE + ('risk',)},
               plans='Put the questions in "questions", or 2 to 3 "directions" in their place, and give each question its own "facts"',
               defaults='List what you decided under "decided", one line each with its reason or its vision line',
               words='His own words go in a "detail" section in the closed footer')
JARGON = set('''pr prs ci api json cli sdk schema payload sudo repo repos rebase merge merged merges telemetry
keepalive dotfiles kernel median drift backend frontend worktree metadata lint regex refactor endpoint stdout
stderr'''.split())
# Tool and model names and the words that come with them. A decision board says the thing plainly and keeps the
# name in that question's footnote.
NAMES = (r'\b(?:codex|claude|opus|fable|sonnet|haiku|gpt|github|ci|prs?|tokens?|rate[ -]limit(?:s|ed|ing)?|etags?|'
         r'poll(?:s|ed|ing)?|workers?|pipelines?|no-mistakes|compaction|contexts?)\b')
# An order word that opens a sentence turns a list into a story. "Next week" and "First-time" are not order words.
ORDER_WORDS = (r'(?:(?:then|after that|and then|finally|lastly)\b|(?:first|next|last|second|third)\s*[,:]|'
               r'(?:first|next)\s+(?:it|we|i|the|you|a|an)\b)')
WORD = r"[A-Za-z0-9$][A-Za-z0-9$.'-]*"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def fields(value, required, label, optional=''):
    require(isinstance(value, dict), label + ': missing or unexpected fields')
    names = set(value)
    require(set(required.split()) <= names <= set(required.split()) | set(optional.split()),
            label + ': missing or unexpected fields')


def text(value, label):
    require(isinstance(value, str) and bool(value.strip()), label + ': nonblank text required')


def slug(value, label):
    text(value, label)
    require(re.fullmatch(r'[A-Za-z0-9._-]{1,128}', value), label + ': invalid identifier')


def texts(value, label, low, high):
    require(isinstance(value, list) and low <= len(value) <= high, f'{label}: {low} to {high} items required')
    for item in value:
        text(item, label)


def plain(value, label, one_sentence=True, most=24):
    """Hold one text to plain words: no jargon, no file names, short sentences."""
    text(value, label)
    used = sorted({word for word in re.findall(r"[A-Za-z][A-Za-z'-]*", value) if word.lower() in JARGON})
    require(not used, f'plain words: {label} uses {", ".join(used)}')
    require(not re.search(r'[/\\_`]|\.(?:sh|py|js|ts|json|yaml|html|css|md)\b', value),
            f'plain words: {label} names a file or uses code marks')
    sentences = [part for part in re.split(r'(?<=[.?!])\s+', value.strip()) if part]
    if one_sentence:
        require(len(sentences) == 1 and value.rstrip()[-1] in '.?', f'plain words: {label} must be one sentence')
    for sentence in sentences:
        require(len(re.findall(WORD, sentence)) <= 24, f'plain words: {label} has a sentence over 24 words')
    require(len(re.findall(WORD, value)) <= most or one_sentence, f'plain words: {label} is over {most} words')


def named(value):
    """The tool and model names a text uses, as written."""
    return sorted({match.group() for match in re.finditer(NAMES, re.sub(BRANDS, ' ', value), re.I)}, key=str.lower)


def ordered(value):
    """True when a sentence of the text opens with an order word."""
    return any(re.match(ORDER_WORDS, part.lstrip(' "\'(\u201c\u2018'), re.I)
               for part in re.split(r'(?<=[.?!:;])\s+', value.strip()))


def simple(value, label, one_sentence=True, most=24):
    """The reading rule for a decision board: plain words, no tool or model name, no order word. A fifth grader
    reads it start to finish; the names and the numbers behind it wait in a footnote."""
    plain(value, label, one_sentence, most)
    used = named(value)
    require(not used, f'plain words: {label} uses {", ".join(used)}; say it plainly and keep the name in a footnote ("note")')
    require(not ordered(value), f'plain words: {label} opens a sentence with an order word; list what changes, in no order')


def gist(value):
    """The words that carry a sentence's meaning, with plain plurals folded together."""
    out = set()
    for word in re.findall(r"[a-z0-9]+", re.sub(r"'s\b", '', value.lower())):
        word = word[:-1] if len(word) > 4 and word.endswith('s') and not word.endswith('ss') else word
        if len(word) >= 4 and word not in SMALL_WORDS:
            out.add(word)
    return out


def same_call(question, line):
    """True when a question and a decided line say nearly the same thing: most of their meaning words are shared."""
    asked, made = gist(question), gist(line)
    shared = asked & made
    return len(shared) >= 3 and len(shared) / len(asked | made) >= 0.6


def asked_twice(questions, decided):
    """Refuse a question that asks again what a decided line settles. Both are (key, words) pairs."""
    for key, words in questions:
        for made_key, line in decided:
            require(key != made_key and not same_call(words, line),
                    f'question {key} asks again what is already decided ("{line}"): a decided call is never asked twice; '
                    'drop the question, or drop the line when the call is truly still open')


def footnote(value, label):
    text(value, label)
    require(len(re.findall(WORD, value)) <= 60, f'{label}: a footnote is at most 60 words; the rest belongs in builder_detail')


def moved(value, names, label):
    """Refuse a retired field by name, with where it moves."""
    for name in names:
        require(not isinstance(value, dict) or name not in value, f'{label}: "{name}" is retired. {RETIRED[name]} (see --help)')


def mark(flags):
    """Why a question is his to answer: the risk it carries, or his taste."""
    for flag, label in RISKS:
        if flag in flags:
            return 'risk', label + ': waits for your pick'
    return 'taste', 'Your taste'


def validate_question(question, decision=True):
    require(isinstance(question, dict) and isinstance(question.get('key'), str), 'question: missing or unexpected fields')
    name = 'question ' + question['key']
    require('facts' in question, f'{name}: write the one or two facts that decide it into the question ("facts"); '
            'a reason left anywhere else on the board goes unread')
    fields(question, 'key question facts options recommended' + (' why' if decision else ''), 'question',
           'picked note waiting requires_explicit taste' + ('' if decision else ' why'))
    slug(question['key'], 'question key')
    require(question['key'] not in RESERVED_KEYS and not question['key'].startswith('decided.'),
            'question key ' + question['key'] + ' is reserved')
    simple(question['question'], 'question')
    facts = question['facts']
    require(isinstance(facts, list) and facts, f'{name}: no deciding fact; write the one or two facts that decide it into "facts"')
    require(len(facts) <= 2, f'{name}: at most two deciding facts; what does not decide belongs in the closed footer ("detail")')
    for fact in facts:
        simple(fact, 'question fact')
        require(len(re.findall(WORD, fact)) <= FACT_WORDS,
                f'{name}: a deciding fact is one short line, at most {FACT_WORDS} words; the rest belongs in the closed footer ("detail")')
    require(question.get('taste', True) is True, f'{name}: "taste" is true or left out')
    require('taste' in question or question.get('requires_explicit'),
            f'{name}: an obvious or easy-to-undo call is yours to make, so decide it and list it under "decided"; '
            'mark a real question "taste": true, or mark its risk with "requires_explicit"')
    slug(question['recommended'], 'recommended')
    options = question['options']
    require(isinstance(options, list) and len(options) >= 2, 'at least two options required')
    values = set()
    for option in options:
        fields(option, 'value label detail', 'option')
        slug(option['value'], 'option value')
        require(option['value'] != 'reconcile', 'option value reconcile is reserved')
        require(option['value'] not in values, 'duplicate option value')
        values.add(option['value'])
        simple(option['label'], 'option label', one_sentence=False, most=6)
        require(option['label'].rstrip()[-1] not in '.:?!', 'option label: a few words with no closing mark; the board adds the colon')
        simple(option['detail'], 'option detail')
    require(question['recommended'] in values, 'recommended pick must match an option')
    if 'why' in question:
        simple(question['why'], 'question why')
    if 'note' in question:
        footnote(question['note'], 'question note')
    if 'waiting' in question:
        simple(question['waiting'], 'question waiting')
        require('picked' not in question, 'a question that is waiting has no picked answer yet')
    if 'picked' in question:
        slug(question['picked'], 'picked')
        require(question['picked'] in values, 'picked answer must match an option')


def validate_questions(questions, decision=True, most=None):
    require(isinstance(questions, list), 'questions must be a list')
    require(most is None or len(questions) <= most, f'questions: 0 to {most} items required')
    keys = []
    for question in questions:
        validate_question(question, decision)
        require(question['key'] not in keys, 'duplicate question key')
        keys.append(question['key'])


def validate_direction(way):
    moved(way, MIDDLE, 'direction')
    fields(way, 'key name story risk cost questions', 'direction', 'recommended why')
    slug(way['key'], 'direction key')
    require(way['key'] != 'reconcile', 'direction key reconcile is reserved')
    simple(way['name'], 'direction name', one_sentence=False, most=6)
    simple(way['story'], 'direction story', one_sentence=False, most=30)
    simple(way['risk'], 'direction risk')
    simple(way['cost'], 'direction cost')
    recommended = way.get('recommended', False)
    require(isinstance(recommended, bool), 'direction recommended must be true or false')
    require(('why' in way) == recommended, 'a recommended direction says why, and only a recommended one')
    if recommended:
        simple(way['why'], 'direction why')
    validate_questions(way['questions'])


def validate_decided(items):
    require(isinstance(items, list) and len(items) <= 8,
            'decided: at most 8 lines; a longer list belongs in the closed footer ("detail")')
    keys = set()
    for item in items:
        fields(item, 'key say', 'decided', 'why vision')
        slug(item['key'], 'decided key')
        require(len(item['key']) <= 100 and item['key'] not in keys, 'decided key: unique, at most 100 characters')
        keys.add(item['key'])
        simple(item['say'], 'decided say')
        require(('why' in item) != ('vision' in item),
                'decided: each line gives its reason ("why") or the vision line it cites ("vision"), one of the two')
        if 'why' in item:
            simple(item['why'], 'decided why')
        else:
            fields(item['vision'], 'line quote', 'decided vision')
            require(type(item['vision']['line']) is int and item['vision']['line'] >= 1,
                    'decided vision line: the line number in the vision document')
            text(item['vision']['quote'], 'decided vision quote')
            require(len(re.findall(WORD, item['vision']['quote'])) <= 40, 'decided vision quote: quote the one line, at most 40 words')


def validate_detail(sections):
    require(isinstance(sections, list) and 1 <= len(sections) <= 12, 'detail: 1 to 12 sections required')
    for section in sections:
        require(isinstance(section, dict) and ('lines' in section) != ('text' in section),
                'detail: each section is a title with "lines" or "text", one of the two')
        fields(section, 'title', 'detail', 'lines text')
        text(section['title'], 'detail title')
        if 'lines' in section:
            texts(section['lines'], 'detail lines', 1, 24)
        else:
            text(section['text'], 'detail text')


def art(markup, shot, built=False):
    """Hold a hand-drawn picture to the fixed rules a program can check. Returns its root element."""
    require(not re.search(r'<!(?!--)|<\?', markup), 'picture: plain svg only, no doctype, entity or processing instruction')
    try:
        root = ET.fromstring(markup)
    except ET.ParseError as error:
        raise ValueError(f'picture: the svg is not well formed ({error})')
    for node in root.iter():
        node.tag = node.tag.replace('{http://www.w3.org/2000/svg}', '')
        require('{' not in node.tag and not any('{' in name for name in node.attrib),
                'picture: plain svg elements and attributes only; write href, not xlink:href')
    require(root.tag == 'svg', 'picture: one svg is required')
    extra = {'class': 'bd-art', 'role': 'img'} if built else {}
    require(set(root.attrib) == {'viewBox'} | set(extra) | ({'aria-label'} if built else set())
            and all(root.get(name) == value for name, value in extra.items()),
            'picture: the svg root carries viewBox only; the frame sets its size')
    require(' '.join(root.get('viewBox').split()) == VIEWBOX, f'picture: draw it to fit the frame, viewBox="{VIEWBOX}"')
    labels, ids, images = [], set(), []

    def number(node, name):
        try:
            return float(node.get(name, '0'))
        except ValueError:
            raise ValueError(f'picture: {name}="{node.get(name)}" must be a plain number')

    def inside(node, xs, ys):
        require(all(-0.5 <= x <= WIDE + 0.5 for x in xs) and all(-0.5 <= y <= TALL + 0.5 for y in ys),
                f'picture: a <{node.tag}> reaches outside the {WIDE} by {TALL} frame')

    def bounds(node, size, anchor):
        tag = node.tag
        if tag in ('rect', 'image'):
            x, y = number(node, 'x'), number(node, 'y')
            inside(node, (x, x + number(node, 'width')), (y, y + number(node, 'height')))
        elif tag in ('circle', 'ellipse'):
            x, y = number(node, 'cx'), number(node, 'cy')
            rx, ry = (number(node, 'r'),) * 2 if tag == 'circle' else (number(node, 'rx'), number(node, 'ry'))
            inside(node, (x - rx, x + rx), (y - ry, y + ry))
        elif tag == 'line':
            inside(node, (number(node, 'x1'), number(node, 'x2')), (number(node, 'y1'), number(node, 'y2')))
        elif tag in ('polyline', 'polygon'):
            points = re.split(r'[\s,]+', node.get('points', '').strip())
            require(len(points) % 2 == 0 and all(re.fullmatch(r'-?\d+(?:\.\d+)?', point) for point in points),
                    'picture: points must be plain number pairs')
            inside(node, map(float, points[0::2]), map(float, points[1::2]))
        elif tag == 'text' and not any('x' in child.attrib or 'y' in child.attrib for child in node.iter('tspan')):
            # Half the type size a letter is a low estimate, so only a label that surely overflows is refused.
            x, wide = number(node, 'x'), len(' '.join(''.join(node.itertext()).split())) * size * 0.5
            left = {'start': x, 'middle': x - wide / 2, 'end': x - wide}.get(anchor, x)
            inside(node, (left, left + wide), (number(node, 'y'),))

    def walk(node, moved, size, anchor):
        tag = node.tag
        allowed = ART_ATTRS
        if node is not root:
            require(tag != 'svg', 'picture: one svg, not one inside another')
            if tag == 'image':
                require(shot, 'picture: no images; only a real screenshot may carry one ("screenshot": true)')
                images.append(node)
                allowed = {'id', 'x', 'y', 'width', 'height', 'href', 'preserveAspectRatio'}
                require(re.fullmatch(r'data:image/(?:png|jpeg|webp);base64,[A-Za-z0-9+/=\s]+', node.get('href', '')),
                        'picture: a screenshot is embedded as a data: PNG, JPEG or WebP, never linked')
            else:
                require(tag in ART_TAGS, f'picture: <{tag}> is not allowed; shapes and words only')
            for name, value in node.attrib.items():
                require(name in allowed or (name == 'viewBox' and tag == 'marker'),
                        f'picture: {name} is not allowed on <{tag}>' + ('; colour comes from fill and stroke' if name == 'style' else ''))
                if name in ('fill', 'stroke'):
                    require(value.strip() in PAINTS, f'picture: {name}="{value}" is not a page colour; use ' + ', '.join(PAINTS))
                elif name in ('marker-start', 'marker-mid', 'marker-end', 'clip-path'):
                    require(re.fullmatch(r'url\(#pic-[A-Za-z0-9_-]+\)', value.strip()), f'picture: {name} points at a pic- id in this picture')
                elif name == 'id':
                    require(re.fullmatch(r'pic-[A-Za-z0-9_-]{1,60}', value) and value not in ids, 'picture: ids are unique and start with pic-')
                    ids.add(value)
                elif name == 'class':
                    require(set(value.split()) <= ART_CLASSES, 'picture: classes are ' + ', '.join(sorted(ART_CLASSES)))
                elif name == 'font-size':
                    require(re.fullmatch(r'\d+(?:\.\d+)?', value) and float(value) >= 12, 'picture: text under 12 is too small to read')
                elif name != 'href':
                    require('url(' not in value and '<' not in value, f'picture: {name} holds a plain value')
        size = float(node.get('font-size', size))
        anchor = node.get('text-anchor', anchor)
        moved = moved or 'transform' in node.attrib or tag in ('defs', 'marker', 'clipPath')
        if tag == 'text':
            label = ' '.join(''.join(node.itertext()).split())
            require(label, 'picture: an empty text label')
            require(len(label.split()) <= 6 and len(label) <= 40, f'picture: a label is a few words; "{label}" is too long')
            labels.append(label)
        elif tag in ('title', 'desc'):
            require(''.join(node.itertext()).strip() and not len(node), f'picture: a <{tag}> holds words only')
        if not moved:
            bounds(node, size, anchor)
        for child in node:
            walk(child, moved, size, anchor)

    walk(root, False, 13.0, 'start')
    require(len(labels) <= 20, 'picture: one idea per figure; over 20 labels is too many')
    require(labels or images, 'picture: label what it shows, so it explains itself')
    require(len(images) <= 1, 'picture: one screenshot at most')
    return root


def validate_picture(picture, base, decision):
    require(isinstance(picture, dict), 'picture: missing or unexpected fields')
    require(not {'bars', 'kind'} & set(picture),
            'picture: the builder no longer draws bars or preset kinds; draw the picture by hand and name its svg in "file"')
    fields(picture, 'caption alt file', 'picture', 'facts screenshot')
    text(picture['caption'], 'picture caption')
    (simple if decision else plain)(picture['alt'], 'picture alt')
    require(picture.get('screenshot', False) in (True, False), 'picture screenshot must be true or false')
    text(picture['file'], 'picture file')
    source = Path(picture['file'])
    require(source.suffix == '.svg', 'picture file: an svg file is required')
    facts = picture.get('facts', [])
    require(isinstance(facts, list) and len(facts) <= 2, 'facts: at most 2 items')
    for fact in facts:
        fields(fact, 'big label', 'fact')
        text(fact['big'], 'fact big')
        text(fact['label'], 'fact label')
    if decision:
        for value in [picture['caption']] + [fact[key] for fact in facts for key in ('big', 'label')]:
            simple(value, 'picture caption and facts', one_sentence=False)
    return art((source if source.is_absolute() else base / source).read_text(encoding='utf-8'), picture.get('screenshot', False))


def validate_plan_board(data, base):
    moved(data, MIDDLE + ('risk', 'plans', 'defaults', 'words'), 'payload')
    require(('questions' in data) != ('directions' in data), 'payload: give "questions", or 2 to 3 "directions" in their place')
    fields(data, 'schema ticket title tldr builder_detail', 'payload',
           'picture decided questions directions direction_requires_explicit detail')
    simple(data['title'], 'title', one_sentence=False)
    text(data['tldr'], 'tldr')
    sentences = [part for part in re.split(r'(?<=[.?!])\s+', data['tldr'].strip()) if part]
    require(len(sentences) <= 2 and len(re.findall(WORD, data['tldr'])) <= TOP_WORDS, LONG_TOP)
    simple(data['tldr'], 'tldr', one_sentence=False, most=TOP_WORDS)
    validate_decided(data.get('decided', []))
    require('direction_requires_explicit' not in data or 'directions' in data,
            'direction_requires_explicit needs several directions')
    made = [(item['key'], item['say']) for item in data.get('decided', [])]
    if 'questions' in data:
        validate_questions(data['questions'])
        asked_twice([(question['key'], question['question']) for question in data['questions']], made)
        return
    ways = data['directions']
    require(isinstance(ways, list) and 2 <= len(ways) <= 3, 'directions: 2 to 3 items required; one approach is plain "questions"')
    for way in ways:
        validate_direction(way)
    keys = [way['key'] for way in ways]
    require(len(set(keys)) == len(keys), 'duplicate direction key')
    require(sum(1 for way in ways if way.get('recommended')) <= 1, 'at most one direction is recommended')
    require(len({(way['story'], way['risk'], way['cost']) for way in ways}) == len(ways),
            'directions must differ in story, risk or cost; a detail fork is a question')
    asked_twice([(question['key'], question['question']) for way in ways for question in way['questions']], made)


def validate_words(words):
    fields(words, 'quote from', 'words')
    text(words['quote'], 'words quote')
    text(words['from'], 'words from')


def listed(data, key, low, high, label=None):
    value = data.get(key, [])
    require(isinstance(value, list) and low <= len(value) <= high, f'{label or key}: {low} to {high} items required')
    return value


def validate_research(data, base):
    fields(data, 'schema ticket title answer words found sure unverified builder_detail', 'payload',
           'picture expect watch questions detail')
    plain(data['answer'], 'answer')
    validate_words(data['words'])
    for fact in listed(data, 'found', 1, 14):
        fields(fact, 'claim source', 'found', 'detail link topic')
        plain(fact['claim'], 'found claim')
        text(fact['source'], 'found source')
        if 'detail' in fact:
            plain(fact['detail'], 'found detail', one_sentence=False, most=60)
        if 'link' in fact:
            require(isinstance(fact['link'], str) and re.fullmatch(r'https?://[^\s"<>]+', fact['link']), 'found link: a web address is required')
        if 'topic' in fact:
            text(fact['topic'], 'found topic')
    for guess in listed(data, 'expect', 0, 6):
        fields(guess, 'claim because sure', 'expect')
        plain(guess['claim'], 'expect claim')
        plain(guess['because'], 'expect because', one_sentence=False, most=60)
        text(guess['sure'], 'expect sure')
    plain(data['sure'], 'sure', one_sentence=False, most=40)
    for gap in listed(data, 'unverified', 1, 8):
        fields(gap, 'gap', 'unverified', 'why')
        plain(gap['gap'], 'unverified gap')
        if 'why' in gap:
            text(gap['why'], 'unverified why')
    for watch in listed(data, 'watch', 0, 8):
        fields(watch, 'when what', 'watch', 'means')
        text(watch['when'], 'watch when')
        plain(watch['what'], 'watch what')
        if 'means' in watch:
            plain(watch['means'], 'watch means')
    validate_questions(data.get('questions', []), decision=False, most=12)


def validate(data, base):
    """Check a payload of either format. Returns its format name and the picture's root element, if it has one."""
    require(isinstance(data, dict) and 'schema' in data, 'payload: missing or unexpected fields')
    require(data['schema'] not in ('fm-plan-board.v2', 'fm-plan-board.v3'),
            data['schema'] + ' is retired: write the payload as fm-plan-board.v4. A board is the top line, one picture, '
            'what you decided, then questions that each carry their own facts; everything else moves into the closed '
            'footer (see --help)')
    require(data['schema'] in FORMATS, 'unsupported schema')
    FORMATS[data['schema']][0](data, base)
    text(data['ticket'], 'ticket')
    require(re.fullmatch(TICKET, data['ticket']), 'ticket: an id such as TOOL-112 is required')
    for key in ('title', 'builder_detail'):
        text(data[key], key)
    if 'detail' in data:
        validate_detail(data['detail'])
    return validate_picture(data['picture'], base, data['schema'] == DECISION) if 'picture' in data else None


class BoardLint(HTMLParser):
    voids = {'meta', 'link', 'input', 'br', 'hr', 'img', 'wbr', 'source', 'area', 'base', 'embed', 'param', 'track',
             'col', 'rect', 'line', 'circle', 'path', 'ellipse', 'polyline', 'polygon', 'image'}
    # The parts a board may hold, by the class each carries, in the one order they come in.
    parts = ('bd-decided', 'bd-call', 'rb-found', 'rb-expect', 'rb-open', 'rb-watch', 'bd-extra', 'bd-send')
    orders = {'plan': r'top( bd-decided)? bd-call bd-extra bd-send',
              'research': r'top rb-found( rb-expect)? rb-open( rb-watch)? bd-extra',
              'research-pick': r'top bd-call rb-found( rb-expect)? rb-open( rb-watch)? bd-extra bd-send'}
    # Where words may sit inside the top line: the heading and the bottom line, and on a brief his question.
    tops = {'plan': ('bd-title', 'bd-gist')}

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.stack = []
        self.visible = []
        self.first = None
        self.builder = 0
        self.tldr = 0
        self.title = ''
        self.heading = []
        self.figures = 0
        self.frames = 0
        self.arts = 0
        self.shot = False
        self.style = []
        self.kind = 'plan'
        self.unfooted = []
        self.plainly = []
        self.blocks = []
        self.stray = False
        self.gist = []
        self.cards = []
        self.rows = []
        self.made = []

    def inside(self, name):
        return any(tag == name for tag, _ in self.stack)

    def within(self, name):
        return any(name in (attrs.get('class') or '').split() for _, attrs in self.stack)

    def quoted(self):
        """True inside a footnote or a quoted vision line, the two places a name or a technical word may show."""
        return self.within('bd-foot') or self.within('bd-cite')

    def read_plainly(self):
        """True where the reading rule holds: a decision board outside its footnotes and quoted lines, and the
        question pane of any board."""
        return (self.kind == 'plan' or self.within('bd-answer')) and not (self.quoted() or self.within('bd-words'))

    def hidden(self):
        return self.inside('script') or self.inside('style') or any('hidden' in attrs for _, attrs in self.stack) or (
            self.inside('details') and not self.inside('summary'))

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        names = (attrs.get('class') or '').split()
        in_body = self.inside('body')
        if in_body and tag not in ('main', 'div', 'script', 'style') and self.first is None:
            self.first = (tag, attrs.get('id'))
        if self.stack and 'bd-page' in (self.stack[-1][1].get('class') or '').split() and tag != 'script' \
                and attrs.get('id') != 'fm-board-settled':
            self.blocks.append('top' if attrs.get('id') == 'tldr' else next((part for part in self.parts if part in names), 'other'))
        if tag == 'details':
            require('open' not in attrs, 'builder detail must start collapsed')
            require(attrs.get('id') == 'builder-detail', 'unexpected disclosure')
            self.builder += 1
        if attrs.get('id') == 'tldr':
            self.tldr += 1
        if tag == 'main' and 'data-board' in attrs:
            self.kind = attrs['data-board']
        if tag == 'fieldset' and 'bd-q' in names:
            self.cards.append({'way': 'bd-q-way' in names, 'kind': attrs.get('data-kind'), 'facts': [],
                               'key': attrs.get('data-lavish-question', ''), 'words': []})
        if 'bd-fact' in names and self.cards:
            self.cards[-1]['facts'].append([])
        if 'bd-made-row' in names:
            self.rows.append([])
            self.made.append([attrs.get('data-lavish-question', '').replace('decided.', '', 1), []])
        if tag == 'figure':
            self.figures += 1
            require('style' not in attrs, 'the picture frame is fixed; no inline style')
        if 'bd-frame' in names:
            require(self.inside('figure') and 'style' not in attrs, 'the picture frame is fixed; no inline style')
            self.frames += 1
            self.shot = 'data-shot' in attrs
        if tag == 'svg' and self.inside('figure'):
            require(any('bd-frame' in (held.get('class') or '').split() for _, held in self.stack),
                    'the picture sits inside the fixed frame')
            self.arts += 1
        require(tag not in ('img', 'picture', 'iframe', 'object', 'embed', 'video', 'audio', 'canvas'),
                'no images or embeds outside the hand-drawn picture')
        if tag not in self.voids:
            self.stack.append((tag, attrs))
        if in_body and not self.hidden():
            require(tag not in ('code', 'pre'), 'code markup above the fold')
            for name in ('placeholder', 'aria-label'):
                if attrs.get(name):
                    self.visible.append(attrs[name])
                    self.unfooted.append(attrs[name])
                    if self.read_plainly():
                        self.plainly.append(attrs[name])

    def handle_endtag(self, tag):
        if tag in self.voids:
            return
        require(self.stack and self.stack[-1][0] == tag, 'malformed board HTML')
        self.stack.pop()

    def handle_data(self, value):
        if self.inside('title') and not self.inside('body'):
            self.title += value
        if self.inside('style'):
            self.style.append(value)
        if self.inside('h1'):
            self.heading.append(value)
        if self.inside('body') and not self.hidden() and value.strip():
            if self.first is None:
                self.first = ('text', None)
            if self.stack and 'bd-page' in (self.stack[-1][1].get('class') or '').split():
                self.blocks.append('other')
            self.visible.append(value)
            if not self.quoted():
                self.unfooted.append(value)
            if self.read_plainly():
                self.plainly.append(value)
            if any(attrs.get('id') == 'tldr' for _, attrs in self.stack) and not self.inside('figure') and not any(
                    self.within(name) for name in self.tops.get(self.kind, ('bd-title', 'rb-answer', 'bd-words'))):
                self.stray = True
            if self.within('bd-gist'):
                self.gist.append(value)
            if self.within('bd-fact') and self.cards:
                self.cards[-1]['facts'][-1].append(value)
            if self.within('bd-made-main') and self.rows:
                self.rows[-1].append(value)
            if self.within('bd-made-say') and self.made:
                self.made[-1][1].append(value)
            if self.within('bd-qt') and self.cards:
                self.cards[-1]['words'].append(value)


def counted(parts):
    return len(re.findall(WORD, ' '.join(parts)))


def lint(board):
    rules = embedded(board, 'fm-board-policy')
    require(rules is not None, 'board round policy is required; rebuild with the shipped template')
    validate_policy(rules)
    parser = BoardLint()
    parser.feed(board)
    parser.close()
    require(not parser.stack, 'unclosed board HTML')
    require(parser.first == ('section', 'tldr') and parser.tldr == 1, 'the title section must be the first block')
    titled = re.fullmatch(TICKET + r': \S.*', parser.title.strip())
    require(titled, 'page title must read TICKET: title')
    require(' '.join(''.join(parser.heading).split()) == ' '.join(parser.title.split()),
            'the heading must repeat the page title')
    require(parser.builder == 1, 'one collapsed builder detail is required')
    require(parser.figures <= 1 and parser.frames == parser.figures == parser.arts,
            'one picture at most: one svg inside the fixed frame')
    require(FRAME_RULE in ''.join(parser.style), 'the picture frame must keep its fixed size')
    if parser.figures:
        art(re.search(r'<figure\b[\s\S]*?(<svg\b[\s\S]*?</svg>)', board).group(1), parser.shot, built=True)
    require(parser.kind in parser.orders, 'unknown board kind')
    # What sits above the questions. A brief that asks nothing has no questions to reach, so its findings are its body.
    above = parser.blocks[:parser.blocks.index('bd-call')] if 'bd-call' in parser.blocks else (
        [] if parser.kind == 'research' else parser.blocks)
    require(not parser.stray and all(block in ('top', 'bd-decided', 'bd-extra', 'bd-send') for block in above), LONG_MIDDLE)
    require(re.fullmatch(parser.orders[parser.kind], ' '.join(parser.blocks)),
            'the board is out of order: the top line and its picture, the decided list, the questions, then the closed footer')
    require(counted(parser.gist) <= TOP_WORDS, LONG_TOP)
    require(len(parser.rows) <= DECIDED_LINES and all(counted(row) <= DECIDED_WORDS for row in parser.rows),
            f'the decided list runs long: at most {DECIDED_LINES} lines, each one sentence and its reason; ' + MOVE)
    for card in parser.cards:
        require(card['kind'] in ('taste', 'risk'),
                'a question is marked neither taste nor risk; an obvious or easy-to-undo call belongs in the decided list')
        if card['way']:
            continue
        require(card['facts'], 'a question card has no deciding fact; write the one or two facts that decide it into the question ("facts")')
        require(len(card['facts']) <= 2, 'a question card has more than two deciding facts; what does not decide belongs in the closed footer ("detail")')
        require(all(counted(fact) <= FACT_WORDS for fact in card['facts']),
                f'a deciding fact runs over {FACT_WORDS} words; keep the one short line and move the rest into the closed footer ("detail")')
    asked_twice([(card['key'], ' '.join(card['words'])) for card in parser.cards if not card['way']],
                [(key, ' '.join(line)) for key, line in parser.made])
    visible = re.sub(BRANDS, ' ', ' '.join(parser.visible))
    words = len(visible.split())
    terms = r'\b(?:API|JSON|YAML|HTML|CSS|JavaScript|TypeScript|SQL|CLI|SDK|DOM|payload|schema|backend|frontend|worktree|metadata|function|variable|localhost|argv|stdout|stderr)\b'
    code = re.search(terms, re.sub(BRANDS, ' ', ' '.join(parser.unfooted)), re.I) or re.search(
        r'`|(?<!\w)--[a-zA-Z]|\b\w+_\w+\b|\b[a-z]+[A-Z][a-zA-Z]*\b|(?:[/\\][\w.-]+){2,}|\b[\w.-]+\.(?:sh|py|js|ts|json|yaml|html|css)\b', visible)
    require(code is None, 'code words above the fold' + (f': {code.group()}' if code else ''))
    used = named(' '.join(parser.plainly))
    require(not used, 'tool or model names outside a footnote: ' + ', '.join(used))
    opener = next((' '.join(line.split()) for line in parser.plainly if ordered(line)), None)
    require(opener is None, 'an order word opens a line' + (f': {opener[:48]}' if opener else ''))
    return words


esc = html.escape
WRITE = ('<button type="button" class="bd-write" aria-expanded="false">%s</button>'
         '<textarea class="bd-write-box" name="words.%s" rows="2" hidden aria-label="%s"></textarea>')


def foot_html(note):
    """The small print under a question: the one place for names, numbers with units and technical detail."""
    return '<p class="bd-foot" role="note">%s</p>' % esc(note) if note else ''


def way_attrs(way, shown):
    return (' data-way="' + esc(way['key']) + '"' + ('' if shown else ' hidden')) if way else ''


def pick(name, value, recommended, label, picked=False, waiting=False):
    return ('<label class="bd-pick"><input type="radio" name="%s" value="%s"%s%s%s><span class="bd-dot"></span>'
            '<span class="sr">Pick: %s</span></label>'
            % (esc(name), esc(value), ' data-rec' if recommended else '', ' checked' if picked else '',
               ' disabled' if waiting else '', esc(label)))


def picture_html(picture, root):
    """The one frame, with the hand-drawn picture written back out from its checked tree."""
    def squash(value):
        return esc(re.sub(r'\s+', ' ', value or ''), quote=False)

    def out(node, words):
        words = words or node.tag in ('text', 'title', 'desc')
        attrs = ''.join(' %s="%s"' % (name, esc(value)) for name, value in node.attrib.items())
        inner = (squash(node.text) if words else '') + ''.join(
            out(child, words) + (squash(child.tail) if words else '') for child in node)
        return '<%s%s>%s</%s>' % (node.tag, attrs, inner, node.tag) if inner else '<%s%s/>' % (node.tag, attrs)

    facts = ''.join('<li><strong>%s</strong><span>%s</span></li>' % (esc(fact['big']), esc(fact['label']))
                    for fact in picture.get('facts', []))
    return ('<figure class="bd-pic"><figcaption>%s</figcaption><div class="bd-frame"%s>'
            '<svg class="bd-art" viewBox="%s" role="img" aria-label="%s">%s</svg></div>'
            '<p class="bd-pan">Slide the picture sideways to see all of it.</p>%s</figure>'
            % (esc(picture['caption']), ' data-shot' if picture.get('screenshot') else '', VIEWBOX, esc(picture['alt']),
               ''.join(out(child, False) for child in root), '<ul class="bd-facts">' + facts + '</ul>' if facts else ''))


def legend_html(number, label, question):
    return ('<legend><span class="bd-kind">%s</span><span class="bd-ask"><span class="bd-n">%d</span>'
            '<span class="bd-qt">%s</span></span></legend>' % (label, number, esc(question)))


def questions_html(questions, offset, first, way=None, shown=True):
    """Each question the same way: why it is his, one plain sentence, the one or two facts that decide it, every
    answer as "Label: what happens", "My pick:", and under them the footnote. A question that waits on something
    else says so and cannot be picked yet."""
    out = []
    for number, question in enumerate(questions):
        key = question['key']
        name = way['key'] + ':' + key if way else key
        waiting = question.get('waiting')
        kind, label = mark(question.get('requires_explicit') or [])
        out.append('<fieldset class="bd-q" data-lavish-question="%s" data-i="%d" data-kind="%s"%s%s>%s%s<ul class="bd-know">%s</ul>'
                   '<div class="bd-opts">'
                   % (esc(key), offset + number, kind, ' data-wait' if waiting else '', way_attrs(way, shown),
                      legend_html(first + number, label, question['question']),
                      '<p class="bd-wait"><b>On hold:</b> %s</p>' % esc(waiting) if waiting else '',
                      ''.join('<li class="bd-fact">%s</li>' % esc(fact) for fact in question['facts'])))
        for option in question['options']:
            recommended = option['value'] == question['recommended']
            if recommended:
                mine = option['label']
            out.append('<div class="bd-opt">%s<p class="bd-opt-body"><b class="bd-opt-label">%s:</b> '
                       '<span class="bd-opt-detail">%s</span></p></div>'
                       % (pick(name, option['value'], recommended, option['label'],
                               option['value'] == question.get('picked'), bool(waiting)),
                          esc(option['label']), esc(option['detail'])))
        out.append('</div><p class="bd-mine"><b>My pick:</b> %s.%s</p>%s%s</fieldset>'
                   % (esc(mine), ' ' + esc(question['why']) if 'why' in question else '', foot_html(question.get('note')),
                      WRITE % ('Write it instead', esc(name), 'Your words: ' + esc(question['question']))))
    return ''.join(out)


def directions_html(ways, flags):
    """Question 1 on a board with several directions: one card per direction, rows lined up. The rows are its facts."""
    kind, label = mark(flags)
    out = ['<fieldset class="bd-q bd-q-way" data-lavish-question="direction" data-i="0" data-kind="%s">%s'
           '<div class="bd-opts bd-ways" style="--ways: %d">' % (kind, legend_html(1, label, 'Which direction?'), len(ways))]
    for way in ways:
        recommended = way.get('recommended', False)
        out.append('<div class="bd-opt bd-way"><div class="bd-way-top">%s%s</div><span class="bd-way-name">%s</span>'
                   '<span class="bd-way-story">%s</span><span class="bd-way-row"><b>Risk</b>%s</span>'
                   '<span class="bd-way-row"><b>Cost</b>%s</span></div>'
                   % (pick('direction', way['key'], recommended, way['name']),
                      '<span class="bd-rec">My pick</span>' if recommended else '',
                      esc(way['name']), esc(way['story']), esc(way['risk']), esc(way['cost'])))
    out.append('</div>')
    for way in ways:
        if way.get('recommended'):
            out.append('<p class="bd-way-why"><b>Why %s</b>%s</p>' % (esc(way['name']), esc(way['why'])))
    out.append(WRITE % ('Write it instead', 'direction', 'Your words: Which direction?') + '</fieldset>')
    return ''.join(out)


def head_html(data):
    return '<h1 class="bd-title"><span class="bd-id">%s:</span> %s</h1>' % (esc(data['ticket']), esc(data['title']))


def words_html(words):
    return '<blockquote class="bd-words"><p>“%s”</p><footer>%s</footer></blockquote>' % (esc(words['quote']), esc(words['from']))


def decided_html(items):
    """What was decided for him: one line each with its reason or its vision line, and a way to say it is wrong."""
    if not items:
        return ''
    out = ['<section class="bd-part bd-decided"><h2 class="bd-h">Decided for you<span class="bd-h-n">say if wrong</span></h2>'
           '<ul class="bd-made">']
    for item in items:
        if 'why' in item:
            reason = '<p class="bd-made-why">%s</p>' % esc(item['why'])
        else:
            reason = ('<p class="bd-made-why bd-cite"><b>Vision, line %d</b>“%s”</p>'
                      % (item['vision']['line'], esc(item['vision']['quote'])))
        out.append('<li class="bd-made-row" data-lavish-question="decided.%s"><div class="bd-made-main"><p class="bd-made-say">%s</p>%s</div>'
                   '<button type="button" class="bd-wrong" aria-pressed="false">Wrong?</button>'
                   '<textarea class="bd-wrong-box" name="wrong.%s" rows="2" hidden aria-label="What it should be: %s"></textarea></li>'
                   % (esc(item['key']), esc(item['say']), reason, esc(item['key']), esc(item['say'])))
    out.append('</ul></section>')
    return ''.join(out)


def call_html(total, picks):
    """The questions, or the plain statement that there is nothing to decide."""
    out = ['<section class="bd-part bd-call bd-answer"><h2 class="bd-h">Your call%s</h2><div id="fm-board-settled"></div>'
           % ('<span class="bd-h-n">%d question%s</span>' % (total, '' if total == 1 else 's') if total else '')]
    if total:
        out.append('<div class="bd-picks">' + picks + '</div></section>')
    else:
        out.append('<div class="bd-none" data-lavish-question="go"><p class="bd-none-t">Nothing to decide, say go.</p>'
                   '<p class="bd-none-d">Every call on this ticket is already made.</p></div></section>')
    return ''.join(out)


def send_html(total):
    """The one send, last on the page so it stays on the bottom edge."""
    if total:
        return ('<div class="bd-send"><span class="bd-count" role="status">0 of %d picked</span>'
                '<button type="button" class="bd-jump">See the question%s</button>'
                '<button type="button" class="bd-all">%s</button>'
                '<button type="button" class="bd-send-btn">Send pick%s</button></div>'
                % (total, '' if total == 1 else 's', 'Use my pick' if total == 1 else 'Use my picks', '' if total == 1 else 's'))
    return ('<div class="bd-send"><span class="bd-count" role="status">Nothing to decide</span>'
            '<button type="button" class="bd-send-btn">Say go</button></div>')


def detail_html(data, label):
    """The one closed footer: everything he does not need in order to answer."""
    out = []
    for section in data.get('detail', []):
        out.append('<h3>%s</h3>' % esc(section['title']))
        if 'lines' in section:
            out.append('<ul>' + ''.join('<li>%s</li>' % esc(line) for line in section['lines']) + '</ul>')
        else:
            out.append('<p class="bd-more-text">%s</p>' % esc(section['text']))
    return ('<section class="bd-part bd-extra"><details class="bd-more" id="builder-detail"><summary>%s</summary>'
            '<div class="bd-more-body">%s<p class="bd-more-text">%s</p></div></details></section>'
            % (label, ''.join(out), esc(data['builder_detail'])))


def render_plan_board(data, picture):
    ways = data.get('directions', [])
    out = ['<section id="tldr" class="bd-part bd-top"><header class="bd-head">%s<p class="bd-gist">%s</p></header>%s</section>'
           % (head_html(data), esc(data['tldr']), picture), decided_html(data.get('decided', []))]
    if ways:
        opening = next((way for way in ways if way.get('recommended')), ways[0])
        picks, offset = [directions_html(ways, data.get('direction_requires_explicit') or [])], 1
        for way in ways:
            picks.append(questions_html(way['questions'], offset, 2, way, way is opening))
            offset += len(way['questions'])
        total = 1 + len(opening['questions'])
    else:
        picks, total = [questions_html(data['questions'], 0, 1)], len(data['questions'])
    out += [call_html(total, ''.join(picks)), detail_html(data, 'More detail'), send_html(total)]
    return 'plan', ''.join(out)


def row_html(kind, name, claim, detail, side_label, side):
    """One claim he can leave a note on: the claim, anything more, and beside it where it comes from or how sure it is."""
    return ('<li class="rb-row %s" id="%s"><div class="rb-main"><p class="rb-claim">%s</p>%s</div>%s</li>'
            % (kind, name, esc(claim), '<p class="rb-detail">%s</p>' % esc(detail) if detail else '',
               '<p class="rb-side"><b>%s</b>%s</p>' % (side_label, side) if side else ''))


def render_research(data, picture):
    questions = data.get('questions', [])
    out = ['<section id="tldr" class="bd-part bd-top rb-top"><header class="bd-head">%s</header>'
           '<div class="rb-lead"><p class="rb-answer">%s</p>%s</div>%s</section>'
           % (head_html(data), esc(data['answer']), words_html(data['words']), picture)]
    if questions:
        out.append(call_html(len(questions), questions_html(questions, 0, 1)))
    out.append('<section class="bd-part rb-found"><h2 class="bd-h">What we found</h2>'
               '<p class="bd-note">One fact to a line, each with where it comes from. Leave a note on any line you doubt.</p>')
    topic = None
    for number, fact in enumerate(data['found']):
        if number == 0 or fact.get('topic') != topic:
            topic = fact.get('topic')
            out.append(('</ul>' if number else '') + ('<h3 class="rb-topic">%s</h3>' % esc(topic) if topic else '')
                       + '<ul class="rb-rows">')
        source = esc(fact['source'])
        if 'link' in fact:
            source = '<a href="%s" target="_blank" rel="noopener">%s</a>' % (esc(fact['link']), source)
        out.append(row_html('rb-fact', 'found-%d' % (number + 1), fact['claim'], fact.get('detail'), 'Source', source))
    out.append('</ul></section>')
    if data.get('expect'):
        out.append('<section class="bd-part rb-expect"><h2 class="bd-h">What we expect<span class="rb-tag">A guess, not a fact</span></h2>'
                   '<ul class="rb-rows">'
                   + ''.join(row_html('rb-guess', 'expect-%d' % number, guess['claim'], guess['because'], 'How sure', esc(guess['sure']))
                             for number, guess in enumerate(data['expect'], 1)) + '</ul></section>')
    out.append('<section class="bd-part rb-open"><h2 class="bd-h">What we could not check</h2>'
               '<p class="rb-sure" id="sure"><b>How sure we are</b>%s</p><ul class="rb-rows">%s</ul></section>'
               % (esc(data['sure']), ''.join(row_html('rb-gap', 'open-%d' % number, gap['gap'], None, 'Why not', esc(gap.get('why', '')))
                                             for number, gap in enumerate(data['unverified'], 1))))
    if data.get('watch'):
        out.append('<section class="bd-part rb-watch"><h2 class="bd-h">What to watch next</h2><ol class="rb-rows">'
                   + ''.join('<li class="rb-row rb-date" id="watch-%d"><p class="rb-when">%s</p><div class="rb-main">'
                             '<p class="rb-claim">%s</p>%s</div></li>'
                             % (number, esc(watch['when']), esc(watch['what']),
                                '<p class="rb-detail">%s</p>' % esc(watch['means']) if 'means' in watch else '')
                             for number, watch in enumerate(data['watch'], 1)) + '</ol></section>')
    out.append(detail_html(data, 'Full notes and sources'))
    if questions:
        out.append(send_html(len(questions)))
    return ('research-pick' if questions else 'research'), ''.join(out)


DECISION = 'fm-plan-board.v4'
FORMATS = {DECISION: (validate_plan_board, render_plan_board),
           'fm-research-brief.v1': (validate_research, render_research)}


def asked(data):
    """The payload as the round policy reads it (bin/fm_board_rounds.py): each direction is a plan. A question that
    waits on something else is not his to pick yet, so no round may settle it and the board does not wait on it."""
    def open_only(questions):
        return [question for question in questions if 'waiting' not in question]

    if 'directions' not in data:
        return dict(ticket=data['ticket'], questions=open_only(data.get('questions', [])))
    return dict(ticket=data['ticket'], direction_requires_explicit=data.get('direction_requires_explicit', []),
                plans=[dict(key=way['key'], name=way['name'], recommended=way.get('recommended', False),
                            questions=open_only(way['questions'])) for way in data['directions']])


def render(data, root, template):
    picture = picture_html(data['picture'], root) if 'picture' in data else ''
    kind, board = FORMATS[data['schema']][1](data, picture)
    board += '<script type="application/json" id="fm-board-policy">' + json_text(policy(asked(data))) + '</script>'
    board += '<script type="application/json" id="fm-board-answers">{}</script>'
    board += '' if 'id="fm-board-settled"' in board else '<div id="fm-board-settled"></div>'
    replacements = {'TITLE': esc(data['ticket'] + ': ' + data['title']), 'BOARD': board, 'KIND': kind}
    for key in replacements:
        require(template.count('__FM_PLAN_' + key + '__') == 1, 'invalid template slot: ' + key)
    return re.sub(r'__FM_PLAN_(TITLE|BOARD|KIND)__', lambda match: replacements[match.group(1)], template)


try:
    template, *args = sys.argv[1:]
    require(args and ((args[0] == 'build' and len(args) == 3) or (args[0] == 'lint' and len(args) == 2)),
            'usage: fm-plan-board.sh build <payload.json> <board.html> | lint <board.html>')
    if args[0] == 'lint':
        print(f'lint: passed ({lint(Path(args[1]).read_text(encoding="utf-8"))} visible words)')
    else:
        data = json.loads(Path(args[1]).read_text(encoding='utf-8'))
        board = render(data, validate(data, Path(args[1]).resolve().parent), Path(template).read_text(encoding='utf-8'))
        target = Path(args[2])
        if target.exists():
            previous = target.read_text(encoding='utf-8')
            old_rules = embedded(previous, 'fm-board-policy')
            if old_rules and old_rules.get('ticket') == data['ticket']:
                rules = embedded(board, 'fm-board-policy')
                rules['limit'] = old_rules['limit']
                for name, value in [('fm-board-policy', rules), ('fm-board-answers', embedded(previous, 'fm-board-answers') or {})]:
                    board = re.sub(r'(<script type="application/json" id="' + name + r'">).*?(</script>)',
                                   lambda m: m[1] + json_text(value) + m[2], board, flags=re.S)
        words = lint(board)
        temporary = None
        try:
            with tempfile.NamedTemporaryFile(mode='w', encoding='utf-8', dir=target.parent, delete=False) as output:
                temporary = output.name
                output.write(board)
            if target.exists():
                os.chmod(temporary, stat.S_IMODE(target.stat().st_mode))
            os.replace(temporary, target)
        finally:
            if temporary and os.path.exists(temporary):
                os.unlink(temporary)
        print(f'board: {target}\nlint: passed ({words} visible words)')
except (OSError, ValueError) as error:
    sys.exit('fm-plan-board: ' + str(error))
PY
[ "${1:-}" != build ] || "$ROOT/bin/fm-board-live.sh" stamp "$3" >/dev/null
