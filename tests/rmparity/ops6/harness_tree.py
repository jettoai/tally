#!/usr/bin/env python3
"""Builds the Harness tools state for the ops6 cases of tests/run-rmparity-tests.sh:
    python3 -I harness_tree.py <root> <variant>
Everything lives under <root> (an absolute, canonical path): claude/ and codex/ homes, agents/skills,
and state/ (the stateRoot). Hashes are computed here because they depend on the final bytes.
The variants are listed in VARIANTS; each starts from the same installed state and then breaks one thing."""
import hashlib
import json
import os
import sys

root, variant = sys.argv[1], sys.argv[2]
SKILL = "# tally-harness skill\nfixture text\n"
COMMAND = "# tally harness inbox hook '/usr/local/bin/tally' 'inbox' 'hook'"


def sha(data):
    return hashlib.sha256(data).hexdigest()


def compact(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()


def put(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data if isinstance(data, bytes) else data.encode())


def pretty(value):
    return (json.dumps(value, indent=2, sort_keys=True) + "\n").encode()


def group(timeout=15):
    return {"matcher": "", "hooks": [{"type": "command", "command": COMMAND, "timeout": timeout}]}


def definition(event, grp):
    return sha(compact({"event": event, "matcher": grp.get("matcher", ""), "handler": grp["hooks"][0]}))


user_settings = {"model": "opus", "hooks": {"PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "/usr/bin/true"}]}]}}
user_codex = {"hooks": {"Stop": [{"matcher": "", "hooks": [{"type": "command", "command": "/usr/bin/false", "timeout": 3}]}]}}


def installed(original):
    doc = json.loads(json.dumps(original))
    for event in ("SessionStart", "Stop"):
        doc.setdefault("hooks", {}).setdefault(event, []).append(group())
    return doc


claude, codex = f"{root}/claude", f"{root}/codex"
state = f"{root}/state"
skills = [f"{claude}/skills/tally-harness/SKILL.md", f"{root}/agents/skills/tally-harness/SKILL.md"]
paths = {"claude": f"{claude}/settings.json", "codex": f"{codex}/hooks.json"}
originals = {"claude": pretty(user_settings), "codex": pretty(user_codex)}
installs = {"claude": pretty(installed(user_settings)), "codex": pretty(installed(user_codex))}
backups = {"claude": f"{state}/tools/backups/B1/0", "codex": f"{state}/tools/backups/B1/1"}

files = []
for s in skills:
    put(s, SKILL)
    files.append({"path": s, "kind": "tools-skill", "afterHash": sha(SKILL.encode())})
registrations = []
for name in ("claude", "codex"):
    put(paths[name], installs[name])
    put(backups[name], originals[name])
    files.append({"path": paths[name], "kind": "hooks", "beforeHash": sha(originals[name]),
                  "afterHash": sha(installs[name]), "backup": backups[name]})
    for event in ("SessionStart", "Stop"):
        registrations.append({"provider": name, "path": paths[name], "event": event, "command": COMMAND,
                              "definitionHash": definition(event, group())})
receipt = {
    "schema": 1, "phase": "installed",
    "configuration": {"claudeHomes": [claude], "codexHomes": [codex], "skillsRoot": f"{root}/agents/skills", "stateRoot": state},
    "files": files, "registrations": registrations,
}
manifest = f"{state}/tools/manifest.json"


def write_receipt():
    put(manifest, pretty(receipt))


def entry(name):
    return next(f for f in files if f["path"] == paths[name])


def shared_manifest(identifier, skill_path):
    return {
        "schema": 1, "generation": "g", "phase": "installed", "executable": "/x",
        "location": {"scope": "user", "sourceHome": claude, "targetHome": codex, "sharedSkills": f"{root}/agents/skills",
                     "stateRoot": state, "identifier": identifier},
        "hooks": [], "registrations": [], "links": [], "observations": {},
        "files": [{"path": skill_path, "kind": "shared-skill", "afterHash": "x"}],
    }


v = variant
if v == "untouched":
    pass
elif v == "no-receipt":
    os.makedirs(state, exist_ok=True)
elif v == "foreign-edit":
    doc = installed(user_settings)
    doc["effortLevel"] = "high"
    doc["hooks"]["Stop"].insert(0, {"matcher": "x", "hooks": [{"type": "command", "command": "/opt/a/b"}]})
    put(paths["claude"], pretty(doc))
elif v == "before-equals-current":
    put(paths["claude"], originals["claude"])
elif v == "skill-modified":
    put(skills[0], SKILL + "edited\n")
elif v == "backup-mismatch":
    put(backups["claude"], originals["claude"] + b" ")
elif v in ("skill-shared", "skill-shared-invalid"):
    identifier = "a" * 64 if v == "skill-shared" else "A" * 64
    put(f"{state}/{identifier}/manifest.json", pretty(shared_manifest(identifier, skills[0])))
elif v == "skill-sibling":
    put(os.path.dirname(skills[0]) + "/NOTES.md", "user notes\n")
elif v == "symlink-config":
    real = f"{root}/elsewhere/hooks.json"
    put(real, installs["codex"])
    os.remove(paths["codex"])
    os.symlink(real, paths["codex"])
elif v == "file-missing":
    os.remove(paths["codex"])
elif v == "bad-schema":
    receipt["schema"] = 2
elif v == "relative-home":
    receipt["configuration"]["claudeHomes"] = ["claude"]
elif v == "tally-hook-modified":
    doc = installed(user_settings)
    doc["hooks"]["SessionStart"][-1]["hooks"][0]["timeout"] = 99
    put(paths["claude"], pretty(doc))
elif v == "hook-structure":
    put(paths["claude"], pretty({"hooks": []}))
elif v == "hook-group-structure":
    doc = installed(user_settings)
    doc["hooks"]["SessionStart"][-1] = {"matcher": ""}
    put(paths["claude"], pretty(doc))
elif v == "no-backup":
    entry("claude").pop("backup")
    entry("claude").pop("beforeHash")
elif v == "no-backup-foreign-edit":
    entry("claude").pop("backup")
    entry("claude").pop("beforeHash")
    doc = installed(user_settings)
    doc["extra/slash"] = "a/b"
    put(paths["claude"], pretty(doc))
elif v == "receipt-symlink":
    pass
elif v == "unreadable-manifest":
    pass
elif v == "expected-object":
    put(paths["claude"], b"[1]")
elif v == "invalid-json-config":
    put(paths["claude"], b"{ not json")
elif v == "shared-and-edited":
    # Two things at once: the skill is another installation's, and the Codex file was edited.
    put(f"{state}/{'b' * 64}/manifest.json", pretty(shared_manifest("b" * 64, skills[1])))
    doc = installed(user_codex)
    doc["hooks"]["Stop"].append({"matcher": "m", "hooks": [{"type": "command", "command": "/x/y", "timeout": 2.5}]})
    put(paths["codex"], pretty(doc))
else:
    sys.exit(f"unknown variant {v}")

if v == "no-receipt":
    pass
elif v == "receipt-symlink":
    put(f"{root}/elsewhere/manifest.json", pretty(receipt))
    os.makedirs(os.path.dirname(manifest), exist_ok=True)
    os.symlink(f"{root}/elsewhere/manifest.json", manifest)
elif v == "unreadable-manifest":
    put(manifest, "{ nope")
else:
    write_receipt()
