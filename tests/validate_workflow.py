#!/usr/bin/env python3
"""Static YAML & expression validation for the unified UUP controller and composite actions."""

from __future__ import annotations

import re
import sys
from pathlib import Path

import yaml

REPO_ROOT = Path(__file__).resolve().parent.parent
CONTROLLER = REPO_ROOT / ".github" / "workflows" / "windows-builder.yml"
FETCH_ACTION = REPO_ROOT / ".github" / "actions" / "fetch-source" / "action.yml"
BUILD_ACTION = REPO_ROOT / ".github" / "actions" / "build-windows" / "action.yml"


def load_yaml(path: Path) -> dict:
    with open(path, encoding="utf-8") as fh:
        return yaml.safe_load(fh)


def check_inputs_used(path: Path, declared: set[str], pattern: str) -> list[str]:
    text = path.read_text(encoding="utf-8")
    errors = []
    for ref in sorted(set(re.findall(pattern, text))):
        if ref not in declared:
            errors.append(f"{path.relative_to(REPO_ROOT)}: references undeclared input '{ref}'")
    return errors


def main() -> int:
    problems: list[str] = []

    for p in (CONTROLLER, FETCH_ACTION, BUILD_ACTION):
        if not p.exists():
            problems.append(f"Missing required file: {p.relative_to(REPO_ROOT)}")
            continue
        try:
            doc = load_yaml(p)
        except Exception as exc:
            problems.append(f"Invalid YAML in {p.relative_to(REPO_ROOT)}: {exc}")
            continue
        if not isinstance(doc, dict):
            problems.append(f"Expected mapping in {p.relative_to(REPO_ROOT)}")

    if problems:
        for err in problems:
            print(f"[FAIL] {err}")
        return 1

    ctrl = load_yaml(CONTROLLER)
    on_block = ctrl.get("on") or ctrl.get(True) or {}
    ctrl_inputs = set((on_block.get("workflow_dispatch") or {}).get("inputs") or {})
    if len(ctrl_inputs) > 25:
        problems.append(f"windows-builder.yml has {len(ctrl_inputs)} workflow_dispatch inputs (GitHub limit is 25)")

    problems.extend(
        check_inputs_used(CONTROLLER, ctrl_inputs, r"github\.event\.inputs\.([A-Za-z0-9_-]+)")
    )

    for action_path in (FETCH_ACTION, BUILD_ACTION):
        action_doc = load_yaml(action_path)
        action_inputs = set((action_doc.get("inputs") or {}).keys())
        problems.extend(
            check_inputs_used(action_path, action_inputs, r"inputs\.([A-Za-z0-9_-]+)")
        )

    if problems:
        for err in problems:
            print(f"[FAIL] {err}")
        return 1

    print(f"[ok] windows-builder.yml ({len(ctrl_inputs)}/25 inputs), fetch-source, and build-windows validated.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
