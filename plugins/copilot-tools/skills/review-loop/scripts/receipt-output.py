#!/usr/bin/env python3
"""Bound the CI description text that ci-gate.sh emits.

`ci-legacy <budget>` reads a JSON array on stdin and cuts each `description` longer than <budget>
UTF-8 bytes, appending the original byte count and SHA-256 digest of the cut text.
"""

import hashlib
import json
import sys


def digest(data):
    return "sha256:" + hashlib.sha256(data).hexdigest()


def main():
    if sys.argv[1] != "ci-legacy":
        raise ValueError("unknown operation")
    values = json.load(sys.stdin)
    budget = int(sys.argv[2])
    for value in values:
        description = value.get("description")
        if isinstance(description, str):
            raw = description.encode("utf-8")
            if len(raw) > budget:
                value["description"] = (
                    raw[:budget].decode("utf-8", errors="ignore")
                    + f"[truncated bytes={len(raw)} digest={digest(raw)}]"
                )
    print(json.dumps(values, ensure_ascii=False, separators=(",", ":")))


if __name__ == "__main__":
    main()
