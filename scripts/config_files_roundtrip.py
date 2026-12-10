#!/usr/bin/env python3
"""Round-trip check of desk's config file emitters against independent parsers.

Generates random structured values (strings that look like numbers, bools and nulls, multi-line
strings, quotes, control and non-ASCII characters, odd keys, big integers, floats, nested tables and
lists), writes them into a manifest as `files { "/p" { yaml|toml|json { ... } } }`, lets
`desk apply` render and write them (through a fake podman), and parses every written file back with
PyYAML, tomllib and json: each must equal the value the manifest gave.

usage: config_files_roundtrip.py path/to/desk [--rounds N] [--seed S]
Needs Python 3.11+ (tomllib) and PyYAML.
"""
import argparse
import json
import math
import os
import random
import shutil
import subprocess
import sys
import tempfile
import tomllib
from pathlib import Path

import yaml

FAKE_PODMAN = """#!/bin/sh
cmd="$1"; shift
case "$cmd" in
  run)
    name=""; prev=""
    for a in "$@"; do [ "$prev" = "--name" ] && name="$a"; prev="$a"; done
    echo "$name" ;;
  inspect)
    fmt="$2"; shift 2
    for id in "$@"; do
      case "$fmt" in *Id*) echo "$id|/$id|true" ;; *) echo "true|0" ;; esac
    done ;;
esac
exit 0
"""

# Pieces strings are built from: everything a YAML, TOML or JSON writer must quote or escape.
PIECES = [
    "a", "Z", "word", " ", "  ", ":", ": ", "#", " #", "-", "- ", "?", ",", "[", "]", "{", "}",
    "&", "*", "!", "|", ">", "'", '"', "%", "@", "`", "\\", "/", ".", "=", "<<", "~", "+",
    "\n", "\n\n", "\t", "\r", "\r\n", "\x00", "\x01", "\x1b", "\x7f", "\x85", "\xa0", "é",
    " ", " ", "﻿", "�", "\U0001F600", "日本",
    "0", "1", "007", "0x1F", "0o17", "1e3", "1.5", ".5", "-1", "+1", "1_000", "1:20", "2026-11-30",
    "true", "False", "yes", "No", "on", "OFF", "y", "n", "null", "Null", "~", ".inf", ".NaN",
    "---", "...", "%YAML",
]

WORDS = ["true", "false", "yes", "no", "on", "off", "y", "n", "null", "~", "", "0", "-0", "1.0",
         "1e5", "0x10", "010", "+1", ".5", "1_000", "12:30", "2026-11-30", "inf", "nan", ".inf",
         "-.inf", ".nan", "<<", "=", "- x", "a: b", "#c", "x #c", "'q'", '"q"', " lead", "trail ",
         "multi\nline", "multi\nline\n", "a\n\n\n", "\n", "\nlead", " x\ny", "a\n \nb", "a\r\nb",
         "tab\tin", "\ttab", "a\n\tb", "ends\\", "back\\slash\n", 'q"""q', '"', "'", "é", "\x85",
         " "]


def rand_string(rng):
    if rng.random() < 0.3:
        return rng.choice(WORDS)
    return "".join(rng.choice(PIECES) for _ in range(rng.randint(0, 6)))


def rand_key(rng):
    k = rand_string(rng)
    return k if k else "k"


def rand_float(rng):
    """DCF float text and its value: digits, a fraction and/or an exponent."""
    ip = str(rng.choice([0, 1, 7, 42, 123456789]))
    text = ("-" if rng.random() < 0.3 else "") + ip
    shape = rng.randint(0, 2)
    if shape in (0, 2):
        text += "." + str(rng.randint(0, 99999))
    if shape in (1, 2):
        text += rng.choice(["e", "E"]) + rng.choice(["", "+", "-"]) + str(rng.randint(0, 300))
    value = float(text)
    if math.isinf(value):
        return rand_float(rng)
    return text, value


def rand_scalar(rng, toml):
    r = rng.random()
    if r < 0.45:
        s = rand_string(rng)
        return ("str", s), s
    if r < 0.65:
        lo, hi = (-(2**63), 2**63 - 1) if toml else (-(2**63), 2**64 - 1)
        n = rng.choice([0, 1, -1, lo, hi, rng.randint(lo, hi), rng.randint(-1000, 1000)])
        return ("int", n), n
    if r < 0.8:
        text, value = rand_float(rng)
        return ("float", text), value
    b = rng.random() < 0.5
    return ("bool", b), b


def rand_value(rng, depth, toml):
    """A (dcf node, python value) pair."""
    r = rng.random()
    if depth >= 4 or r < 0.55:
        return rand_scalar(rng, toml)
    if r < 0.78:
        node, value = rand_table(rng, depth + 1, toml)
        return node, value
    items = [rand_value(rng, depth + 1, toml) for _ in range(rng.randint(0, 4))]
    if toml and items and rng.random() < 0.5:
        # Lists of tables, which TOML writes as [[sections]].
        items = [rand_table(rng, depth + 1, toml) for _ in range(rng.randint(1, 3))]
    return ("list", [n for n, _ in items]), [v for _, v in items]


def rand_table(rng, depth, toml):
    members = []
    value = {}
    for _ in range(rng.randint(0, 5)):
        k = rand_key(rng)
        if k in value:
            continue
        node, v = rand_value(rng, depth, toml)
        members.append((k, node))
        value[k] = v
    return ("table", members), value


def dcf_string(s):
    out = ['"']
    for ch in s:
        o = ord(ch)
        if ch == '"':
            out.append('\\"')
        elif ch == "\\":
            out.append("\\\\")
        elif ch == "\n":
            out.append("\\n")
        elif ch == "\r":
            out.append("\\r")
        elif ch == "\t":
            out.append("\\t")
        elif o < 0x20 or o == 0x7F or 0x80 <= o <= 0x9F:
            out.append("\\u{%x}" % o)
        else:
            out.append(ch)
    out.append('"')
    return "".join(out)


def dcf_node(node):
    kind, data = node
    if kind == "str":
        return dcf_string(data)
    if kind == "int":
        return str(data)
    if kind == "float":
        return data
    if kind == "bool":
        return "true" if data else "false"
    if kind == "list":
        return "[" + ", ".join(dcf_node(n) for n in data) + "]"
    return "{ " + ", ".join(dcf_string(k) + " = " + dcf_node(n) for k, n in data) + " }"


def gen_case(rng, fmt):
    toml = fmt == "toml"
    if fmt != "toml" and rng.random() < 0.2:
        node, value = rand_value(rng, 0, toml)
        if node[0] != "list":
            node, value = ("list", [node]), [value]
        return node, value
    node, value = rand_table(rng, 0, toml)
    return node, value


def same(a, b):
    if isinstance(a, bool) or isinstance(b, bool):
        return type(a) is type(b) and a == b
    if isinstance(a, float) or isinstance(b, float):
        return type(a) is type(b) and (a == b or (math.isnan(a) and math.isnan(b)))
    if isinstance(a, dict):
        return isinstance(b, dict) and list(a.keys()) == list(b.keys()) and all(same(a[k], b[k]) for k in a)
    if isinstance(a, list):
        return isinstance(b, list) and len(a) == len(b) and all(same(x, y) for x, y in zip(a, b))
    return type(a) is type(b) and a == b


def same_unordered(a, b):
    """TOML moves a table's sub-tables after its plain keys: compare tables as sets of keys."""
    if isinstance(a, dict):
        return isinstance(b, dict) and set(a) == set(b) and all(same_unordered(a[k], b[k]) for k in a)
    if isinstance(a, list):
        return isinstance(b, list) and len(a) == len(b) and all(same_unordered(x, y) for x, y in zip(a, b))
    return same(a, b)


PARSERS = {
    "yaml": lambda text: yaml.safe_load(text),
    "toml": lambda text: tomllib.loads(text),
    "json": lambda text: json.loads(text),
}


def run_round(desk, rng, work, per_format):
    shutil.rmtree(work, ignore_errors=True)
    (work / "bin").mkdir(parents=True)
    podman = work / "bin" / "podman"
    podman.write_text(FAKE_PODMAN)
    podman.chmod(0o755)
    state_db = work / "state" / "state.db"
    cases = []
    lines = []
    for fmt in ("yaml", "toml", "json"):
        for i in range(per_format):
            node, value = gen_case(rng, fmt)
            path = f"/etc/rt/{fmt}/{i}.{fmt}"
            cases.append((fmt, path, value))
            body = dcf_node(node)
            if node[0] == "list":
                lines.append(f'    "{path}" {{ {fmt} = {body} }}')
            else:
                lines.append(f'    "{path}" {{ {fmt} = {body} }}')
    manifest = work / "rt.dcf"
    manifest.write_text(
        f'name = roundtrip\nstate = "{state_db}"\nworkloads = [\n  {{ name = rt, namespace = rt, image = "localhost/fake:1", files {{\n'
        + "\n".join(lines)
        + "\n  } }\n]\n",
        encoding="utf-8",
    )
    env = dict(os.environ, PATH=f"{work / 'bin'}:{os.environ.get('PATH', '')}")
    proc = subprocess.run([desk, "apply", str(manifest), "--state", str(state_db)], cwd=work, env=env,
                          capture_output=True, text=True)
    if proc.returncode != 0:
        print(f"desk apply failed:\n{proc.stdout}\n{proc.stderr}", file=sys.stderr)
        print(f"manifest kept at {manifest}", file=sys.stderr)
        return False
    revs = list((work / "state" / "files" / "rt" / "rt").iterdir())
    if len(revs) != 1:
        print(f"expected one revision directory, found {revs}", file=sys.stderr)
        return False
    root = revs[0] / "root"
    ok = True
    for fmt, path, value in cases:
        with open(root / path.lstrip("/"), encoding="utf-8", newline="") as f:
            text = f.read()
        try:
            got = PARSERS[fmt](text)
        except Exception as e:  # noqa: BLE001 - report any parser failure
            print(f"{fmt} {path}: does not parse: {e}\n--- file ---\n{text}--- value ---\n{value!r}", file=sys.stderr)
            ok = False
            continue
        cmp = same_unordered if fmt == "toml" else same
        if not cmp(got, value):
            print(f"{fmt} {path}: round trip differs\n--- file ---\n{text}--- parsed ---\n{got!r}\n--- want ---\n{value!r}",
                  file=sys.stderr)
            ok = False
    return ok


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("desk")
    ap.add_argument("--rounds", type=int, default=20)
    ap.add_argument("--per-format", type=int, default=40)
    ap.add_argument("--seed", type=int, default=None)
    args = ap.parse_args()
    desk = str(Path(args.desk).resolve())
    seed = args.seed if args.seed is not None else random.randrange(1 << 30)
    rng = random.Random(seed)
    with tempfile.TemporaryDirectory(prefix="desk-roundtrip-") as tmp:
        for r in range(args.rounds):
            if not run_round(desk, rng, Path(tmp) / "work", args.per_format):
                keep = Path(tempfile.mkdtemp(prefix="desk-roundtrip-failed-"))
                shutil.copytree(Path(tmp) / "work", keep, dirs_exist_ok=True)
                print(f"FAILED in round {r} (seed {seed}); work kept in {keep}", file=sys.stderr)
                return 1
    total = args.rounds * args.per_format * 3
    print(f"config file round trip: {total} documents (yaml, toml, json) parse back identically (seed {seed})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
