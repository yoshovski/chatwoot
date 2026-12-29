"""Read-only comparison of authorized, metadata-only Rails and Dify JSON exports.

No API client. Exports must use a shared account/assistant/dataset/document key.
Only counts and mismatched keys are returned. Text and source URLs are never read.
"""

import argparse
import json
from collections import Counter
from datetime import datetime
from pathlib import Path

KEY = ("account_id", "assistant_id", "dataset_id", "document_id")


def identity(value):
    if type(value) not in (int, str) or not str(value).strip():
        raise ValueError("Invalid scoped document identity")
    return str(value).strip()


def index(rows, *, remote):
    if not isinstance(rows, list):
        raise ValueError("Expected a JSON array")
    result = {}
    flags = ("enabled", "archived") if remote else ("eligible",)
    fields = {*KEY, *flags, "fingerprint", "updated_at"}
    if remote:
        fields.add("indexing_status")
    for item in rows:
        if not isinstance(item, dict) or item.keys() - fields:
            raise ValueError("Expected metadata-only rows")
        key = tuple(identity(item.get(field)) for field in KEY)
        if key in result:
            raise ValueError("Duplicate scoped document identity")
        if any(type(item.get(field)) is not bool for field in flags):
            raise ValueError("Expected boolean eligibility flags")
        if remote and not str(item.get("indexing_status") or "").strip():
            raise ValueError("Missing indexing state")
        for field in ("fingerprint", "updated_at", "indexing_status"):
            if item.get(field) is not None and not isinstance(item[field], str):
                raise ValueError("Invalid metadata type")
        result[key] = item
    return result


def same_time(left, right):
    if left is None and right is None:
        return True
    if not left or not right:
        return False
    try:
        times = [datetime.fromisoformat(value.replace("Z", "+00:00")) for value in (left, right)]
    except ValueError:
        return False
    return all(value.tzinfo for value in times) and times[0] == times[1]


def compare(rails, dify, *, counts_only=False):
    local, remote = index(rails, remote=False), index(dify, remote=True)
    counts, review = Counter(), []
    for key in sorted(local.keys() | remote.keys()):
        left, right = local.get(key), remote.get(key)
        eligible = left is not None and left.get("eligible") is True
        available = (
            right is not None
            and right.get("enabled") is True
            and right.get("archived") is False
            and right.get("indexing_status") == "completed"
        )
        if eligible and not available:
            status = "missing_remote" if right is None else "unavailable_remote"
        elif not eligible and available:
            status = "unexpected_remote"
        elif not eligible:
            status = "excluded"
        elif any(not (row.get("fingerprint") or "").strip() for row in (left, right)):
            status = "unverified_revision"
        elif left["fingerprint"] != right["fingerprint"]:
            status = "revision_mismatch"
        elif not same_time(left.get("updated_at"), right.get("updated_at")):
            status = "timestamp_review"
        else:
            status = "aligned"
        counts[status] += 1
        if not counts_only and status not in {"aligned", "excluded"}:
            review.append({**dict(zip(KEY, key, strict=True)), "status": status})
    if counts_only:
        return {"counts": dict(counts)}
    return {"counts": dict(counts), "review": review}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("rails", type=Path)
    parser.add_argument("dify", type=Path)
    parser.add_argument("--counts-only", action="store_true", help="Omit scoped identifiers")
    args = parser.parse_args()
    try:
        result = compare(
            json.loads(args.rails.read_text()),
            json.loads(args.dify.read_text()),
            counts_only=args.counts_only,
        )
    except (OSError, ValueError):
        parser.error("Invalid or unreadable metadata export. Check schema, flags and scoped IDs.")
    print(json.dumps(result, indent=2))
