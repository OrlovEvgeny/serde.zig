#!/usr/bin/env python3
"""Run with `mise exec -- python3 test/check_compile_errors.py`."""
import pathlib
import subprocess

root = pathlib.Path(__file__).resolve().parent.parent
version = subprocess.check_output(["zig", "version"], text=True).strip()
compat = "compat.zig" if version.startswith("0.15.") else "compat_0_16.zig"
for fixture, expected in (("flatten_collision.zig", "Ambiguous serde field name"),
                          ("alias_collision.zig", "Ambiguous serde alias"),
                          ("missing_container_end.zig", "missing serde method end"),
                          ("missing_seq_access.zig", "missing serde method deserializeSeqAccess"),
                          ("wrong_container_end.zig", "expected an error union with payload void"),
                          ("undeclared_method_error.zig", "returned error Undeclared is missing from Error"),
                          ("unrestricted_method_errors.zig", "returned errors exceed the declared Error set"),
                          ("wrong_owned_string.zig", "deserializeStringOwned: expected an error union with payload []u8"),
                          ("undeclared_owned_string_error.zig", "deserializeStringOwned: returned error Undeclared is missing from Error"),
                          ("missing_replay.zig", "union replay requires serde_protocol.checkpoint"),
                          ("duplicate_serde_options.zig", "declares both serde_options and legacy serde")):
    result = subprocess.run([
        "zig", "build-exe", "-fno-emit-bin", "--dep", "serde",
        f"-Mroot={root / 'test' / 'compile_errors' / fixture}",
        "--dep", "compat", f"-Mserde={root / 'src/root.zig'}",
        f"-Mcompat={root / 'src' / compat}",
    ], capture_output=True, text=True)
    if result.returncode == 0 or expected not in result.stderr:
        raise SystemExit(f"{fixture}: wrong result\n{result.stderr}")
    print(f"{fixture}: rejected as expected ({version})")
