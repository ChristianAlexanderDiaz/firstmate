#!/usr/bin/env bash
# Public-interface board validation, rendered structure, and pre-show lint, for both formats:
# the decision board and the research brief, and the hand-drawn picture either may carry.
# The decision board's fixed order, the facts each question carries, the decided list, the
# closed footer and the long-middle lint are all exercised here.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-plan-board)
python3 - "$ROOT" "$TMP_ROOT" <<'PY'
import copy
from html.parser import HTMLParser
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

root, scratch = map(Path, sys.argv[1:])
command = ['bash', str(root / 'bin/fm-plan-board.sh')]
sample = json.loads((root / 'tests/assets/plan-board-sample.json').read_text())
research = json.loads((root / 'tests/assets/research-brief-sample.json').read_text())
art = (root / 'tests/assets/plan-board-sample-picture.svg').read_text()
shutil.copy(root / 'tests/assets/plan-board-sample-picture.svg', scratch)
payload = scratch / 'payload.json'
board = scratch / 'board.html'
drawn = scratch / 'drawn.svg'
MOVE = 'move each reason into its question ("facts") and the rest into the closed footer ("detail")'
LONG_MIDDLE = 'the board runs long above the questions: only the top line, the picture and the decided list sit there; ' + MOVE


def run(args, expected=None):
    result = subprocess.run(command + list(map(str, args)), capture_output=True, text=True)
    if expected is None:
        assert result.returncode == 0, result.stderr
    else:
        assert result.returncode != 0, f'accepted bad input: {expected}'
        assert expected in result.stderr, result.stderr
    return result.stdout


def build(data, expected=None):
    payload.write_text(json.dumps(data))
    return run(['build', payload, board], expected)


def changed(mutate, base=sample):
    data = copy.deepcopy(base)
    mutate(data)
    return data


def draw(markup, expected=None, **more):
    """Build the sample board around one hand-drawn picture."""
    drawn.write_text(markup)
    return build(changed(lambda d: d['picture'].update(file='drawn.svg', **more)), expected)


class Inspect(HTMLParser):
    voids = {'meta', 'input', 'rect', 'line', 'circle', 'path'}

    def __init__(self):
        super().__init__()
        self.tags = []
        self.text = []
        self.stack = []
        self.unshown = []
        self.labelled = []
        self.folded = []
        self.parts = []
        self.cards = []

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        self.tags.append((tag, attrs))
        names = (attrs.get('class') or '').split()
        if self.stack and self.stack[-1][1].get('class') == 'bd-page' and tag != 'script':
            self.parts.append(attrs.get('class') or attrs.get('id'))
        if tag == 'fieldset':
            self.cards.append([])
        if tag not in self.voids:
            self.stack.append((tag, attrs))
        if 'bd-fact' in names:
            self.cards[-1].append('fact')
        elif 'bd-opt' in names:
            self.cards[-1].append('option')
        elif 'bd-mine' in names:
            self.cards[-1].append('mine')
        elif 'bd-qt' in names:
            self.cards[-1].append('question')
        elif 'bd-kind' in names:
            self.cards[-1].append('kind')

    def handle_endtag(self, tag):
        if tag not in self.voids:
            self.stack.pop()

    def handle_data(self, text):
        self.text.append(text)
        if any('hidden' in attrs for _, attrs in self.stack):
            self.unshown.append(text)
        if any(tag == 'label' for tag, _ in self.stack):
            self.labelled.append(text)
        if any(tag == 'details' for tag, _ in self.stack) and not any(tag == 'summary' for tag, _ in self.stack):
            self.folded.append(text)

    def having(self, tag, **wanted):
        return [attrs for name, attrs in self.tags
                if name == tag and all(attrs.get(key.replace('_', '-')) == value for key, value in wanted.items())]


def inspect():
    parsed = Inspect()
    parsed.feed(board.read_text())
    return parsed


def ask(mutate, number=0):
    """The sample with one of its questions changed."""
    return changed(lambda d: mutate(d['questions'][number]))


def asked(**more):
    return ask(lambda q: q.update(more))


def answer(**more):
    return ask(lambda q: q['options'][0].update(more))


def made(**more):
    return changed(lambda d: d['decided'][0].update(more))


build(sample)
original = board.read_text()
run(['lint', board])
parsed = inspect()
questions = sample['questions']
assert ''.join(parsed.text).count('TOOL-1: make the next choice easier') == 2  # the page title and the heading
assert sample['tldr'] in parsed.text
assert len(parsed.having('input', type='radio')) == 4
assert not any('checked' in attrs for tag, attrs in parsed.tags if tag == 'input')
assert len([1 for attrs in parsed.having('input', type='radio') if 'data-rec' in attrs]) == 2
assert len(parsed.having('p', **{'class': 'bd-mine'})) == 2 and parsed.text.count('My pick:') == 2
assert [attrs['data-lavish-question'] for attrs in parsed.having('fieldset')] == ['review-length', 'rollout']
boxes = parsed.having('textarea')
assert len(boxes) == 4 and all('hidden' in attrs for attrs in boxes)
assert [1 for attrs in parsed.having('details') if 'open' not in attrs and attrs['id'] == 'builder-detail'] == [1]
print('ok - valid payload renders the ticket, questions, recommendations, free text and collapsed detail')

assert parsed.parts == ['bd-part bd-top', 'bd-part bd-decided', 'bd-part bd-call bd-answer', 'bd-part bd-extra', 'bd-send']
page = ' '.join(parsed.text)
order = [page.index(part) for part in (sample['tldr'], sample['picture']['caption'], 'Decided for you', sample['decided'][0]['say'],
                                        'Your call', questions[0]['question'], questions[1]['question'], 'More detail')]
assert order == sorted(order)
assert not parsed.having('section', **{'class': 'bd-part bd-plan'}) and not parsed.having('blockquote')
assert 'If you say go' not in page and 'Could go wrong' not in page
print('ok - the page is the top line, the picture, the decided list, the questions and the closed footer, in that order and nothing else')

assert parsed.cards == [['kind', 'question', 'fact', 'fact', 'option', 'option', 'mine'], ['kind', 'question', 'fact', 'option', 'option', 'mine']], parsed.cards
facts = parsed.having('li', **{'class': 'bd-fact'})
assert len(facts) == 3
for question in questions:
    for fact in question['facts']:
        assert fact in parsed.text and fact not in parsed.folded and fact not in parsed.unshown
for mutate, expected in [
    (lambda q: q.pop('facts'), 'question review-length: write the one or two facts that decide it into the question ("facts")'),
    (lambda q: q.update(facts=[]), 'question review-length: no deciding fact'),
    (lambda q: q.update(facts=q['facts'] + ['It is also the faster way to read.']), 'question review-length: at most two deciding facts'),
    (lambda q: q.update(facts=['Today you read ' + 'very ' * 14 + 'many words before it.']), 'a deciding fact is one short line, at most 18 words'),
    (lambda q: q.update(facts=['Today you read a lot. It is slow.']), 'plain words: question fact must be one sentence'),
    (lambda q: q.update(facts=['Today the JSON is long.']), 'plain words: question fact uses JSON'),
    (lambda q: q.update(facts=['Today Opus writes them long.']), 'plain words: question fact uses Opus'),
    (lambda q: q.update(facts='Today you read a lot.'), 'question review-length: no deciding fact'),
]:
    build(ask(mutate), expected)
build(asked(facts=['Today you read 640 words before the first choice.']))
assert inspect().cards[0] == ['kind', 'question', 'fact', 'option', 'option', 'mine']
build(sample)
print('ok - each question card carries its own one or two short deciding facts above the answers, and refuses none, a third or a long one')

assert [attrs['data-kind'] for attrs in parsed.having('fieldset')] == ['taste', 'taste'] and parsed.text.count('Your taste') == 2
build(ask(lambda q: q.pop('taste')), 'question review-length: an obvious or easy-to-undo call is yours to make, so decide it and list it under "decided"')
build(changed(lambda d: [q.pop('taste') for q in d['questions']]), 'list it under "decided"')
build(asked(taste=False), '"taste" is true or left out')
for flag, label in [('destructive', 'Deletes something'), ('irreversible', 'Cannot be undone'),
                    ('security-sensitive', 'Touches safety'), ('merge', 'Goes live')]:
    build(ask(lambda q: (q.pop('taste'), q.update(requires_explicit=[flag]))))
    marked = inspect()
    assert [attrs['data-kind'] for attrs in marked.having('fieldset')] == ['risk', 'taste']
    assert label + ': waits for your pick' in marked.text
    run(['lint', board])
build(asked(requires_explicit=['merge', 'destructive']))
assert 'Deletes something: waits for your pick' in inspect().text
build(sample)
print('ok - a question says why it is his: a matter of taste, or a risk that waits for his pick, and an unmarked one belongs in the decided list')

rows = parsed.having('li', **{'class': 'bd-made-row'})
assert [attrs['data-lavish-question'] for attrs in rows] == ['decided.look', 'decided.old-reviews']
assert 'Decided for you' in parsed.text and 'say if wrong' in parsed.text
flags = parsed.having('button', **{'class': 'bd-wrong'})
assert len(flags) == 2 and all(attrs['aria-pressed'] == 'false' for attrs in flags) and parsed.text.count('Wrong?') == 2
assert len(parsed.having('textarea', **{'class': 'bd-wrong-box'})) == 2
for item in sample['decided']:
    assert item['say'] in parsed.text and item['say'] not in parsed.folded
assert sample['decided'][0]['why'] in parsed.text
assert 'Vision, line 12' in parsed.text and '“Ship the small change first, then polish.”' in parsed.text
build(changed(lambda d: d.pop('decided')))
assert 'Decided for you' not in ' '.join(inspect().text)
assert inspect().parts == ['bd-part bd-top', 'bd-part bd-call bd-answer', 'bd-part bd-extra', 'bd-send']
run(['lint', board])
for data, expected in [
    (changed(lambda d: d.update(decided=[dict(d['decided'][0], key='k%d' % n) for n in range(9)])), 'decided: at most 8 lines'),
    (made(vision={'line': 3, 'quote': 'Ship it.'}), 'one of the two'),
    (changed(lambda d: d['decided'][0].pop('why')), 'one of the two'),
    (made(key='old-reviews'), 'decided key: unique'),
    (made(key='k' * 101), 'decided key: unique, at most 100 characters'),
    (made(key='bad key'), 'invalid identifier'),
    (made(say='The JSON keeps its look.'), 'plain words: decided say uses JSON'),
    (made(say='It keeps its look. It is fine.'), 'must be one sentence'),
    (made(why='Claude likes it.'), 'plain words: decided why uses Claude'),
    (made(extra='x'), 'missing or unexpected fields'),
    (changed(lambda d: d['decided'][1]['vision'].update(line=0)), 'the line number in the vision document'),
    (changed(lambda d: d['decided'][1]['vision'].update(line='12')), 'the line number in the vision document'),
    (changed(lambda d: d['decided'][1]['vision'].update(quote='word ' * 41)), 'at most 40 words'),
    (changed(lambda d: d['decided'][1]['vision'].pop('quote')), 'missing or unexpected fields'),
    (asked(key='decided.look'), 'question key decided.look is reserved'),
]:
    build(data, expected)
build(changed(lambda d: d['decided'][1]['vision'].update(quote='The API on Opus stays free for every worker.')))
run(['lint', board])
build(sample)
print('ok - what was decided for him is a short list, each line with its reason or its vision line and a way to say it is wrong')

again = 'asks again what is already decided ("%s"): a decided call is never asked twice; drop the question'
build(asked(key='look'), 'question look ' + again % sample['decided'][0]['say'])
build(made(say='A review opens on a short overview.'), 'question review-length ' + again % 'A review opens on a short overview.')
build(made(say='Reviews open on short overviews now.'), 'question review-length asks again what is already decided')
build(asked(question='Should every review keep the same look?'), 'question review-length asks again what is already decided')
build(made(say='A review keeps its short title.'))
build(sample)
print('ok - a call shows in one place: a question that shares a decided line\'s key or says nearly the same words refuses')

assert parsed.text.count('Yes:') == 2 and parsed.text.count('No:') == 2
assert ' Yes. ' + questions[0]['why'] in parsed.text
notes = parsed.having('p', **{'class': 'bd-foot'})
assert len(notes) == 1 and notes[0].get('role') == 'note'
assert questions[0]['note'] in parsed.text and questions[0]['note'] not in parsed.unshown
for key in ('why', 'note'):
    build(ask(lambda q: q.update({key: questions[0][key]}), 1))
build(ask(lambda q: q.pop('note')))
assert not inspect().having('p', **{'class': 'bd-foot'})
build(sample)
original = board.read_text()  # each build stamps a new live revision
print('ok - each question reads Yes, No and My pick, with its names and numbers in a footnote under it')

assert parsed.having('html')[0].get('data-lavish-annotate') == 'on'
for option in questions[0]['options']:
    assert option['label'] + ':' in parsed.text and option['label'] + ':' not in parsed.labelled
    assert option['detail'] not in parsed.labelled
print('ok - option words sit outside the pick control so a note can land on them')

for key in ('schema', 'ticket', 'title', 'tldr', 'builder_detail'):
    build(changed(lambda d: d.pop(key)), 'missing or unexpected fields')
build(changed(lambda d: d.pop('questions')), 'payload: give "questions", or 2 to 3 "directions" in their place')
for key in ('key', 'question', 'options', 'recommended', 'why'):
    build(ask(lambda q: q.pop(key)), 'missing or unexpected fields')
for key in questions[0]['options'][0]:
    build(ask(lambda q: q['options'][0].pop(key)), 'missing or unexpected fields')
build(answer(say='It opens short.'), 'missing or unexpected fields')
build(asked(extra='x'), 'missing or unexpected fields')
build(changed(lambda d: d.update(extra='x')), 'missing or unexpected fields')
assert board.read_text() == original
print('ok - missing and unexpected fields refuse without replacing the existing board')

for name in ('fm-plan-board.v2', 'fm-plan-board.v3'):
    build(changed(lambda d: d.update(schema=name)), name + ' is retired: write the payload as fm-plan-board.v4')
gone = 'The middle section is gone: write it into the question it decides ("facts"), or move it into a "detail" section in the closed footer'
for key in ('changes', 'seen', 'touches', 'wont', 'risk', 'undo', 'done', 'proof'):
    build(changed(lambda d: d.update({key: ['It changes the page.']})), f'payload: "{key}" is retired. {gone}')
build(changed(lambda d: d.update(plans=[{'questions': d['questions']}])),
      'payload: "plans" is retired. Put the questions in "questions", or 2 to 3 "directions" in their place')
build(changed(lambda d: d.update(defaults=[{'label': 'Look', 'value': 'The same'}])),
      'payload: "defaults" is retired. List what you decided under "decided"')
build(changed(lambda d: d.update(words={'quote': 'make it short', 'from': 'You'})),
      'payload: "words" is retired. His own words go in a "detail" section in the closed footer')
assert board.read_text() == original
print('ok - the retired format and each field that fed its middle section refuse with where that part moves')

for line in sample['detail'][0]['lines'] + [sample['detail'][3]['text'], sample['builder_detail']]:
    assert line in parsed.folded
assert [title for title in ('What could go wrong', 'How to undo it', 'Done when', 'Your words') if title in parsed.folded] == [
    section['title'] for section in sample['detail']]
build(changed(lambda d: d.pop('detail')))
run(['lint', board])
assert inspect().folded == [sample['builder_detail']]
build(changed(lambda d: d['detail'].append({'title': 'Builder notes', 'text': 'The JSON schema sets task_id in bin/worker.sh for Codex.'})))
run(['lint', board])
for mutate, expected in [
    (lambda d: d.update(detail=[]), 'detail: 1 to 12 sections'),
    (lambda d: d.update(detail=d['detail'][:1] * 13), 'detail: 1 to 12 sections'),
    (lambda d: d['detail'][0].update(text='More.'), 'one of the two'),
    (lambda d: d['detail'][0].pop('lines'), 'one of the two'),
    (lambda d: d['detail'][0].pop('title'), 'missing or unexpected fields'),
    (lambda d: d['detail'][0].update(lines=[]), 'detail lines: 1 to 24 items'),
    (lambda d: d['detail'][0].update(lines=['More.'] * 25), 'detail lines: 1 to 24 items'),
    (lambda d: d['detail'][0].update(title=' '), 'nonblank text'),
]:
    build(changed(mutate), expected)
build(sample)
print('ok - everything else waits in the one closed footer, as titled sections that are not held to plain words')

for words, expected in [
    ('word ' * 30 + 'more.', 'the top line runs long'),
    ('Reviews are slow. They are long. They need a fix.', 'the top line runs long'),
]:
    build(changed(lambda d: d.update(tldr=words)), expected + ': say what this is and the bottom line in at most two sentences and 30 words, and ' + MOVE)
build(changed(lambda d: d.update(tldr='Reviews take too long to answer.')))
print('ok - the top line is what this is and the bottom line, and a longer one refuses with where the rest moves')

for key in ('picture',):
    build(changed(lambda d: d.pop(key)))
build(changed(lambda d: d['picture'].pop('facts')))
build(changed(lambda d: d['picture'].update(facts=[{'big': '1', 'label': 'x'}] * 3)), 'facts: at most 2')
build(changed(lambda d: d['picture'].update(bars=[])), 'no longer draws bars')
build(changed(lambda d: d['picture'].update(kind='comparison')), 'no longer draws bars')
for key in ('caption', 'alt', 'file'):
    build(changed(lambda d: d['picture'].pop(key)), 'picture: missing or unexpected fields')
build(changed(lambda d: d['picture'].update(file='absent.svg')), 'fm-plan-board:')
build(changed(lambda d: d['picture'].update(file='picture.png')), 'an svg file is required')
build(changed(lambda d: d['picture'].update(alt='It shows the JSON.')), 'plain words: picture alt uses JSON')
build(sample)
parsed = inspect()
frames, arts = parsed.having('div', **{'class': 'bd-frame'}), parsed.having('svg', **{'class': 'bd-art'})
assert len(frames) == 1 and 'style' not in frames[0] and 'data-shot' not in frames[0] and len(arts) == 1
assert arts[0]['viewbox'] == '0 0 640 216' and arts[0]['aria-label'] == sample['picture']['alt']
assert 'Today' in parsed.text and '640 words' in parsed.text and len(parsed.having('g', id='pic-today')) == 1
assert 'Before and after' not in board.read_text()
print('ok - the picture is optional and still checked: one hand-drawn svg in the fixed frame, under the top line')

draw(art)
arrow = ('<defs><marker id="pic-arrow" viewBox="0 0 8 8" markerWidth="8" markerHeight="8" refX="7" refY="4" orient="auto">'
         '<path d="M0 0 L8 4 L0 8 Z" fill="var(--ink)"/></marker></defs>'
         '<line x1="250" y1="120" x2="330" y2="120" stroke="var(--ink)" marker-end="url(#%s)"/></svg>')
draw(art.replace('</svg>', arrow % 'pic-arrow'))
pixel = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=='
shot = '<image href="%s" x="250" y="100" width="60" height="40"/></svg>'
draw(art.replace('</svg>', shot % pixel), screenshot=True)
assert 'data-shot' in inspect().having('div', **{'class': 'bd-frame'})[0]
run(['lint', board])
for old, new, expected in [
    ('viewBox="0 0 640 216"', 'viewBox="0 0 1100 250"', 'draw it to fit the frame'),
    ('viewBox="0 0 640 216"', 'viewBox="0 0 640 216" width="900"', 'the svg root carries viewBox only'),
    ('fill="var(--accent)"', 'fill="#d97757"', 'is not a page colour'),
    ('stroke="var(--ring)"', 'stroke="red"', 'is not a page colour'),
    ('<g id="pic-today">', '<g id="pic-today" style="fill: red">', 'style is not allowed'),
    ('<g id="pic-today">', '<g id="today">', 'ids are unique and start with pic-'),
    ('<g id="pic-after">', '<g id="pic-today">', 'ids are unique and start with pic-'),
    ('class="p-soft"', 'class="shout"', 'classes are'),
    ('font-size="15"', 'font-size="9"', 'too small to read'),
    ('>Today<', '>Today every review makes you read a great deal<', 'a label is a few words'),
    ('x="24" y="12" width="150"', 'x="24" y="12" width="700"', 'reaches outside'),
    ('<text x="202" y="181">', '<text x="610" y="181">', 'reaches outside'),
    ('</svg>', '<svg viewBox="0 0 10 10"/></svg>', 'one svg, not one inside another'),
    ('</svg>', '<script>alert(1)</script></svg>', '<script> is not allowed'),
    ('</svg>', '<foreignObject/></svg>', '<foreignObject> is not allowed'),
    ('</svg>', '<linearGradient id="pic-fade"/></svg>', '<linearGradient> is not allowed'),
    ('</svg>', '<rect onclick="go()" width="1" height="1"/></svg>', 'onclick is not allowed'),
    ('</svg>', shot % pixel, 'no images'),
    ('</svg>', arrow % 'arrow', 'points at a pic- id'),
    ('</svg>', ''.join('<text x="300" y="%d">More</text>' % (20 + 9 * n) for n in range(14)) + '</svg>', 'over 20 labels'),
    ('<svg ', '<!DOCTYPE svg><svg ', 'plain svg only'),
    ('</svg>', '</svg', 'not well formed'),
]:
    assert old in art, old
    draw(art.replace(old, new, 1), expected)
draw(art.replace('</svg>', shot % 'https://example.com/shot.png'), 'embedded as a data:', screenshot=True)
draw(re.sub(r'<text[^>]*>[^<]*</text>', '', art), 'label what it shows')
draw('<p>not a picture</p>', 'one svg is required')
print('ok - a hand-drawn picture is held to the frame, the page colours, short labels and shapes only; a screenshot is the one image')

for field, value, expected in [
    ('schema', 'fm-plan-board.v1', 'unsupported schema'),
    ('ticket', 'tool-1', 'an id such as TOOL-112'),
    ('title', '  ', 'nonblank text'),
    ('questions', {}, 'questions must be a list'),
    ('builder_detail', 1, 'nonblank text'),
]:
    build(changed(lambda d: d.update({field: value})), expected)
for mutate, expected in [
    (lambda q: q.update(recommended='absent'), 'must match an option'),
    (lambda q: q['options'][1].update(value='reconcile'), 'option value reconcile is reserved'),
    (lambda q: q.update(options=q['options'][:1]), 'at least two options'),
    (lambda q: q['options'][1].update(value=q['options'][0]['value']), 'duplicate option'),
    (lambda q: q.update(key='bad key'), 'invalid identifier'),
    (lambda q: q.update(key='go'), 'question key go is reserved'),
    (lambda q: q.update(question=None), 'nonblank text'),
]:
    build(ask(mutate), expected)
build(changed(lambda d: d['questions'].append(d['questions'][0])), 'duplicate question')
build(changed(lambda d: d.update(directions=[])), 'payload: give "questions", or 2 to 3 "directions" in their place')
payload.write_text('{')
run(['build', payload, board], 'fm-plan-board:')
print('ok - malformed and inconsistent payloads refuse')

for data, expected in [
    (asked(question='Should a review open a PR?'), 'plain words: question uses PR'),
    (asked(why='It ' + 'really ' * 24 + 'helps.'), 'over 24 words'),
    (asked(why='It changes the notes/page file.'), 'names a file'),
    (answer(detail='The schema changes.'), 'plain words: option detail uses schema'),
    (made(why='The merge can fail.'), 'plain words: decided why uses merge'),
    (changed(lambda d: d.update(tldr='The JSON is long.')), 'plain words: tldr uses JSON'),
]:
    build(data, expected)
print('ok - every part of a decision board is held to plain words and short sentences')

for data, expected in [
    (asked(question='Should Codex helpers stop polling GitHub?'), 'plain words: question uses Codex, GitHub, polling'),
    (asked(why='It saves tokens on Opus.'), 'plain words: question why uses Opus, tokens'),
    (asked(waiting='The pipeline fix waits on a check.'), 'plain words: question waiting uses pipeline'),
    (answer(detail='The worker stops at the rate limit.'), 'plain words: option detail uses rate limit, worker'),
    (answer(label='Use Sonnet'), 'plain words: option label uses Sonnet'),
    (made(say='The no-mistakes run gets shorter.'), 'plain words: decided say uses no-mistakes'),
    (changed(lambda d: d.update(title='where the tokens went')), 'plain words: title uses tokens'),
    (changed(lambda d: d.update(tldr='Reviews fill the context. Compaction is slow.')), 'plain words: tldr uses Compaction, context'),
    (changed(lambda d: d['picture'].update(caption='Words on Haiku')), 'plain words: picture caption and facts uses Haiku'),
    (changed(lambda d: d['picture'].update(alt='It shows the cost of GPT.')), 'plain words: picture alt uses GPT'),
]:
    build(data, expected)
print('ok - a tool or model name in a question, a fact, an answer, the decided list or any other shown part refuses the payload')

for opener in ('Then the page changes.', 'First, the page changes.', 'Next the page changes.', 'After that the page changes.',
               'Finally the page changes.', 'Last, the page changes.'):
    build(made(say=opener), 'opens a sentence with an order word')
build(changed(lambda d: d.update(tldr='Reviews are slow. Then they get slower.')), 'opens a sentence with an order word')
build(asked(why='First it gets short, and that helps.'), 'opens a sentence with an order word')
build(made(say='Next week the first review opens short.'))
build(made(say='If a note is long, then it stays plain.'))
print('ok - no sentence opens with an order word, and a plain use of the same word is fine')

for data, expected in [
    (asked(question='Should a review open short? It is faster.'), 'must be one sentence'),
    (answer(detail='Each review opens short. The rest waits.'), 'must be one sentence'),
    (answer(label='Yes.'), 'no closing mark'),
    (answer(label='Open it on the very short overview'), 'plain words: option label is over 6 words'),
    (asked(note='word ' * 61), 'at most 60 words'),
    (asked(waiting='The short form waits on a check.', picked='short'), 'has no picked answer'),
]:
    build(data, expected)
build(asked(note='Polls GitHub from the CI worker: 2 PRs, 640 tokens on Opus, behind a rate limit.'))
run(['lint', board])
print('ok - a question is one sentence with short answers, and names and numbers pass in a footnote')

waiting = 'The tryout waits until the first fix is in.'
build(ask(lambda q: q.update(waiting=waiting), 1))
run(['lint', board])
parsed = inspect()
assert ['data-wait' in attrs for attrs in parsed.having('fieldset')] == [False, True]
assert [(attrs['name'], 'disabled' in attrs) for attrs in parsed.having('input', type='radio')] == [
    ('review-length', False), ('review-length', False), ('rollout', True), ('rollout', True)]
assert 'On hold:' in parsed.text and ' ' + waiting in parsed.text
build(sample)
print('ok - a question that waits on something else says so and cannot be picked')


def directions(data):
    second = [copy.deepcopy(data['questions'][1])]
    data['directions'] = [
        dict(key='overview', name='Overview first', story='Each review opens short. The rest is one tap away.',
             risk='A short overview can leave something out.', cost='Old reviews keep the long form.', recommended=True,
             why='The last five reviews ran long before the first choice.', questions=data.pop('questions')),
        dict(key='rewrite', name='Rewrite every review', story='Every open review is written again in the new form.',
             risk='A review you already read can change under you.', cost='The most work before you see anything.',
             questions=second)]
    second[0]['key'] = 'rewrite-pace'


def same_story(data):
    twin = dict(data['directions'][0], key='same', name='The same again')
    del twin['recommended'], twin['why']
    data['directions'][1] = twin


build(changed(directions))
parsed = inspect()
ways = parsed.having('input', type='radio', name='direction')
assert [attrs['value'] for attrs in ways] == ['overview', 'rewrite'] and ['data-rec' in attrs for attrs in ways] == [True, False]
cards = parsed.having('fieldset')
assert [attrs['data-lavish-question'] for attrs in cards] == ['direction', 'review-length', 'rollout', 'rewrite-pace']
assert [(attrs.get('data-way'), 'hidden' in attrs) for attrs in cards] == [
    (None, False), ('overview', False), ('overview', False), ('rewrite', True)]
assert [attrs['data-kind'] for attrs in cards] == ['taste'] * 4
assert 'Which direction?' in parsed.text and 'Why Overview first' in parsed.text
assert 'A review you already read can change under you.' in parsed.text and 'The most work before you see anything.' in parsed.text
assert len(parsed.having('span', **{'class': 'bd-rec'})) == 1 and 'My pick' in parsed.text
assert parsed.parts == ['bd-part bd-top', 'bd-part bd-decided', 'bd-part bd-call bd-answer', 'bd-part bd-extra', 'bd-send']
run(['lint', board])
for mutate, expected in [
    (lambda d: d['directions'][1].update(recommended=True, why='It is also good.'), 'at most one direction is recommended'),
    (lambda d: d['directions'][0].pop('why'), 'says why'),
    (lambda d: d['directions'][1].update(why='It is good.'), 'says why'),
    (lambda d: d['directions'][1].pop('name'), 'missing or unexpected fields'),
    (lambda d: d['directions'][1].pop('risk'), 'missing or unexpected fields'),
    (lambda d: d['directions'][1].update(key='overview'), 'duplicate direction key'),
    (lambda d: d['directions'][1].update(cost='It needs one PR.'), 'plain words: direction cost uses PR'),
    (lambda d: d['directions'][1].update(changes=[{'say': 'It changes.'}]), 'direction: "changes" is retired. The middle section is gone'),
    (lambda d: d['directions'][1]['questions'][0].pop('facts'), 'question rewrite-pace: write the one or two facts that decide it'),
    (lambda d: d.update(questions=[]), 'payload: give "questions", or 2 to 3 "directions" in their place'),
    (same_story, 'directions must differ in story, risk or cost'),
    (lambda d: d['decided'][0].update(key='rewrite-pace'), 'question rewrite-pace asks again what is already decided'),
    (lambda d: d['directions'].extend([d['directions'][1]] * 2), 'directions: 2 to 3 items'),
    (lambda d: d['directions'].pop(), 'directions: 2 to 3 items'),
]:
    data = changed(directions)
    mutate(data)
    build(data, expected)
build(changed(lambda d: d.update(direction_requires_explicit=['merge'])), 'direction_requires_explicit needs several directions')
data = changed(directions)
data['direction_requires_explicit'] = ['irreversible']
build(data)
assert inspect().having('fieldset')[0]['data-kind'] == 'risk' and 'Cannot be undone: waits for your pick' in inspect().text
print('ok - two or three directions render side by side with their own questions, and refuse look-alikes and equal recommendations')

build(changed(lambda d: d.update(questions=[])))
parsed = inspect()
assert 'Nothing to decide, say go.' in parsed.text and not parsed.having('fieldset')
assert len(parsed.having('div', data_lavish_question='go')) == 1 and 'Say go' in parsed.text
assert len(parsed.having('li', **{'class': 'bd-made-row'})) == 2
run(['lint', board])
print('ok - a board with no questions says so, still shows what was decided, and still sends an explicit go')

build(asked(picked='full'))
parsed = inspect()
checked = [attrs for attrs in parsed.having('input', type='radio') if 'checked' in attrs]
assert [(attrs['name'], attrs['value']) for attrs in checked] == [('review-length', 'full')]
build(asked(picked='absent'), 'picked answer must match an option')
print('ok - a pick he already made opens picked')

build(sample)
original = board.read_text()
middle = '<section class="bd-part"><h2 class="bd-h">Why this matters</h2><p>The last five reviews ran long.</p></section>'
call = '<section class="bd-part bd-call bd-answer">'
fact = '<li class="bd-fact">' + questions[1]['facts'][0] + '</li>'
decided_part = re.search(r'<section class="bd-part bd-decided">.*?</section>', original, re.S).group()
row = re.search(r'<li class="bd-made-row".*?</li>', original, re.S).group()
for content, expected in [
    (original.replace('<section id="tldr"', '<p>Read this first.</p><section id="tldr"'), 'the title section must be the first block'),
    (original.replace('<section id="tldr"', 'Read this first.<section id="tldr"'), 'the title section must be the first block'),
    (original.replace('id="tldr"', 'id="overview"'), 'the title section must be the first block'),
    (original.replace('<title>TOOL-1: ', '<title>'), 'page title must read TICKET: title'),
    (original.replace('<span class="bd-id">TOOL-1:</span>', '<span class="bd-id">TOOL-2:</span>'), 'heading must repeat the page title'),
    (original.replace('id="builder-detail"', 'id="builder-detail" open'), 'must start collapsed'),
    (original.replace(sample['tldr'], 'Review the JSON.'), 'code words above the fold'),
    (original.replace(sample['tldr'], '<code>value</code>'), 'code markup above the fold'),
    (original.replace('viewBox="0 0 640 216"', 'viewBox="0 0 900 216"'), 'draw it to fit the frame'),
    (original.replace('fill="var(--accent)"', 'fill="#d97757"'), 'is not a page colour'),
    (original.replace('</figcaption>', '</figcaption><svg viewBox="0 0 1 1"></svg>'), 'the picture sits inside the fixed frame'),
    (original.replace('<div class="bd-frame">', '<div class="bd-frame"><svg viewBox="0 0 1 1"></svg>'), 'one picture at most'),
    (original.replace('<figure class="bd-pic">', '<img src="https://example.com/a.png"><figure class="bd-pic">'), 'no images or embeds'),
    (original.replace('class="bd-frame"', 'class="bd-frame" style="height: 400px"'), 'no inline style'),
    (original.replace('.bd-frame { height: 216px;', '.bd-frame { height: 400px;'), 'keep its fixed size'),
    (original.replace('<figure class="bd-pic">', '<figure class="bd-pic"></figure><figure class="bd-pic">'), 'one picture at most'),
    (original.replace(questions[0]['question'], 'Should Codex open on a short overview?'),
     'tool or model names outside a footnote: Codex'),
    (original.replace(sample['tldr'], 'Reviews use too many tokens.'), 'tool or model names outside a footnote: tokens'),
    (original.replace('<p class="bd-foot" role="note">', '<p role="note">'), 'tool or model names outside a footnote: Opus'),
    (original.replace(sample['decided'][0]['say'], 'Then every review keeps its look.'), 'an order word opens a line: Then every review'),
    (original.replace(questions[1]['why'], 'First, one review is enough.'), 'an order word opens a line'),
    (original.replace(call, middle + call), LONG_MIDDLE),
    (original.replace(decided_part, decided_part + middle), LONG_MIDDLE),
    (original.replace('</header>', '</header><p>The last five reviews ran long, so this matters.</p>'), LONG_MIDDLE),
    (original.replace('</header>', '</header><blockquote class="bd-words"><p>make it short</p></blockquote>'), LONG_MIDDLE),
    (original.replace(call, 'The last five reviews ran long.' + call), LONG_MIDDLE),
    (original.replace(sample['tldr'], 'word ' * 31), 'the top line runs long'),
    (original.replace(call, '<section class="bd-part bd-extra"></section>' + call), 'the board is out of order'),
    (original.replace(decided_part, '').replace('<div class="bd-send">', decided_part + '<div class="bd-send">'), 'the board is out of order'),
    (original.replace(row, row * 8), 'the decided list runs long'),
    (original.replace(sample['decided'][0]['why'], 'word ' * 70), 'the decided list runs long'),
    (original.replace(fact, ''), 'a question card has no deciding fact'),
    (original.replace(fact, fact * 3), 'a question card has more than two deciding facts'),
    (original.replace(questions[1]['facts'][0], 'word ' * 19), 'a deciding fact runs over 18 words'),
    (original.replace(' data-kind="taste"', '', 1), 'a question is marked neither taste nor risk'),
    (original.replace('>' + questions[1]['question'] + '<', '>Should every review keep the same look?<'),
     'question rollout asks again what is already decided ("Every review keeps the same look.")'),
    (original.replace('data-lavish-question="decided.look"', 'data-lavish-question="decided.rollout"'),
     'question rollout asks again what is already decided'),
]:
    assert content != original, expected
    board.write_text(content)
    run(['lint', board], expected)
old_board = original.replace(call, '<section class="bd-part bd-plan"><h2 class="bd-h">If you say go</h2></section><div class="bd-part bd-answer"><section class="bd-call">').replace(
    '<section class="bd-part bd-extra">', '</div><section class="bd-part bd-extra">')
board.write_text(old_board)
run(['lint', board], LONG_MIDDLE)
build(answer(detail='Sold on eBay, read on an iPhone.'))
for phrase in ('Use --verbose.', 'Read bin/worker.sh.', 'Change the task_id.', 'Use queuePrompt.', 'Set `value`.'):
    build(asked(note=phrase), 'code words above the fold')
build(asked(note='It calls the API on the backend and reads JSON.'))
print('ok - every pre-show lint rule refuses its bad case, a long middle section among them; a footnote may name a technical thing but never holds code')

safe = copy.deepcopy(sample)
safe['builder_detail'] = '</div><script>alert("unsafe")</script>\n' + 'JSON schema task_id ' * 500
safe['title'] = 'a <b>bold<b> title'
safe['detail'][0]['lines'][0] = '<img src=x onerror=alert(1)>'
build(safe)
parsed = inspect()
assert safe['builder_detail'] in parsed.text and '<img src=x onerror=alert(1)>' in parsed.text
# The template's two scripts and the stamped live block are the only scripts that run.
assert [attrs.get('data-fm-board-live') is not None for tag, attrs in parsed.tags if tag == 'script' and attrs.get('type') != 'application/json'] == [False, False, True]
assert 'TOOL-1: a <b>bold<b> title' in ''.join(parsed.text) and 'bold' not in parsed.text
print('ok - payload text stays escaped and the closed footer stays outside the lint')


def studied(mutate):
    return changed(mutate, research)


build(research)
run(['lint', board])
parsed = inspect()
page = ' '.join(parsed.text)
assert parsed.having('main')[0]['data-board'] == 'research'
assert ''.join(parsed.text).count('LIFE-1: is the short review working') == 2
assert not parsed.having('fieldset') and not parsed.having('input') and not parsed.having('textarea')
assert not parsed.having('section', **{'class': 'bd-part bd-call bd-answer'}) and not parsed.having('div', **{'class': 'bd-send'})
order = [page.index(part) for part in (research['answer'], research['words']['quote'], 'Words before the first choice',
                                        'What we found', 'What we expect', 'A guess, not a fact', 'What we could not check',
                                        research['sure'], 'What to watch next', 'Full notes and sources')]
assert order == sorted(order)
rows = [attrs['id'] for attrs in parsed.having('li') if 'id' in attrs]
assert rows == ['found-1', 'found-2', 'found-3', 'expect-1', 'open-1', 'open-2', 'watch-1', 'watch-2']
kinds = [attrs['class'].split()[1] for attrs in parsed.having('li') if 'id' in attrs]
assert kinds == ['rb-fact'] * 3 + ['rb-guess'] + ['rb-gap'] * 2 + ['rb-date'] * 2
for fact in research['found']:
    assert fact['claim'] in parsed.text and fact['source'] in parsed.text
assert [attrs['href'] for attrs in parsed.having('a')] == ['https://example.com/reviews/nov-19']
assert 'Before' in parsed.text and 'After' in parsed.text and parsed.text.count('Source') == 3
assert research['watch'][0]['when'] in parsed.text and research['unverified'][0]['why'] in parsed.text
assert len(parsed.having('svg', **{'class': 'bd-art'})) == 1
assert [1 for attrs in parsed.having('details') if 'open' not in attrs and attrs['id'] == 'builder-detail'] == [1]
assert research['builder_detail'] in parsed.text
print('ok - a research brief renders the answer, his question, the picture, then each claim as its own row with its source, and no questions')

for key in ('answer', 'words', 'found', 'sure', 'unverified', 'builder_detail'):
    build(studied(lambda d: d.pop(key)), 'missing or unexpected fields')
for key in ('picture', 'expect', 'watch'):
    build(studied(lambda d: d.pop(key)))
    assert ('What we expect' in ' '.join(inspect().text)) == (key != 'expect')
    run(['lint', board])
for mutate, expected in [
    (lambda d: d.update(tldr='A plan board field.'), 'missing or unexpected fields'),
    (lambda d: d.update(answer='Yes, per the JSON.'), 'plain words: answer uses JSON'),
    (lambda d: d.update(answer='Yes. It is working.'), 'must be one sentence'),
    (lambda d: d.update(found=[]), 'found: 1 to 14'),
    (lambda d: d.update(found=d['found'] * 5), 'found: 1 to 14'),
    (lambda d: d['found'][0].pop('source'), 'missing or unexpected fields'),
    (lambda d: d['found'][0].update(sure='Low'), 'missing or unexpected fields'),
    (lambda d: d['found'][0].update(claim='It ran long. It was slow.'), 'must be one sentence'),
    (lambda d: d['found'][1].update(link='the review record'), 'a web address is required'),
    (lambda d: d['found'][1].update(detail='word ' * 61 + '.'), 'plain words: found detail'),
    (lambda d: d['expect'][0].pop('sure'), 'missing or unexpected fields'),
    (lambda d: d['expect'][0].update(claim='The merge lands soon.'), 'plain words: expect claim uses merge'),
    (lambda d: d.update(expect=d['expect'] * 7), 'expect: 0 to 6'),
    (lambda d: d.update(sure='  '), 'nonblank text'),
    (lambda d: d.update(unverified=[]), 'unverified: 1 to 8'),
    (lambda d: d['unverified'][0].update(gap='How it reads in the notes/page file.'), 'names a file'),
    (lambda d: d['watch'][0].pop('when'), 'missing or unexpected fields'),
    (lambda d: d['watch'][0].update(means='It helps. It is a pattern.'), 'must be one sentence'),
    (lambda d: d.update(ticket='life-1'), 'an id such as TOOL-112'),
    (lambda d: d['picture'].update(bars=[]), 'no longer draws bars'),
    (lambda d: d.update(detail=[]), 'detail: 1 to 12 sections'),
]:
    build(studied(mutate), expected)
build(studied(lambda d: d['found'][0].update(claim='It sold on eBay and was read on an iPhone.')))
build(studied(lambda d: d.update(detail=[{'title': 'Method', 'lines': ['Counted from the JSON by hand.']}])))
assert 'Counted from the JSON by hand.' in inspect().folded
run(['lint', board])
print('ok - a research brief refuses missing parts, jargon and long claims, and its optional parts may be left out')

keep = {'key': 'keep-form', 'question': 'Keep the short form?', 'recommended': 'keep', 'taste': True,
        'facts': ['The one review in the short form was answered in under a minute.'], 'options': [
            {'value': 'keep', 'label': 'Keep it', 'detail': 'Use it on every review.'},
            {'value': 'back', 'label': 'Go back', 'detail': 'Return to the long form.'}]}
build(studied(lambda d: d.update(questions=[keep])))
run(['lint', board])
parsed = inspect()
page = ' '.join(parsed.text)
assert parsed.having('main')[0]['data-board'] == 'research-pick'
assert [attrs['data-lavish-question'] for attrs in parsed.having('fieldset')] == ['keep-form']
radios = parsed.having('input', type='radio')
assert [(attrs['name'], attrs['value'], 'data-rec' in attrs, 'checked' in attrs) for attrs in radios] == [
    ('keep-form', 'keep', True, False), ('keep-form', 'back', False, False)]
assert len(parsed.having('button', **{'class': 'bd-send-btn'})) == 1
assert 'Your call' in parsed.text and '0 of 1 picked' in parsed.text
assert 'Keep it:' in parsed.text and 'Go back:' in parsed.text and ' Keep it.' in parsed.text
assert parsed.cards == [['kind', 'question', 'fact', 'option', 'option', 'mine']] and keep['facts'][0] in parsed.text
order = [page.index(part) for part in (research['answer'], 'Words before the first choice', 'Your call', keep['question'],
                                        'What we found', 'What we could not check', 'Full notes and sources')]
assert order == sorted(order)
assert parsed.parts[:3] == ['bd-part bd-top rb-top', 'bd-part bd-call bd-answer', 'bd-part rb-found'] and parsed.parts[-1] == 'bd-send'
asking = board.read_text()
board.write_text(asking.replace('Use it on every review.', 'Use it on every Codex review.'))
run(['lint', board], 'tool or model names outside a footnote: Codex')
found = re.search(r'<section class="bd-part rb-found">.*?</section>', asking, re.S).group()
board.write_text(asking.replace(found, '').replace(call, found + call))
run(['lint', board], LONG_MIDDLE)
build(studied(lambda d: d.update(questions=[dict(keep, question='Keep the form Codex wrote?')])), 'plain words: question uses Codex')
build(studied(lambda d: d.update(questions=[{key: value for key, value in keep.items() if key != 'facts'}])),
      'question keep-form: write the one or two facts that decide it')
build(studied(lambda d: d.update(questions=[{key: value for key, value in keep.items() if key != 'taste'}])), 'list it under "decided"')
build(studied(lambda d: d.update(questions=[dict(keep, why='It reads faster.', note='Opus wrote 4 of the 5 reviews.')])))
build(studied(lambda d: (d['found'][0].update(claim='Claude wrote four of the five reviews.'), d.update(questions=[keep]))))
run(['lint', board])
build(studied(lambda d: d.update(questions=[dict(keep, picked='back')])))
assert [attrs['value'] for attrs in inspect().having('input', type='radio') if 'checked' in attrs] == ['back']
build(studied(lambda d: d.update(questions=[keep, keep])), 'duplicate question key')
build(studied(lambda d: d.update(questions=[dict(keep, key='k%d' % n) for n in range(13)])), 'questions: 0 to 12')
build(studied(lambda d: d.update(questions=[dict(keep, key='go')])), 'question key go is reserved')
build(studied(lambda d: d.update(questions=[dict(keep, options=[dict(keep['options'][0], say='it keeps the short form.', does='Keep')]
                                                  + keep['options'][1:])])), 'missing or unexpected fields')
print('ok - a research brief that asks puts the question and its facts straight after the answer, before the findings, and sends it like a decision board')

# Round policy is exercised through built artifacts and captured adapter results.
state = scratch / 'round-state'
state.mkdir()
adapter = root / 'bin/fm-procevent-lavish.sh'
counter = root / 'bin/fm-board.py'

def record(source):
    return json.loads((state / 'board-answers' / (source + '.json')).read_text())

def feedback(number, choices=(), message=False, lifecycle='feedback'):
    path = scratch / ('round-' + str(number) + '.result')
    items = [('choice', json.dumps({'schema': 'fm-bearings-answer.v1', 'question': key,
                                   'selection': value, 'note': note})) for key, value, note in choices]
    rows = [('choice', 'Context data: ' + data) for _, data in items]
    if message:
        rows.append(('message', 'Please show the short form.'))
    path.write_text('session:\n  status: ' + lifecycle + '\nprompts[' + str(len(rows)) + ']{tag,prompt}:\n' +
                    ''.join('  ' + ','.join(json.dumps(v) for v in row) + '\n' for row in rows))
    return path

def apply(source, path, expected='open'):
    result = subprocess.run(['python3', str(counter), 'answer-round', str(state), str(board), str(path), source, 'author'],
                            capture_output=True, text=True)
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == expected, result.stdout

build(sample)
one = feedback(1, [('review-length', 'short', '')])
apply('ordinary', one)
apply('ordinary', one)
assert len(record('ordinary')['rounds']) == 1
assert 'rollout' not in record('ordinary')['answers']
two = feedback(2, message=True)
apply('ordinary', two, 'finished')
saved = record('ordinary')
assert len(saved['rounds']) == 2 and saved['finished']
assert saved['answers']['review-length']['origin'] == 'answer'
assert saved['answers']['rollout']['selection'] == sample['questions'][1]['recommended']
assert saved['answers']['rollout']['origin'] == 'recommended'
assert 'You did not pick this one, so we went with my pick:' in board.read_text()
status = (state / 'author.status').read_text()
apply('ordinary', two, 'finished')
assert (state / 'author.status').read_text() == status
assert record('ordinary') == saved
run(['lint', board])
print('ok - two captured submissions settle open picks, preserve explicit answers and replay without recounting or duplicate status')

def refresh(source):
    result = subprocess.run(['python3', str(counter), 'refresh-round', str(state), source, str(board), 'author'],
                            capture_output=True, text=True)
    assert result.returncode == 0, result.stderr

extra = copy.deepcopy(sample)
question = copy.deepcopy(extra['questions'][1])
question['key'] = 'another-pick'
extra['questions'].append(question)
build(extra)
refresh('ordinary')
assert len(record('ordinary')['rounds']) == 2
assert record('ordinary')['answers']['another-pick']['origin'] == 'recommended'
extra['questions'][1]['requires_explicit'] = ['merge']
build(extra)
refresh('ordinary')
assert not record('ordinary')['finished'] and 'rollout' not in record('ordinary')['answers']
assert len(record('ordinary')['rounds']) == 2
print('ok - rebuilds settle new ordinary picks without a third round and never retain automatic approval for a newly protected pick')
build(ask(lambda q: q.update(waiting='The tryout waits until the first fix is in.'), 1))
apply('on-hold', feedback('hold', [('review-length', 'short', ''), ('rollout', 'all', '')]), 'finished')
assert list(record('on-hold')['answers']) == ['review-length']
apply('on-hold', feedback('hold-again', message=True), 'finished')
assert list(record('on-hold')['answers']) == ['review-length']
print('ok - a question that waits on something else is never settled by a round and never holds the board open')
build(sample)

bad_capture = scratch / 'malformed.result'
bad_capture.write_text('session:\n  status: feedback\nprompts[2]{tag,prompt}:\n  message,Only one row\n')
bad = subprocess.run(['python3', str(counter), 'answer-round', str(state), str(board), str(bad_capture), 'malformed', 'author'],
                     capture_output=True, text=True)
assert bad.returncode != 0 and not (state / 'board-answers/malformed.json').exists()
print('ok - malformed captures cannot count as an answer round')

apply('empty', feedback('empty'), '')
apply('ended', feedback('ended', message=True, lifecycle='ended'), '')
assert not (state / 'board-answers/empty.json').exists()
assert not (state / 'board-answers/ended.json').exists()
both = [(q['key'], q['options'][-1]['value'], '') for q in sample['questions']]
apply('all-at-once', feedback('batch', both), 'finished')
assert len(record('all-at-once')['rounds']) == 1
print('ok - a batch is one round, empty and terminal captures are not rounds, and all explicit picks finish immediately')

apply('marked-wrong', feedback('wrong', [('decided.look', 'wrong', 'It should match the page.')]))
assert record('marked-wrong')['answers'] == {} and len(record('marked-wrong')['rounds']) == 1
apply('marked-wrong', feedback('wrong-picks', both), 'finished')
assert sorted(record('marked-wrong')['answers']) == ['review-length', 'rollout']
print('ok - a decided line he marks wrong is a round of feedback, never an answer to a question')

combined = scratch / 'combined.result'
rows = []
for submission, selection in [('first-send', 'short'), ('second-send', 'full')]:
    data = dict(schema='fm-bearings-answer.v1', question='review-length', selection=selection, note='', submission=submission)
    rows.append('  "choice",' + json.dumps('Context data: ' + json.dumps(data)))
combined.write_text('session:\n  status: feedback\nprompts[2]{tag,prompt}:\n' + '\n'.join(rows) + '\n')
apply('combined', combined, 'finished')
assert len(record('combined')['rounds']) == 2
assert record('combined')['answers']['review-length']['selection'] == 'full'
assert record('combined')['answers']['rollout']['origin'] == 'recommended'
duplicate = scratch / 'duplicate.result'
duplicate.write_text(combined.read_text())
apply('combined', duplicate, 'finished')
assert len(record('combined')['rounds']) == 2
print('ok - separate sends combined in one capture count separately, while duplicate deliveries do not')

for flag in ('destructive', 'irreversible', 'security-sensitive', 'merge'):
    build(ask(lambda q: q.update(requires_explicit=[flag]), 1))
    apply(flag, one)
    apply(flag, two)
    assert 'rollout' not in record(flag)['answers'] and not record(flag)['finished']
    apply(flag, feedback(flag + '-note', [('rollout', '', 'Please check this.')]))
    explicit = sample['questions'][1]['options'][-1]['value']
    apply(flag, feedback(flag + '-answer', [('rollout', explicit, '')]), 'finished')
    assert record(flag)['answers']['rollout']['origin'] == 'answer'
build(asked(requires_explicit=['typo']), 'requires_explicit')
print('ok - every protected category stays open past the limit until an explicit option arrives')

board.unlink()
os.environ['FM_BOARD_ANSWER_ROUNDS'] = '3'
build(sample)
apply('custom', one)
apply('custom', two)
apply('custom', feedback(3, message=True), 'finished')
os.environ['FM_BOARD_ANSWER_ROUNDS'] = '2'
build(sample)
assert '"limit": 3' in board.read_text()  # Frozen on rebuild.
board.unlink()
os.environ['FM_BOARD_ANSWER_ROUNDS'] = '0'
build(sample, 'positive integer')
del os.environ['FM_BOARD_ANSWER_ROUNDS']
print('ok - a configured positive limit is frozen per board')

build(changed(directions))
apply('directions', one)
apply('directions', two, 'finished')
assert record('directions')['answers']['direction']['selection'] == 'overview'
assert record('directions')['answers']['overview:review-length']['origin'] == 'answer'
assert 'overview:rollout' in record('directions')['answers']
assert not any(key.startswith('rewrite:') for key in record('directions')['answers'])
data = changed(directions)
data['direction_requires_explicit'] = ['merge']
build(data)
apply('protected-direction', one)
apply('protected-direction', two)
apply('protected-direction', feedback('direction', [('direction', 'rewrite', '')]), 'finished')
assert record('protected-direction')['group'] == 'rewrite'
data = changed(directions)
data['directions'][0].pop('recommended')
data['directions'][0].pop('why')
build(data, 'requires a recommended option')
print('ok - direction settlement chooses only the selected plan, and protected directions wait')

build(studied(lambda d: d.update(questions=[keep])))
apply('research', one)
apply('research', two, 'finished')
assert record('research')['answers']['keep-form']['selection'] == 'keep'
board.write_text('<html><body>Existing live board</body></html>')
apply('legacy', two, '')
assert not (state / 'board-answers/legacy.json').exists()
print('ok - research decisions share the policy and existing unmarked boards are untouched')
build(sample)
data = copy.deepcopy(sample)
data['ticket'] = 'TOOL-2'
build(data)
apply('ordinary', one)
assert len(record('ordinary')['rounds']) == 1 and 'rollout' not in record('ordinary')['answers']
print('ok - a new ticket at a reused path starts its own board rounds')
build(sample)
PY
if command -v node >/dev/null 2>&1; then
  node "$ROOT/tests/fm-plan-board-submit.test.js" "$TMP_ROOT/board.html" "$ROOT/bin/fm-procevent-lavish.sh"
else
  printf '%s\n' 'skip - generated board submission requires node'
fi
