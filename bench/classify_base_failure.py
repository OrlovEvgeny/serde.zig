"""Recognize the two removed stdlib APIs on a pre-0.18 baseline. Fail closed."""
import json
import pathlib
import re
import sys


def classify(channel, version, log):
    if channel != "master" or not version.startswith("0.18.0-dev."):
        return None
    errors = [line for line in log.splitlines() if re.search(r"(?:^|: )error:", line)]
    known = [
        r"src/core/deserialize\.zig:\d+:\d+: error: missing struct field: metadata",
        r"src/helpers/streaming\.zig:\d+:\d+: error: root source file struct 'std' has no member named 'ArrayListUnmanaged'",
        r"error: 2 compilation errors",
    ]
    # Each expected diagnostic must occur exactly once, with no extras.
    if len(errors) == len(known) and all(
        sum(1 for line in errors if re.fullmatch(pattern, line)) == 1 for pattern in known
    ):
        return [e for e in errors if not e.startswith("error:")]
    return None


if __name__ == "__main__":
    channel, version, base, log_path = sys.argv[1:]
    diagnostics = classify(channel, version, pathlib.Path(log_path).read_text())
    if not diagnostics:
        sys.exit("Unexpected baseline failure; see build output above")
    print(json.dumps({"status": "incompatible_base", "base_sha": base, "zig": version,
                      "diagnostics": diagnostics}, indent=2))
