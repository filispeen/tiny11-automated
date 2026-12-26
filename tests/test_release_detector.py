"""Unit tests for the UUP dump release detector."""

import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "scripts"))

import release_detector as rd


SAMPLE_BUILDS = {
    "1": {
        "title": "Cumulative Update for Windows 11, version 26H2 (26300.9999)",
        "build": "26300.9999",
        "arch": "amd64",
        "created": 2000000000,
        "uuid": "cu-uuid-should-be-skipped",
    },
    "2": {
        "title": "Windows 11, version 26H2 (26300.10251)",
        "build": "26300.10251",
        "arch": "amd64",
        "created": 1796927632,
        "uuid": "6ca8c4f0-8237-44fb-bbf3-e932989ebd1f",
    },
    "3": {
        "title": "Windows 11, version 26H2 (26300.10248)",
        "build": "26300.10248",
        "arch": "amd64",
        "created": 1796752808,
        "uuid": "e3486175-25f5-40c9-bd6b-c9c8a0b44356",
    },
    "4": {
        "title": "Windows 11, version 26H2 (26300.10300)",
        "build": "26300.10300",
        "arch": "arm64",
        "created": 1797000000,
        "uuid": "arm64-uuid",
    },
}


def test_select_latest_release_filters_cu_and_arch():
    rel = rd.select_latest_release(SAMPLE_BUILDS, version="26H2", arch="amd64")
    assert rel is not None
    assert rel.uup_uuid == "6ca8c4f0-8237-44fb-bbf3-e932989ebd1f"
    assert rel.build_number == "26300.10251"
    assert rel.version == "26H2"
    assert rel.architecture == "amd64"


def test_detector_tracks_and_deduplicates(tmp_path, monkeypatch):
    tracking = tmp_path / "tracked.json"
    monkeypatch.setattr(rd, "query_uup_listid", lambda search, **kw: SAMPLE_BUILDS)

    det = rd.ReleaseDetector(tracking_file=str(tracking), versions=["26H2"])
    first = det.detect_new_releases(force=False)
    assert len(first) == 1
    assert first[0].uup_uuid == "6ca8c4f0-8237-44fb-bbf3-e932989ebd1f"

    data = json.loads(tracking.read_text(encoding="utf-8"))
    assert len(data["builds"]) == 1

    second = det.detect_new_releases(force=False)
    assert second == []

    forced = det.detect_new_releases(force=True)
    assert len(forced) == 1
