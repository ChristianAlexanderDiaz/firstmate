#!/usr/bin/env bash
# Public-interface board validation, rendered structure, and pre-show lint, for both formats:
# the decision board and the research brief, and the hand-drawn picture either may carry.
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
        self.title = ''
        self.heading = ''
        self.links = []
        self.linked = ''
        self.opening = None
        self.stack = []
        self.unshown = []
        self.labelled = []

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        self.tags.append((tag, attrs))
        if tag == 'a' and any(name == 'h1' for name, _ in self.stack):
            self.links.append(attrs)
        if tag not in self.voids:
            self.stack.append((tag, attrs))

    def handle_endtag(self, tag):
        if tag not in self.voids:
            self.stack.pop()

    def handle_data(self, text):
        self.text.append(text)
        names = [tag for tag, _ in self.stack]
        if 'title' in names and 'body' not in names:
            self.title += text
        if 'h1' in names:
            self.heading += text
            if 'a' in names:
                self.linked += text
        if self.opening is None and 'body' in names and text.strip() and not {'script', 'style'} & set(names):
            self.opening = text  # the first words the page shows
        if any('hidden' in attrs for _, attrs in self.stack):
            self.unshown.append(text)
        if any(tag == 'label' for tag, _ in self.stack):
            self.labelled.append(text)

    def having(self, tag, **wanted):
        return [attrs for name, attrs in self.tags
                if name == tag and all(attrs.get(key.replace('_', '-')) == value for key, value in wanted.items())]


def inspect():
    parsed = Inspect()
    parsed.feed(board.read_text())
    return parsed


def ticketed(base, ticket, title, link=None):
    """The base payload for another ticket: its id, its ticket line and the web address of that ticket."""
    return changed(lambda d: d.update(ticket=ticket, title=title,
                                      ticket_link=link or 'https://linear.app/example/issue/' + ticket), base)


def linked_to(link):
    """Point the payload's ticket link somewhere else, or leave it out when link is None."""
    return lambda d: d.pop('ticket_link') if link is None else d.update(ticket_link=link)


for base in (sample, research):
    for ticket in ('BOWL-398', 'LC-12', 'TOOL-91', 'LIFE-58'):
        title = ticket + ' · deploy safety'
        link = 'https://linear.app/example/issue/' + ticket + '/deploy-safety'
        build(ticketed(base, ticket, title, link))
        parsed = inspect()
        assert parsed.title == title, parsed.title
        assert parsed.heading == title, parsed.heading
        # The whole ticket line is one link to the ticket, and the page opens on it.
        assert [attrs['href'] for attrs in parsed.links] == [link], parsed.links
        assert parsed.links[0].get('target') == '_blank' and parsed.links[0].get('rel') == 'noopener'
        assert parsed.linked == title, parsed.linked
        assert parsed.opening == ticket, parsed.opening
        run(['lint', board])
    previous = board.read_text()
    with_ticket = ticketed(base, 'BOWL-398', 'BOWL-398 · deploy safety')
    for mutate, expected in [
        (lambda d: d.pop('ticket'), 'ticket: an id such as TOOL-112 is required'),
        (lambda d: d.update(ticket=''), 'ticket: an id such as TOOL-112 is required'),
        (lambda d: d.update(ticket=None), 'ticket: an id such as TOOL-112 is required'),
        (lambda d: d.update(ticket='OTHER-398'), 'ticket: an id such as TOOL-112 is required'),
    ] + [(linked_to(link), 'ticket_link: the web address of BOWL-398 is required') for link in (
        None, '', ['https://linear.app/example/issue/BOWL-398'], 'linear.app/example/issue/BOWL-398',
        'http://linear.app/example/issue/BOWL-398', 'https:///issue/BOWL-398',
        'https://linear.app/example/issue/BOWL-399', 'https://linear.app/example/issue/BOWL-3980',
        'https://linear.app/example/issue/BOWL-398x', 'https://linear.app/example/issue/bowl-398',
        'https://linear.app/example/issue?id=BOWL-398', 'https://linear.app/example/issue#BOWL-398',
        'https://linear.app/example/issue/BOWL-398 x', 'https://linear.app/example/issue/BOWL-398"onclick="x',
        'https://linear.app/example/issue/BOWL-398<b>', 'https://[linear.app/example/issue/BOWL-398')]:
        build(changed(mutate, with_ticket), expected)
        assert board.read_text() == previous
    for title in ('deploy safety', 'Plan review', 'review BOWL-398', 'BOWL-', 'BOWL-x',
                  'BOWL-398suffix', 'BOWL-3980suffix', 'BOWL-1234567 · deploy safety',
                  'bowl-398 · deploy safety', ' BOWL-398 · deploy safety',
                  'OTHER-398 · deploy safety', 'TOO-398 · deploy safety'):
        build(ticketed(base, 'BOWL-398', title), 'title: must start with a TOOL-, BOWL-, LC-, or LIFE- ticket id')
        assert board.read_text() == previous
    for title, count in (('BOWL-398', 0), ('BOWL-398 ·', 0), ('BOWL-398: ', 0),
                         ('BOWL-398 · ' + ' '.join(['safe'] * 9), 9)):
        build(ticketed(base, 'BOWL-398', title),
              'title: must name its ticket in a few words after the id, 1 to 8; it has %d' % count)
        assert board.read_text() == previous
    build(ticketed(base, 'BOWL-398', 'BOWL-399 · deploy safety'), 'title: ticket id must match ticket')
    assert board.read_text() == previous
    build(ticketed(base, 'BOWL-398', 'BOWL-398 · ' + ' '.join(['safe'] * 8)))
    build(ticketed(base, 'BOWL-398', 'BOWL-398: safe'))
print('ok - both formats open on the ticket line, the id and a few words linked to the ticket, and refuse a missing, '
      'invalid or mismatched ticket or link without replacing the board')

build(sample)
original = board.read_text()
run(['lint', board])
parsed = inspect()
plan = sample['plans'][0]
assert ''.join(parsed.text).count('TOOL-1: make the next choice easier') == 2  # the page title and the heading
assert sample['tldr'] in parsed.text and plan['seen'] in ' '.join(parsed.text)
assert len(parsed.having('input', type='radio')) == 4
assert not any('checked' in attrs for tag, attrs in parsed.tags if tag == 'input')
assert len([1 for attrs in parsed.having('input', type='radio') if 'data-rec' in attrs]) == 2
assert len(parsed.having('p', **{'class': 'bd-mine'})) == 2 and parsed.text.count('My pick:') == 2
assert [attrs['data-lavish-question'] for attrs in parsed.having('fieldset')] == ['review-length', 'rollout']
assert len(parsed.having('div', data_lavish_question='defaults')) == 1
boxes = parsed.having('textarea', **{'class': 'bd-write-box'})
assert len(boxes) == 3 and all('hidden' in attrs for attrs in boxes)
assert [1 for attrs in parsed.having('details') if 'open' not in attrs and attrs['id'] == 'builder-detail'] == [1]
print('ok - valid payload renders the ticket, questions, recommendations, free text and collapsed detail')

words = ' '.join(parsed.text)
assert 'When it is done,' in words
assert not any(lead in words for lead in ('First,', 'Then,', 'Next,', 'After that,', 'Last,'))
assert len(parsed.having('ul', **{'class': 'bd-steps'})) == 1 and not parsed.having('ol')
recommended, other = plan['questions'][0]['options']
# A question's line in the list says what its recommended answer says, so those words show twice and the other answer's once.
assert parsed.text.count(recommended['detail']) == 2 and parsed.text.count(other['detail']) == 1
assert plan['changes'][1]['say'] in parsed.text and plan['changes'][1]['say'] not in parsed.unshown
print('ok - if you say go is a plain list of what changes, in no order and with no order words')

assert parsed.text.count('Yes:') == 2 and parsed.text.count('No:') == 2
assert ' Yes. ' + plan['questions'][0]['why'] in parsed.text
notes = parsed.having('p', **{'class': 'bd-foot'})
assert len(notes) == 2 and all(attrs.get('role') == 'note' for attrs in notes)
for note in (plan['changes'][1]['note'], plan['questions'][0]['note']):
    assert note in parsed.text and note not in parsed.unshown
for key in ('why', 'note'):
    build(changed(lambda d: d['plans'][0]['questions'][1].update({key: plan['questions'][0][key]})))
build(changed(lambda d: d['plans'][0]['questions'][0].pop('note')))
build(changed(lambda d: d['plans'][0]['changes'][1].pop('note')))
assert not inspect().having('p', **{'class': 'bd-foot'})[1:]
build(sample)
original = board.read_text()  # each build stamps a new live revision
print('ok - each question reads Yes, No and My pick, with its names and numbers in a footnote under it')

assert parsed.having('html')[0].get('data-lavish-annotate') == 'on'
for option in plan['questions'][0]['options']:
    assert option['label'] + ':' in parsed.text and option['label'] + ':' not in parsed.labelled
    assert option['detail'] not in parsed.labelled
print('ok - option words sit outside the pick control so a note can land on them')

for key in ('schema', 'title', 'tldr', 'plans', 'builder_detail'):
    build(changed(lambda d: d.pop(key)), 'missing or unexpected fields')
build(changed(lambda d: d.pop('ticket')), 'ticket: an id such as TOOL-112 is required')
build(changed(lambda d: d.pop('ticket_link')), 'ticket_link: the web address of TOOL-1 is required')
for key in plan:
    build(changed(lambda d: d['plans'][0].pop(key)), 'missing or unexpected fields')
for key in ('key', 'question', 'options', 'recommended', 'why'):
    build(changed(lambda d: d['plans'][0]['questions'][0].pop(key)), 'missing or unexpected fields')
for key in plan['questions'][0]['options'][0]:
    build(changed(lambda d: d['plans'][0]['questions'][0]['options'][0].pop(key)), 'missing or unexpected fields')
build(changed(lambda d: d['plans'][0]['changes'][1].pop('say')), 'missing or unexpected fields')
build(changed(lambda d: d['plans'][0]['changes'][1].update(does='Render it')), 'missing or unexpected fields')
build(changed(lambda d: d['plans'][0]['questions'][0]['options'][0].update(say='It opens short.')), 'missing or unexpected fields')
build(changed(lambda d: d.update(extra='x')), 'missing or unexpected fields')
build(changed(lambda d: d['plans'][0].update(name='A direction')), 'missing or unexpected fields')
assert board.read_text() == original
print('ok - missing and unexpected fields refuse without replacing the existing board')

for key in ('words', 'picture', 'defaults'):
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
build(changed(lambda d: d.update(defaults=[d['defaults'][0]] * 9)), 'defaults: at most 8')
build(sample)
parsed = inspect()
frames, arts = parsed.having('div', **{'class': 'bd-frame'}), parsed.having('svg', **{'class': 'bd-art'})
assert len(frames) == 1 and 'style' not in frames[0] and 'data-shot' not in frames[0] and len(arts) == 1
assert arts[0]['viewbox'] == '0 0 640 216' and arts[0]['aria-label'] == sample['picture']['alt']
assert 'Today' in parsed.text and '640 words' in parsed.text and len(parsed.having('g', id='pic-today')) == 1
assert 'Before and after' not in board.read_text()
print('ok - his words, the picture and the defaults are optional and still checked; the picture is one hand-drawn svg in the fixed frame')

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
    ('schema', 'fm-plan-board.v2', 'fm-plan-board.v2 is retired'),
    ('ticket', 'tool-1', 'an id such as TOOL-112'),
    ('title', '  ', 'nonblank text'),
    ('plans', [], 'plans: 1 to 3'),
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
    build(changed(lambda d: mutate(d['plans'][0]['questions'][0])), expected)
build(changed(lambda d: d['plans'][0]['questions'].append(d['plans'][0]['questions'][0])), 'duplicate question')
build(changed(lambda d: d['plans'][0]['changes'][0].update(question='absent')), 'unknown question')
build(changed(lambda d: d['plans'][0]['changes'].pop(0)), 'exactly one change')
build(changed(lambda d: d['plans'][0]['changes'].append({'question': 'rollout'})), 'exactly one change')
build(changed(lambda d: d['plans'][0].update(changes=d['plans'][0]['changes'] + [d['plans'][0]['changes'][1]] * 10)), 'changes: 1 to 12')
build(changed(lambda d: d['plans'][0].update(risk=[])), 'risk: 1 to 3')
payload.write_text('{')
run(['build', payload, board], 'fm-plan-board:')
print('ok - malformed and inconsistent payloads refuse')


def change(text):
    return changed(lambda d: d['plans'][0]['changes'][1].update(say=text))


def asked(**more):
    return changed(lambda d: d['plans'][0]['questions'][0].update(more))


def answer(**more):
    return changed(lambda d: d['plans'][0]['questions'][0]['options'][0].update(more))


def part(key, text):
    return changed(lambda d: d['plans'][0][key].__setitem__(-1, text))


for data, expected in [
    (changed(lambda d: d.update(tldr='Reviews are slow. Say go and they get shorter.')), 'the ticket at a glance'),
    (changed(lambda d: d.update(tldr='word ' * 61 + '.')), 'plain words: tldr'),
    (change('It opens a PR for the page.'), 'plain words: change say uses PR'),
    (change('It changes the page. It also checks it.'), 'must be one sentence'),
    (change('It ' + 'really ' * 24 + 'changes the page.'), 'over 24 words'),
    (change('It changes the notes/page file.'), 'names a file'),
    (changed(lambda d: d['plans'][0].update(seen='you will see the JSON.')), 'plain words: seen uses JSON'),
    (part('risk', 'The merge can fail.'), 'plain words: risk uses merge'),
    (answer(detail='The schema changes.'), 'plain words: option detail uses schema'),
]:
    build(data, expected)
print('ok - every part of a decision board is held to plain words and short sentences')

for data, expected in [
    (asked(question='Should Codex helpers stop polling GitHub?'), 'plain words: question uses Codex, GitHub, polling'),
    (asked(why='It saves tokens on Opus.'), 'plain words: question why uses Opus, tokens'),
    (asked(waiting='The pipeline fix waits on a check.'), 'plain words: question waiting uses pipeline'),
    (answer(detail='The worker stops at the rate limit.'), 'plain words: option detail uses rate limit, worker'),
    (answer(label='Use Sonnet'), 'plain words: option label uses Sonnet'),
    (change('The no-mistakes run gets shorter.'), 'plain words: change say uses no-mistakes'),
    (changed(lambda d: d.update(title='TOOL-1: where the tokens went')), 'plain words: title uses tokens'),
    (changed(lambda d: d.update(tldr='Reviews fill the context. Compaction is slow.')), 'plain words: tldr uses Compaction, context'),
    (changed(lambda d: d['plans'][0].update(seen='you will see fewer ETag misses.')), 'plain words: seen uses ETag'),
    (changed(lambda d: d['plans'][0].update(proof='The run on Fable.')), 'plain words: proof uses Fable'),
    (part('risk', 'One change per review, checked on Claude.'), 'plain words: risk uses Claude'),
    (part('undo', 'The pipeline can be turned off.'), 'plain words: undo uses pipeline'),
    (part('done', 'Polling stops'), 'plain words: done uses Polling'),
    (part('touches', 'The worker page'), 'plain words: touches uses worker'),
    (part('wont', 'Change a token'), 'plain words: wont uses token'),
    (changed(lambda d: d['defaults'][0].update(value='The same on GitHub')), 'plain words: default value uses GitHub'),
    (changed(lambda d: d['picture'].update(caption='Words on Haiku')), 'plain words: picture caption and facts uses Haiku'),
    (changed(lambda d: d['picture'].update(alt='It shows the cost of GPT.')), 'plain words: picture alt uses GPT'),
]:
    build(data, expected)
print('ok - a tool or model name in a question, an answer, the list or any other shown part refuses the payload')

for opener in ('Then the page changes.', 'First, the page changes.', 'Next the page changes.', 'After that the page changes.',
               'Finally the page changes.', 'Last, the page changes.'):
    build(change(opener), 'opens a sentence with an order word')
build(changed(lambda d: d.update(tldr='Reviews are slow. Then they get slower.')), 'opens a sentence with an order word')
build(asked(why='First it gets short, and that helps.'), 'opens a sentence with an order word')
build(change('Next week the first review opens short.'))
build(change('If a review is long, then it opens short.'))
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
build(changed(lambda d: d['words'].update(quote='audit my tokens on Codex, then tell me')))
run(['lint', board])
print('ok - a question is one sentence with short answers, and names and numbers pass in a footnote and in his own words')

waiting = 'The tryout waits until the first fix is in.'
build(changed(lambda d: d['plans'][0]['questions'][1].update(waiting=waiting)))
run(['lint', board])
parsed = inspect()
assert ['data-wait' in attrs for attrs in parsed.having('fieldset')] == [False, True]
assert [(attrs['name'], 'disabled' in attrs) for attrs in parsed.having('input', type='radio')] == [
    ('review-length', False), ('review-length', False), ('rollout', True), ('rollout', True)]
assert 'On hold:' in parsed.text and parsed.text.count(' ' + waiting) + parsed.text.count(waiting) == 2
assert plan['questions'][1]['options'][0]['detail'] in parsed.text and parsed.text.count(plan['questions'][1]['options'][0]['detail']) == 1
build(sample)
print('ok - a question that waits on something else says so, cannot be picked, and its line says what waits')


def directions(data):
    first = data['plans'][0]
    second = copy.deepcopy(first)
    first.update(key='overview', name='Overview first', story='Each review opens short. The rest is one tap away.',
                 cost='Old reviews keep the long form.', recommended=True,
                 why='The last five reviews ran to 640 words before the first choice.')
    second.update(key='rewrite', name='Rewrite every review', story='Every open review is written again in the new form.',
                  cost='The most work before you see anything.')
    second['changes'] = [{'say': 'Every open review is written again.'}]
    second['questions'] = []
    second['risk'] = ['A review you already read can change under you.']
    data['plans'].append(second)


def same_shape(data):
    twin = copy.deepcopy(data['plans'][0])
    twin.update(key='same', name='The same again')
    del twin['recommended'], twin['why']
    data['plans'][1] = twin


build(changed(directions))
parsed = inspect()
ways = parsed.having('input', type='radio', name='direction')
assert [attrs['value'] for attrs in ways] == ['overview', 'rewrite'] and ['data-rec' in attrs for attrs in ways] == [True, False]
assert [attrs['data-lavish-question'] for attrs in parsed.having('fieldset')] == ['direction', 'review-length', 'rollout']
plans = parsed.having('section', **{'class': 'bd-part bd-plan'})
assert [(attrs['data-way'], 'hidden' in attrs) for attrs in plans] == [('overview', False), ('rewrite', True)]
assert 'Every open review is written again.' in parsed.unshown
assert 'Which direction?' in parsed.text and 'Why Overview first' in parsed.text
assert len(parsed.having('span', **{'class': 'bd-rec'})) == 1 and 'My pick' in parsed.text
run(['lint', board])
for mutate, expected in [
    (lambda d: d['plans'][1].update(recommended=True, why='It is also good.'), 'at most one direction is recommended'),
    (lambda d: d['plans'][0].pop('why'), 'says why'),
    (lambda d: d['plans'][1].update(why='It is good.'), 'says why'),
    (lambda d: d['plans'][1].pop('name'), 'missing or unexpected fields'),
    (lambda d: d['plans'][1].update(key='overview'), 'duplicate plan key'),
    (lambda d: d['plans'][1].update(cost='It needs one PR.'), 'plain words: plan cost uses PR'),
    (same_shape, 'differ in shape'),
    (lambda d: d['plans'].extend([d['plans'][1]] * 2), 'plans: 1 to 3'),
]:
    data = changed(directions)
    mutate(data)
    build(data, expected)
print('ok - two or three directions render side by side, swap whole plans, and refuse look-alikes and equal recommendations')

empty = changed(lambda d: d['plans'][0].update(questions=[], changes=[d['plans'][0]['changes'][1]]))
build(empty)
parsed = inspect()
assert 'Nothing to decide, say go.' in parsed.text and not parsed.having('fieldset')
assert len(parsed.having('div', data_lavish_question='go')) == 1
print('ok - a board with no questions says so and still sends an explicit go')

build(changed(lambda d: d['plans'][0]['questions'][0].update(picked='full')))
parsed = inspect()
checked = [attrs for attrs in parsed.having('input', type='radio') if 'checked' in attrs]
assert [(attrs['name'], attrs['value']) for attrs in checked] == [('review-length', 'full')]
assert parsed.text.count(plan['questions'][0]['options'][1]['detail']) == 2
assert parsed.text.count(plan['questions'][0]['options'][0]['detail']) == 1
build(changed(lambda d: d['plans'][0]['questions'][0].update(picked='absent')), 'picked answer must match an option')
print('ok - a pick he already made opens picked and tells its line that way')

build(sample)
for content, expected in [
    (original.replace('<section id="tldr"', '<p>Read this first.</p><section id="tldr"'), 'the title section must be the first block'),
    (original.replace('<section id="tldr"', 'Read this first.<section id="tldr"'), 'the title section must be the first block'),
    (original.replace('id="tldr"', 'id="overview"'), 'the title section must be the first block'),
    (original.replace('<title>TOOL-1: ', '<title>'), 'page title must start with a TOOL-, BOWL-, LC-, or LIFE- ticket id'),
    (original.replace('<title>TOOL-1:', '<title>OTHER-1:'), 'page title must start with a TOOL-, BOWL-, LC-, or LIFE- ticket id'),
    (original.replace('<span class="bd-id">TOOL-1</span>', '<span class="bd-id">TOOL-2</span>'), 'heading must repeat the page title'),
    (re.sub(r'<title>TOOL-1: [^<]*', '<title>TOOL-1: ', original),
     'page title must name its ticket in a few words after the id, 1 to 8; it has 0'),
    (re.sub(r'<title>TOOL-1: [^<]*', '<title>TOOL-1: ' + 'safe ' * 9, original),
     'page title must name its ticket in a few words after the id, 1 to 8; it has 9'),
    (re.sub(r'<a class="bd-ticket"[^>]*>', '', original).replace('</a></h1>', '</h1>'),
     'the board must open on its ticket line'),
    (original.replace('</span>: make the next choice easier</a></h1>', '</span></a>: make the next choice easier</h1>'),
     'the board must open on its ticket line'),
    (original.replace('<a class="bd-ticket"', '<a href="https://linear.app/example/issue/TOOL-1"></a><a class="bd-ticket"'),
     'the board must open on its ticket line'),
    (original.replace('<header class="bd-head">', '<header class="bd-head"><p>Read this first.</p>'),
     'the board must open on its ticket line'),
    (original.replace(sample['ticket_link'], 'https://linear.app/example/issue/TOOL-2'),
     'the heading must link to the web address of TOOL-1'),
    (original.replace(sample['ticket_link'], 'http://linear.app/example/issue/TOOL-1'),
     'the heading must link to the web address of TOOL-1'),
    (original.replace(' href="' + sample['ticket_link'] + '"', ''), 'the heading must link to the web address of TOOL-1'),
    (original.replace('id="builder-detail"', 'id="builder-detail" open'), 'must start collapsed'),
    (original.replace(sample['tldr'], 'Review the JSON.'), 'code words above the fold'),
    (original.replace(sample['tldr'], '<code>value</code>'), 'code markup above the fold'),
    (original.replace('viewBox="0 0 640 216"', 'viewBox="0 0 900 216"'), 'draw it to fit the frame'),
    (original.replace('fill="var(--accent)"', 'fill="#d97757"'), 'is not a page colour'),
    (original.replace('</figcaption>', '</figcaption><svg viewBox="0 0 1 1"></svg>'), 'the picture sits inside the fixed frame'),
    (original.replace('<div class="bd-frame">', '<div class="bd-frame"><svg viewBox="0 0 1 1"></svg>'), 'one picture at most'),
    (original.replace('<blockquote', '<img src="https://example.com/a.png"><blockquote'), 'no images or embeds'),
    (original.replace('class="bd-frame"', 'class="bd-frame" style="height: 400px"'), 'no inline style'),
    (original.replace('.bd-frame { height: 216px;', '.bd-frame { height: 400px;'), 'keep its fixed size'),
    (original.replace('<figure class="bd-pic">', '<figure class="bd-pic"></figure><figure class="bd-pic">'), 'one picture at most'),
    (original.replace(plan['questions'][0]['question'], 'Should Codex open on a short overview?'),
     'tool or model names outside a footnote: Codex'),
    (original.replace(sample['tldr'], 'Reviews use too many tokens.'), 'tool or model names outside a footnote: tokens'),
    (original.replace('<p class="bd-foot" role="note">', '<p role="note">'), 'tool or model names outside a footnote: Opus, token'),
    (original.replace(plan['changes'][1]['say'], 'Then the long explanation moves.'), 'an order word opens a line: Then the long'),
    (original.replace(plan['questions'][1]['why'], 'First, one review is enough.'), 'an order word opens a line'),
]:
    assert content != original, expected
    board.write_text(content)
    run(['lint', board], expected)
build(answer(detail='Sold on eBay, read on an iPhone.'))
for phrase in ('Use --verbose.', 'Read bin/worker.sh.', 'Change the task_id.', 'Use queuePrompt.', 'Set `value`.'):
    build(asked(note=phrase), 'code words above the fold')
build(asked(note='It calls the API on the backend and reads JSON.'))
print('ok - every pre-show lint rule refuses its bad case; a footnote may name a technical thing but never holds code')

safe = copy.deepcopy(sample)
safe['builder_detail'] = '</div><script>alert("unsafe")</script>\n' + 'JSON schema task_id ' * 500
safe['title'] = 'TOOL-1: a <b>bold<b> title'
build(safe)
parsed = inspect()
assert safe['builder_detail'] in parsed.text
# The template's two scripts and the stamped live block are the only scripts that run.
assert [attrs.get('data-fm-board-live') is not None for tag, attrs in parsed.tags if tag == 'script' and attrs.get('type') != 'application/json'] == [False, False, True]
assert 'TOOL-1: a <b>bold<b> title' in ''.join(parsed.text) and 'bold' not in parsed.text
assert parsed.title == safe['title'] == parsed.heading
print('ok - payload text stays escaped and builder detail stays outside the lint')


def studied(mutate):
    return changed(mutate, research)


build(research)
run(['lint', board])
parsed = inspect()
page = ' '.join(parsed.text)
assert parsed.having('main')[0]['data-board'] == 'research'
assert ''.join(parsed.text).count('LIFE-1: is the short review working') == 2
assert not parsed.having('fieldset') and not parsed.having('input') and not parsed.having('textarea')
assert not parsed.having('div', **{'class': 'bd-part bd-answer'})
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
# The ticket line comes first, then the one source that gives a link.
assert [attrs['href'] for attrs in parsed.having('a')] == [research['ticket_link'], 'https://example.com/reviews/nov-19']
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
]:
    build(studied(mutate), expected)
build(studied(lambda d: d['found'][0].update(claim='It sold on eBay and was read on an iPhone.')))
print('ok - a research brief refuses missing parts, jargon and long claims, and its optional parts may be left out')

ask = {'key': 'keep-form', 'question': 'Keep the short form?', 'recommended': 'keep', 'options': [
    {'value': 'keep', 'label': 'Keep it', 'detail': 'Use it on every review.'},
    {'value': 'back', 'label': 'Go back', 'detail': 'Return to the long form.'}]}
build(studied(lambda d: d.update(questions=[ask])))
run(['lint', board])
parsed = inspect()
assert parsed.having('main')[0]['data-board'] == 'research-pick'
assert [attrs['data-lavish-question'] for attrs in parsed.having('fieldset')] == ['keep-form']
radios = parsed.having('input', type='radio')
assert [(attrs['name'], attrs['value'], 'data-rec' in attrs, 'checked' in attrs) for attrs in radios] == [
    ('keep-form', 'keep', True, False), ('keep-form', 'back', False, False)]
assert len(parsed.having('button', **{'class': 'bd-send-btn'})) == 1
assert 'Your call' in parsed.text and '0 of 1 picked' in parsed.text
assert 'Keep it:' in parsed.text and 'Go back:' in parsed.text and ' Keep it.' in parsed.text
asking = board.read_text()
board.write_text(asking.replace('Use it on every review.', 'Use it on every Codex review.'))
run(['lint', board], 'tool or model names outside a footnote: Codex')
build(studied(lambda d: d.update(questions=[dict(ask, question='Keep the form Codex wrote?')])), 'plain words: question uses Codex')
build(studied(lambda d: d.update(questions=[dict(ask, why='It reads faster.', note='Opus wrote 4 of the 5 reviews.')])))
build(studied(lambda d: (d['found'][0].update(claim='Claude wrote four of the five reviews.'), d.update(questions=[ask]))))
run(['lint', board])
build(studied(lambda d: d.update(questions=[dict(ask, picked='back')])))
assert [attrs['value'] for attrs in inspect().having('input', type='radio') if 'checked' in attrs] == ['back']
build(studied(lambda d: d.update(questions=[ask, ask])), 'duplicate question key')
build(studied(lambda d: d.update(questions=[dict(ask, key='go')])), 'question key go is reserved')
build(studied(lambda d: d.update(questions=[dict(ask, options=[dict(ask['options'][0], say='it keeps the short form.', does='Keep')]
                                                 + ask['options'][1:])])), 'missing or unexpected fields')
print('ok - a research brief shows a pick only when it carries a real question, and sends it like a decision board')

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
assert saved['answers']['rollout']['selection'] == sample['plans'][0]['questions'][1]['recommended']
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
question = copy.deepcopy(extra['plans'][0]['questions'][1])
question['key'] = 'another-pick'
extra['plans'][0]['questions'].append(question)
extra['plans'][0]['changes'].append({'question': 'another-pick'})
build(extra)
refresh('ordinary')
assert len(record('ordinary')['rounds']) == 2
assert record('ordinary')['answers']['another-pick']['origin'] == 'recommended'
extra['plans'][0]['questions'][1]['requires_explicit'] = ['merge']
build(extra)
refresh('ordinary')
assert not record('ordinary')['finished'] and 'rollout' not in record('ordinary')['answers']
assert len(record('ordinary')['rounds']) == 2
print('ok - rebuilds settle new ordinary picks without a third round and never retain automatic approval for a newly protected pick')
build(changed(lambda d: d['plans'][0]['questions'][1].update(waiting='The tryout waits until the first fix is in.')))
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
both = [(q['key'], q['options'][-1]['value'], '') for q in sample['plans'][0]['questions']]
apply('all-at-once', feedback('batch', both), 'finished')
assert len(record('all-at-once')['rounds']) == 1
print('ok - a batch is one round, empty and terminal captures are not rounds, and all explicit picks finish immediately')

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
    build(changed(lambda d: d['plans'][0]['questions'][1].update(requires_explicit=[flag])))
    apply(flag, one)
    apply(flag, two)
    assert 'rollout' not in record(flag)['answers'] and not record(flag)['finished']
    apply(flag, feedback(flag + '-note', [('rollout', '', 'Please check this.')]))
    answer = sample['plans'][0]['questions'][1]['options'][-1]['value']
    apply(flag, feedback(flag + '-answer', [('rollout', answer, '')]), 'finished')
    assert record(flag)['answers']['rollout']['origin'] == 'answer'
build(changed(lambda d: d['plans'][0]['questions'][0].update(requires_explicit=['typo'])), 'requires_explicit')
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
data['plans'][0].pop('recommended')
data['plans'][0].pop('why')
build(data, 'requires a recommended option')
print('ok - direction settlement chooses only the selected plan, and protected directions wait')

build(studied(lambda d: d.update(questions=[ask])))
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
data['title'] = 'TOOL-2: make the next choice easier'
data['ticket_link'] = 'https://linear.app/example/issue/TOOL-2'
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
