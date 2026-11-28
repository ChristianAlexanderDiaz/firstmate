"""Decision-board round policy shared by the builder and Lavish adapter.

Only newly built, marked boards participate. FM_BOARD_ANSWER_ROUNDS (positive
integer, default 2) is frozen into the board at build time. A captured feedback
submission is one round, regardless of its number of choices. Sender tokens
retain separate sends combined by Lavish; untagged feedback uses its capture
path. Both deduplicate replay. The source lock serializes application.
The atomic state/board-answers/SOURCE.json record precedes presentation/status;
replay repairs either projection without counting or choosing again.
"""

import html
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import time


PROTECTED = {"destructive", "irreversible", "security-sensitive", "merge"}


def json_text(value):
    return json.dumps(value, ensure_ascii=True).replace("<", "\\u003c")


def embedded(board, name):
    matches = re.findall(r'<script type="application/json" id="' + name + r'">(.*?)</script>', board, re.S)
    if len(matches) > 1:
        raise ValueError("duplicate board record: " + name)
    return json.loads(matches[0]) if matches else None


def policy(data):
    limit = os.environ.get("FM_BOARD_ANSWER_ROUNDS", "2")
    if not re.fullmatch(r"[1-9][0-9]*", limit):
        raise ValueError("FM_BOARD_ANSWER_ROUNDS must be a positive integer")
    plans = data.get("plans", [])
    groups = {p.get("key", ""): p["questions"] for p in plans} if plans else {"": data.get("questions", [])}
    direction = None
    if len(plans) > 1:
        direction = dict(key="direction", question="Which direction?",
                         options=[dict(value=p["key"], label=p["name"]) for p in plans],
                         recommended=next((p["key"] for p in plans if p.get("recommended")), None),
                         requires_explicit=data.get("direction_requires_explicit", []))
    value = dict(version=1, ticket=data["ticket"], limit=int(limit), groups=groups, direction=direction)
    validate_policy(value)
    return value


def validate_policy(value):
    if value.get("version") != 1 or type(value.get("limit")) is not int or value["limit"] < 1:
        raise ValueError("invalid board round policy")
    for question in [q for group in value["groups"].values() for q in group] + ([value["direction"]] if value["direction"] else []):
        flags = question.get("requires_explicit", [])
        if not isinstance(flags, list) or any(flag not in PROTECTED for flag in flags):
            raise ValueError("requires_explicit must list destructive, irreversible, security-sensitive or merge")
        if not flags and question.get("recommended") not in [o["value"] for o in question["options"]]:
            raise ValueError("every ordinary pick requires a recommended option")


def atomic_write(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix=".board-", dir=path.parent)
    try:
        with os.fdopen(fd, "w") as stream:
            stream.write(text)
            stream.flush()
            os.fsync(stream.fileno())
        if path.exists():
            os.chmod(temporary, path.stat().st_mode & 0o777)
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def apply_round(state, artifact, result, source, task):
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", source) or (task and not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", task)):
        raise ValueError("invalid board source or author")
    artifact, result, state = Path(artifact), Path(result), Path(state)
    board = artifact.read_text()
    rules = embedded(board, "fm-board-policy")
    if rules is None:
        return ""  # Existing boards, fleet boards and velocity audits are untouched.
    validate_policy(rules)
    adapter = str(Path(__file__).with_name("fm-procevent-lavish.sh"))
    lifecycle = subprocess.run([adapter, "classify", str(result)], capture_output=True, text=True, check=True).stdout.strip()
    if lifecycle != "feedback":
        return ""
    capture = json.loads(subprocess.run([adapter, "round-json", str(result)], capture_output=True, text=True, check=True).stdout)
    if not capture["count"]:
        return ""
    record_path = state / "board-answers" / (source + ".json")
    record = json.loads(record_path.read_text()) if record_path.exists() else dict(rounds=[], captures=[], answers={}, limit=rules["limit"])
    if record.get("policy", rules).get("ticket") != rules["ticket"]:
        record = dict(rounds=[], captures=[], answers={}, limit=rules["limit"])
    round_id = str(result.resolve())
    submissions = ["send:" + value for value in capture["submissions"]] or [round_id]
    new_round = round_id not in record["captures"] and any(value not in record["rounds"] for value in submissions)
    if new_round or record.get("policy") != rules:
        if new_round:
            record["captures"].append(round_id)
            record["rounds"].extend(value for value in submissions if value not in record["rounds"])
        answers = record["answers"]
        choices = {c["key"]: c for c in capture["choices"] if not c["legacy"]} if new_round else {}

        def decide(question, identity, auto=True):
            choice = choices.get(question["key"])
            values = {o["value"]: o["label"] for o in question["options"]}
            old = answers.get(identity)
            if old and ((old["selection"] and old["selection"] not in values) or
                        (question.get("requires_explicit") and (old["origin"] != "answer" or not old["selection"]))):
                del answers[identity]
            if choice and (choice["selection"] in values or (not question.get("requires_explicit") and not choice["selection"] and choice["note"])):
                answers[identity] = dict(selection=choice["selection"], note=choice["note"], origin="answer")
            if identity not in answers and question.get("picked") in values:
                answers[identity] = dict(selection=question["picked"], note="", origin="answer")
            if auto and identity not in answers and len(record["rounds"]) >= record["limit"] and not question.get("requires_explicit"):
                pick = question["recommended"]
                answers[identity] = dict(selection=pick, note="", origin="recommended",
                                         message="You did not pick this one, so we went with my pick: " + values[pick])

        direction = rules["direction"]
        if direction:
            decide(direction, "direction")
            group = answers.get("direction", {}).get("selection")
            if group not in rules["groups"]:
                # The initial visible plan can receive answers before its
                # direction is chosen. Preserve those without choosing a plan.
                preview = direction.get("recommended") or next(iter(rules["groups"]))
                for question in rules["groups"][preview]:
                    decide(question, preview + ":" + question["key"], auto=False)
        else:
            group = next(iter(rules["groups"]))
        active = []
        if group in rules["groups"]:
            for question in rules["groups"][group]:
                identity = group + ":" + question["key"] if direction else question["key"]
                active.append(identity)
                decide(question, identity)
        record["group"] = group
        record["active"] = active
        # A prose-only direction cannot silently select which plan to implement.
        record["accepted_go"] = record.get("accepted_go", False) or choices.get("go", {}).get("selection") == "go"
        record["finished"] = group in rules["groups"] and all(key in answers for key in active) and bool(active or direction or record["accepted_go"])
        record["at"] = int(time.time())
        record["policy"] = rules
        atomic_write(record_path, json_text(record) + "\n")
    # Both projections can be retried after a crash, without losing an answer.
    board = re.sub(r'(<script type="application/json" id="fm-board-answers">).*?(</script>)',
                   lambda m: m[1] + json_text(record) + m[2], board, flags=re.S)
    messages = [answer["message"] for key, answer in record["answers"].items()
                if answer.get("message") and key in record["active"] + ["direction"]]
    board = re.sub(r'(<div id="fm-board-settled">).*?(</div>)',
                   lambda m: m[1] + "".join("<p>" + html.escape(message) + "</p>" for message in messages) + m[2], board, flags=re.S)
    if board != artifact.read_text():
        atomic_write(artifact, board)
    if task and messages:
        status = state / (task + ".status")
        words = re.sub(r"[\x00-\x1f\x7f]", " ", " | ".join(messages))
        line = f"working [at={record['at']}]: Board {source} round {len(record['rounds'])}: " + " ".join(words.split())
        if not status.exists() or line not in status.read_text().splitlines():
            with status.open("a") as stream:
                stream.write(line + "\n")
    return "finished" if record["finished"] else "open"
