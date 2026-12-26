#!/usr/bin/env python3
"""Compile the simulator-only syscall interposer and patch an .xctestrun copy."""
import argparse
import hashlib
import os
import pathlib
import plistlib
import subprocess
import sys


def patch_xctestrun_plist(data: dict, dylib_path: str) -> dict:
    """Append `dylib_path` to DYLD_INSERT_LIBRARIES in v1 or v2 xctestrun plists."""
    def append_env(env: dict) -> None:
        current = env.get("DYLD_INSERT_LIBRARIES", "")
        parts = [p for p in current.split(":") if p]
        if dylib_path not in parts:
            parts.append(dylib_path)
            env["DYLD_INSERT_LIBRARIES"] = ":".join(parts)

    def patch_target(target: dict) -> None:
        patched = False
        for key in ("TestingEnvironmentVariables", "EnvironmentVariables"):
            if key in target and isinstance(target[key], dict):
                append_env(target[key])
                patched = True
        if not patched:
            target["TestingEnvironmentVariables"] = {"DYLD_INSERT_LIBRARIES": dylib_path}

    # Format version 2: TestConfigurations -> TestTargets
    configs = data.get("TestConfigurations")
    if isinstance(configs, list):
        for cfg in configs:
            if isinstance(cfg, dict):
                for target in cfg.get("TestTargets", []):
                    if isinstance(target, dict):
                        patch_target(target)
        return data

    # Format version 1: top-level target dictionaries
    for key, value in data.items():
        if key == "__xctestrun_metadata__" or not isinstance(value, dict):
            continue
        if any(k in value for k in ("TestHostPath", "TestBundlePath", "TestingEnvironmentVariables", "EnvironmentVariables")):
            patch_target(value)
    return data


def build_interposer_dylib(source_path: pathlib.Path, cache_dir: pathlib.Path) -> pathlib.Path:
    sdk = subprocess.check_output(["xcrun", "--sdk", "iphonesimulator", "--show-sdk-path"], text=True).strip()
    arch = os.uname().machine
    compile_flags = [
        "-shared", "-O2",
        "-arch", arch,
        "-isysroot", sdk,
        "-mios-simulator-version-min=17.0",
    ]
    digest_input = source_path.read_bytes() + "\0".join(compile_flags).encode()
    digest = hashlib.sha256(digest_input).hexdigest()[:16]
    cache_dir.mkdir(parents=True, exist_ok=True)
    dylib = cache_dir / f"wn-sim-fasttest-{arch}-{digest}.dylib"
    if dylib.is_file():
        return dylib
    tmp_dylib = cache_dir / f".tmp-{os.getpid()}-{dylib.name}"
    try:
        subprocess.run(
            ["clang", *compile_flags, str(source_path), "-o", str(tmp_dylib)],
            check=True,
        )
        subprocess.run(["codesign", "-s", "-", "--force", str(tmp_dylib)], check=True, stderr=subprocess.DEVNULL)
        os.replace(tmp_dylib, dylib)
    finally:
        if tmp_dylib.exists():
            tmp_dylib.unlink()
    return dylib


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("input_xctestrun", type=pathlib.Path)
    parser.add_argument("output_xctestrun", type=pathlib.Path)
    args = parser.parse_args(argv)

    repo_root = pathlib.Path(__file__).resolve().parents[1]
    source = repo_root / "scripts/lib/wn-sim-fasttest.c"
    cache_root = pathlib.Path(os.environ.get("XDG_CACHE_HOME", os.path.expanduser("~/Library/Caches")))
    dylib = build_interposer_dylib(source, cache_root / "whitenoise-ios/fasttest")

    with args.input_xctestrun.open("rb") as f:
        plist_data = plistlib.load(f)
    patch_xctestrun_plist(plist_data, str(dylib))
    with args.output_xctestrun.open("wb") as f:
        plistlib.dump(plist_data, f)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
