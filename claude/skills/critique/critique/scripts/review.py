#!/usr/bin/env python3
"""Run, validate, and unpack critique reviews.

  review.py codex <prompt.md> <context.md> <review.json> [--timeout SECONDS]
      Run one read-only codex review of the repository in the current directory.
      Exit 0: valid review written. 3: codex not installed. 124: timed out.
      Other: failed, with the reason on stderr.
  review.py check <context.md> <review.json>
      Validate a review that something else wrote.
  review.py ledger <review.json> [--start N]
      Print the findings as numbered ledger entries, the first one F<N>.
"""
import argparse
import json
import os
import re
import shutil
import signal
import subprocess
import sys
from pathlib import Path

SCHEMA = Path(__file__).resolve().parent.parent / "references" / "review.schema.json"


def problems(value, schema, where="review"):
    """Check value against the subset of JSON Schema that review.schema.json uses."""
    types = {"object": dict, "array": list, "string": str, "integer": int}
    if not isinstance(value, types[schema["type"]]):
        return [f"{where} is not of type {schema['type']}"]
    if "enum" in schema and value not in schema["enum"]:
        return [f"{where} is {value!r}, not one of {schema['enum']}"]
    found = []
    if schema["type"] == "object":
        for key in schema["required"]:
            if key not in value:
                found.append(f"{where}.{key} is missing")
            else:
                found += problems(value[key], schema["properties"][key], f"{where}.{key}")
    elif schema["type"] == "array":
        for i, item in enumerate(value):
            found += problems(item, schema["items"], f"{where}[{i}]")
    return found


def check(context, review_path):
    """Return an error message, or None after printing a summary of a valid review."""
    try:
        review = json.loads(review_path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        return f"no readable review: {error}"
    found = problems(review, json.loads(SCHEMA.read_text(encoding="utf-8")))
    if found:
        return "; ".join(found[:5])
    # A second review that skips a finding would otherwise pass as approval of it.
    asked = set(re.findall(r"^### (F\d+)\b", context.read_text(encoding="utf-8"), re.M))
    missing = asked - {c["id"] for c in review["checks"]}
    if missing:
        return f"the review has no check for {', '.join(sorted(missing))}"
    print(f"{review['verdict']}: {len(review['findings'])} findings, {len(review['checks'])} checks")
    return None


def run_codex(prompt, context, out, limit):
    if not shutil.which("codex"):
        print("codex is not installed", file=sys.stderr)
        return 3
    text = f"{prompt.read_text(encoding='utf-8')}\n\n# Context\n\n{context.read_text(encoding='utf-8')}"
    out.unlink(missing_ok=True)
    log = Path(f"{out}.log")
    command = ["codex", "exec", "--ephemeral", "--sandbox", "read-only", "--color", "never",
               "--output-schema", str(SCHEMA), "-o", str(out), "-"]
    # If this script is stopped, unwind through `finally` so codex stops too.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    with log.open("wb") as sink:
        process = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=sink,
                                   stderr=subprocess.STDOUT, start_new_session=True)
        try:
            process.communicate(text.encode(), timeout=limit)
        except subprocess.TimeoutExpired:
            out.unlink(missing_ok=True)
            print(f"codex timed out after {limit}s; log: {log}", file=sys.stderr)
            return 124
        finally:
            if process.poll() is None:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait()
    if process.returncode:
        out.unlink(missing_ok=True)  # or `check` could later accept it as the fallback's review
        tail = log.read_text(encoding="utf-8", errors="replace").splitlines()[-15:]
        print(f"codex exited with {process.returncode}; last log lines:", *tail, sep="\n", file=sys.stderr)
        return 1
    error = check(context, out)
    if error:
        out.unlink(missing_ok=True)
        print(f"codex returned no usable review: {error}; log: {log}", file=sys.stderr)
        return 1
    return 0


def ledger(review_path, start):
    for number, f in enumerate(json.loads(review_path.read_text(encoding="utf-8"))["findings"], start):
        quoted = "\n".join(f"> {line}".rstrip() for line in
                           f"{f['body']}\n\nRecommendation: {f['recommendation']}".splitlines())
        print(f"### F{number} {' '.join(f['title'].split())} ({f['file']}:{f['line_start']})\n"
              f"Severity: reviewer {f['severity']}, author TODO\n{quoted}\n"
              f"Disposition: TODO\nResponse: TODO\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    p = commands.add_parser("codex")
    p.add_argument("prompt", type=Path)
    p.add_argument("context", type=Path)
    p.add_argument("review", type=Path)
    p.add_argument("--timeout", type=int, default=900)
    p = commands.add_parser("check")
    p.add_argument("context", type=Path)
    p.add_argument("review", type=Path)
    p = commands.add_parser("ledger")
    p.add_argument("review", type=Path)
    p.add_argument("--start", type=int, default=1)
    args = parser.parse_args()
    if args.command == "codex":
        return run_codex(args.prompt, args.context, args.review, args.timeout)
    if args.command == "check":
        error = check(args.context, args.review)
        if error:
            print(error, file=sys.stderr)
        return 1 if error else 0
    ledger(args.review, args.start)
    return 0


if __name__ == "__main__":
    sys.exit(main())
