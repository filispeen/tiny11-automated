#!/usr/bin/env python3
"""Windows 11 UUP dump release detector and build resolver.

Queries https://api.uupdump.net/listid.php directly (no Playwright/browser needed)
to detect new Windows 11 Feature Updates for scheduled runs or resolve a single
build UUID for manual controller runs.
"""

from __future__ import annotations

import argparse
import json
import logging
import re
import sys
import time
from dataclasses import asdict, dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Dict, List, Optional

import requests

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s - %(levelname)s - %(message)s",
)
logger = logging.getLogger(__name__)

UUP_API_BASE = "https://api.uupdump.net"
USER_AGENT = "tiny11-automated/2.0 (+https://github.com/filispeen/tiny11-automated)"
DEFAULT_VERSIONS = ["24H2", "25H2", "26H2"]
EXCLUDE_TITLE_RE = re.compile(
    r"Cumulative Update|Dynamic Update|Server|Insider Preview.*Canary",
    re.IGNORECASE,
)


@dataclass
class UupRelease:
    build_id: str
    uup_uuid: str
    build_number: str
    version: str
    title: str
    detected_date: str
    architecture: str = "amd64"
    channel: str = "retail"
    language: str = "en-us"
    created: int = 0


def query_uup_listid(
    search: str,
    timeout: int = 30,
    max_attempts: int = 5,
) -> Dict[str, dict]:
    """Call api.uupdump.net/listid.php with exponential backoff on 429/5xx."""
    url = f"{UUP_API_BASE}/listid.php"
    params = {"search": search, "sortByDate": "1"}
    headers = {"User-Agent": USER_AGENT}

    for attempt in range(1, max_attempts + 1):
        try:
            resp = requests.get(url, params=params, headers=headers, timeout=timeout)
            if resp.status_code == 429 or resp.status_code >= 500:
                raise requests.HTTPError(
                    f"HTTP {resp.status_code}: {resp.text[:200]}", response=resp
                )
            resp.raise_for_status()
            payload = resp.json()
            if "error" in payload:
                raise RuntimeError(f"UUP API error: {payload['error']}")
            builds = payload.get("response", {}).get("builds", {})
            if isinstance(builds, dict):
                return builds
            return {}
        except Exception as exc:
            if attempt == max_attempts:
                raise RuntimeError(
                    f"UUP listid.php failed after {max_attempts} attempts: {exc}"
                ) from exc
            delay = min(60, (2**attempt) * 2)
            logger.warning(
                "UUP API attempt %d/%d failed (%s). Retrying in %ds...",
                attempt,
                max_attempts,
                exc,
                delay,
            )
            time.sleep(delay)
    return {}


def select_latest_release(
    builds: Dict[str, dict],
    version: str,
    arch: str = "amd64",
    language: str = "en-us",
) -> Optional[UupRelease]:
    """Pick the newest Feature Update build matching version and architecture."""
    ver_re = re.compile(re.escape(version), re.IGNORECASE)
    candidates: List[dict] = []

    for entry in builds.values():
        if not isinstance(entry, dict):
            continue
        if str(entry.get("arch", "")).lower() != arch.lower():
            continue
        title = str(entry.get("title", ""))
        if "windows 11" not in title.lower():
            continue
        if not ver_re.search(title):
            continue
        if EXCLUDE_TITLE_RE.search(title):
            continue
        if not entry.get("uuid") or not entry.get("build"):
            continue
        candidates.append(entry)

    if not candidates:
        return None

    candidates.sort(key=lambda item: int(item.get("created", 0)), reverse=True)
    top = candidates[0]
    title = str(top["title"])
    channel = "insider" if "insider" in title.lower() else "retail"
    build_number = str(top["build"])

    return UupRelease(
        build_id=f"{version}-{build_number}-{arch}",
        uup_uuid=str(top["uuid"]),
        build_number=build_number,
        version=version,
        title=title,
        detected_date=datetime.now(timezone.utc).isoformat(),
        architecture=arch,
        channel=channel,
        language=language,
        created=int(top.get("created", 0)),
    )


def resolve_latest_for_version(
    version: str,
    arch: str = "amd64",
    language: str = "en-us",
) -> Optional[UupRelease]:
    builds = query_uup_listid(f"Windows 11 {version} {arch}")
    return select_latest_release(builds, version=version, arch=arch, language=language)


class ReleaseDetector:
    """Tracks discovered Windows 11 UUP builds in tracked_releases.json."""

    def __init__(
        self,
        tracking_file: str = "tracked_releases.json",
        versions: Optional[List[str]] = None,
        arch: str = "amd64",
        language: str = "en-us",
    ):
        self.tracking_file = Path(tracking_file)
        self.versions = versions or list(DEFAULT_VERSIONS)
        self.arch = arch
        self.language = language
        self.tracked_data = self._load_tracked()

    def _load_tracked(self) -> dict:
        if self.tracking_file.exists():
            try:
                data = json.loads(self.tracking_file.read_text(encoding="utf-8"))
                if isinstance(data, dict) and isinstance(data.get("builds"), dict):
                    return data
            except Exception as exc:
                logger.warning("Could not parse %s: %s", self.tracking_file, exc)
        return {
            "builds": {},
            "last_check": None,
            "check_count": 0,
            "metadata": {"version": "2.0.0", "source": "uupdump"},
        }

    def _save_tracked(self) -> None:
        self.tracked_data["last_check"] = datetime.now(timezone.utc).isoformat()
        self.tracked_data["check_count"] = int(self.tracked_data.get("check_count", 0)) + 1
        self.tracking_file.write_text(
            json.dumps(self.tracked_data, indent=2, ensure_ascii=False) + "\n",
            encoding="utf-8",
        )

    def _is_known(self, release: UupRelease) -> bool:
        builds = self.tracked_data.get("builds", {})
        if release.build_id in builds or release.uup_uuid in builds:
            return True
        for existing in builds.values():
            if not isinstance(existing, dict):
                continue
            if existing.get("uup_uuid") == release.uup_uuid:
                return True
            if (
                existing.get("version") == release.version
                and existing.get("build_number") == release.build_number
                and existing.get("architecture", "amd64") == release.architecture
            ):
                return True
        return False

    def detect_new_releases(self, force: bool = False) -> List[UupRelease]:
        new_releases: List[UupRelease] = []
        for version in self.versions:
            logger.info("Checking UUP dump for Windows 11 %s (%s)...", version, self.arch)
            try:
                rel = resolve_latest_for_version(
                    version=version, arch=self.arch, language=self.language
                )
            except Exception as exc:
                logger.error("Failed checking version %s: %s", version, exc)
                continue

            if not rel:
                logger.info("No matching build found for %s", version)
                continue

            if force or not self._is_known(rel):
                logger.info(
                    "Detected release: %s (build=%s, uuid=%s)",
                    rel.title,
                    rel.build_number,
                    rel.uup_uuid,
                )
                new_releases.append(rel)
                self.tracked_data["builds"][rel.build_id] = asdict(rel)
            else:
                logger.info(
                    "Already tracked: %s (build=%s)", rel.version, rel.build_number
                )

        self._save_tracked()
        return new_releases


def main() -> int:
    parser = argparse.ArgumentParser(description="Tiny11 UUP release detector & resolver")
    parser.add_argument("--tracking-file", default="tracked_releases.json")
    parser.add_argument("--versions", default=",".join(DEFAULT_VERSIONS))
    parser.add_argument("--arch", default="amd64")
    parser.add_argument("--language", default="en-us")
    parser.add_argument("--force", action="store_true")
    parser.add_argument("--output", default="", help="Write key=value outputs for GitHub Actions")
    parser.add_argument(
        "--resolve-single",
        action="store_true",
        help="Resolve a single version (--version) and print JSON to stdout",
    )
    parser.add_argument("--version", default="26H2", help="Target version for --resolve-single")
    args = parser.parse_args()

    if args.resolve_single:
        rel = resolve_latest_for_version(
            version=args.version, arch=args.arch, language=args.language
        )
        if not rel:
            logger.error("No UUP build found for Windows 11 %s (%s)", args.version, args.arch)
            return 1
        print(json.dumps(asdict(rel)))
        return 0

    versions = [v.strip() for v in args.versions.split(",") if v.strip()]
    detector = ReleaseDetector(
        tracking_file=args.tracking_file,
        versions=versions,
        arch=args.arch,
        language=args.language,
    )
    new_releases = detector.detect_new_releases(force=args.force)

    releases_dicts = [asdict(r) for r in new_releases]
    has_new = "true" if new_releases else "false"
    output_lines = [
        f"has_new={has_new}",
        f"new_releases={json.dumps(releases_dicts, separators=(',', ':'))}",
    ]

    if args.output:
        Path(args.output).write_text("\n".join(output_lines) + "\n", encoding="utf-8")
    else:
        print("\n".join(output_lines))
    return 0


if __name__ == "__main__":
    sys.exit(main())