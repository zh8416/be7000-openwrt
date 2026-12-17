#!/usr/bin/env python3
"""Resolve package names to preset APK sources with base-feed priority.

The workflow only needs package names. This script reads config/custom-sources.json,
checks the baseline manifest, and emits argv rows for custom-package.py.

Rules:
  * A package already present in the baseline manifest keeps the base source
    unless its mapping explicitly sets override_base to true.
  * A package missing from the baseline is taken from the profile's default
    sources, or from its explicit mapping.
  * SOURCES_OVERRIDE (or legacy SOURCES) disables base priority and uses the
    supplied sources for all requested packages.
"""
import argparse
import json
import os
import re
import sys
from pathlib import Path


class ResolveError(Exception):
    pass


def require(condition, message):
    if not condition:
        raise ResolveError(message)


def split_items(value):
    """Split a form input into items.

    GitHub's workflow_dispatch string input is a single-line box even when the
    help text says "one per line", so accept every common separator: newline,
    space, comma and semicolon (ASCII and full-width).
    """
    return [part for part in re.split(r"[\s,，;；]+", value or "") if part]


def env_items(name):
    return split_items(os.environ.get(name, ""))


def normalise_source(spec):
    spec = spec.strip()
    require(bool(spec), "empty source entry")
    if spec.startswith("http://") or spec.startswith("https://"):
        require(spec.endswith(".apk"), f"direct URL must end with .apk: {spec}")
        return ("url", spec)
    repo, sep, tag = spec.partition("@")
    parts = repo.split("/")
    require(len(parts) == 2 and all(parts), f"invalid repo source: {spec}")
    require(not sep or bool(tag), f"empty tag in source: {spec}")
    return ("repo", repo + (("@" + tag) if sep else ""))


def load_base_manifest(path):
    require(path.is_file(), f"base manifest not found: {path}")
    names = set()
    for raw in path.read_text(encoding="utf-8", errors="replace").splitlines():
        match = re.match(r"^(\S+)\s+-\s+\S", raw.strip())
        if match:
            names.add(match.group(1))
    require(bool(names), f"no package names parsed from {path}")
    return names


def write_lines(path, rows):
    if path is None:
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("".join(row + "\n" for row in rows), encoding="utf-8")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--config", type=Path, default=Path("config/custom-sources.json"))
    parser.add_argument("--profile", default="default")
    parser.add_argument("--manifest", type=Path, help="override the profile base manifest")
    parser.add_argument("--out-args", type=Path, required=True)
    parser.add_argument("--out-kit", type=Path, required=True)
    parser.add_argument("--out-report", type=Path)
    args = parser.parse_args()

    try:
        packages = env_items("PACKAGES")
        require(bool(packages), "PACKAGES is empty")
        require(args.config.is_file(), f"config not found: {args.config}")

        config = json.loads(args.config.read_text(encoding="utf-8"))
        require(config.get("version") == 1, "unsupported custom-sources config version")
        profiles = config.get("profiles") or {}
        require(args.profile in profiles, f"unknown source profile: {args.profile}")
        profile = profiles[args.profile] or {}

        manifest = args.manifest or Path(profile.get("base_manifest") or "")
        require(str(manifest), f"profile {args.profile} has no base_manifest")
        base_names = load_base_manifest(manifest)

        arg_rows = []
        source_keys = set()
        selected_packages = set()
        report = []

        def add_source(kind, value):
            key = (kind, value)
            if key in source_keys:
                return
            source_keys.add(key)
            arg_rows.append(f"--{kind}\t{value}")

        def add_package(name):
            if name in selected_packages:
                return
            selected_packages.add(name)
            arg_rows.append(f"--exact-package\t{name}")

        override_sources = env_items("SOURCES_OVERRIDE") or env_items("SOURCES")
        if override_sources:
            report.append("manual source override: base-feed priority disabled")
            for spec in override_sources:
                add_source(*normalise_source(spec))
            for name in packages:
                add_package(name)
            for kind, value in sorted(source_keys):
                report.append(f"source: {kind} {value}")
        else:
            profile_sources = [
                normalise_source(spec) for spec in (profile.get("repos") or [])
            ]
            profile_sources += [
                normalise_source(spec) for spec in (profile.get("urls") or [])
            ]
            mapping = profile.get("packages") or {}

            for name in packages:
                entry = mapping.get(name) or {}
                explicit = []
                if entry.get("url"):
                    explicit.append(normalise_source(entry["url"]))
                if entry.get("source"):
                    explicit.append(normalise_source(entry["source"]))
                require(
                    len(explicit) <= 1,
                    f"{name}: use either source or url, not both",
                )
                override_base = bool(entry.get("override_base", False))
                in_base = name in base_names

                if in_base and not override_base:
                    report.append(
                        f"{name}: base source kept (present in baseline manifest)"
                    )
                    continue

                chosen = explicit or profile_sources
                require(
                    bool(chosen),
                    f"{name}: not in baseline and no source in profile {args.profile}",
                )
                for kind, value in chosen:
                    add_source(kind, value)
                add_package(name)
                if in_base:
                    report.append(
                        f"{name}: base overridden by {chosen[0][0]} {chosen[0][1]}"
                    )
                else:
                    report.append(
                        f"{name}: custom source {chosen[0][0]} {chosen[0][1]}"
                    )

        write_lines(args.out_args, arg_rows)
        write_lines(args.out_kit, packages)
        write_lines(args.out_report, report)

        print(f"profile: {args.profile}")
        print(f"packages: {', '.join(packages)}")
        print(f"custom sources: {len(source_keys)}")
        print(f"custom packages to repack: {len(selected_packages)}")
        for line in report:
            print("  " + line)
    except (ResolveError, OSError, ValueError, json.JSONDecodeError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
