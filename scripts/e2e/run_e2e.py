"""Single-command E2E test runner for FreeFuse Mac (stdlib unittest only)."""

from __future__ import annotations

import argparse
import importlib
import importlib.util
import json
import os
import sys
import time
import unittest
import uuid
from collections import Counter
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

_E2E_DIR = Path(__file__).resolve().parent
if str(_E2E_DIR) not in sys.path:
    sys.path.insert(0, str(_E2E_DIR))

from core.config import VALID_SCOPE_FILTERS, check_binary_freshness, get_config


def _iter_test_files(start_dir: Path) -> list[Path]:
    """Walk start_dir like unittest.TestLoader.discover without instantiating tests."""
    if not start_dir.exists():
        return []
    found: list[Path] = []
    for dirpath, dirnames, filenames in os.walk(start_dir):
        cur = Path(dirpath)
        if cur != start_dir and not (cur / "__init__.py").exists():
            dirnames[:] = []
            continue
        dirnames[:] = sorted(
            d for d in dirnames if d != "__pycache__" and not d.startswith(".") and (cur / d / "__init__.py").exists()
        )
        for fn in sorted(filenames):
            if fn.startswith("test_") and fn.endswith(".py"):
                found.append(cur / fn)
    return found


def _method_metadata(
    cls: type[unittest.TestCase],
    method_name: str,
    *,
    logical_module: str | None = None,
) -> dict[str, str]:
    method = getattr(cls, method_name, None) if method_name else None
    mod = logical_module or cls.__module__
    e2e_meta = getattr(method, "_e2e_meta", None) or {}
    default_tier = "redlines" if "redlines" in mod else ("selftest" if "selftest" in mod else "1")
    default_feat = "RL" if "redlines" in mod else "UNKNOWN"
    tier = e2e_meta.get("tier") or getattr(method, "__e2e_tier__", default_tier)
    feature = e2e_meta.get("feature") or getattr(method, "__e2e_feature__", default_feat)
    scope = e2e_meta.get("scope") or getattr(method, "__e2e_scope__", "non-av")
    case_id = e2e_meta.get("case_id") or getattr(method, "__e2e_id__", None) or method_name
    description = e2e_meta.get("description") or getattr(method, "__e2e_description__", None) or ""
    test_id = f"{mod}.{cls.__qualname__}.{method_name}" if method_name else f"{mod}.{cls.__qualname__}"
    return {
        "test_id": test_id,
        "test_name": method_name or test_id,
        "case_id": str(case_id),
        "tier": str(tier),
        "feature": str(feature),
        "scope": str(scope),
        "description": str(description),
    }


def _case_metadata(case: unittest.TestCase) -> dict[str, str]:
    method_name = getattr(case, "_testMethodName", "")
    return _method_metadata(type(case), method_name)


def discover_case_entries(
    start_dir: Path,
    top_level_dir: Path,
) -> list[tuple[type[unittest.TestCase], str, dict[str, str]]]:
    """Discover (TestCaseClass, method_name, metadata) without instantiating TestCase objects."""
    loader = unittest.TestLoader()
    entries: list[tuple[type[unittest.TestCase], str, dict[str, str]]] = []
    use_native_import = top_level_dir.resolve() == _E2E_DIR

    for py_file in _iter_test_files(start_dir):
        rel_mod = ".".join(py_file.relative_to(top_level_dir).with_suffix("").parts)
        if use_native_import:
            mod = importlib.import_module(rel_mod)
        else:
            sandbox_mod_name = f"_e2e_discover_{uuid.uuid4().hex}_{rel_mod}"
            spec = importlib.util.spec_from_file_location(sandbox_mod_name, py_file)
            if spec is None or spec.loader is None:
                raise ImportError(f"Cannot load test module from {py_file}")
            mod = importlib.util.module_from_spec(spec)
            sys.modules[sandbox_mod_name] = mod
            try:
                spec.loader.exec_module(mod)
            except Exception:
                sys.modules.pop(sandbox_mod_name, None)
                raise

        for obj in list(vars(mod).values()):
            if (
                isinstance(obj, type)
                and issubclass(obj, unittest.TestCase)
                and obj is not unittest.TestCase
                and obj.__module__ == mod.__name__
            ):
                for method_name in loader.getTestCaseNames(obj):
                    meta = _method_metadata(obj, method_name, logical_module=rel_mod)
                    entries.append((obj, method_name, meta))
    return entries


def filter_case_entries(
    entries: list[tuple[type[unittest.TestCase], str, dict[str, str]]],
    *,
    selftest: bool,
    tier: str,
    features: set[str],
    scope: str,
) -> list[tuple[type[unittest.TestCase], str, dict[str, str]]]:
    selected: list[tuple[type[unittest.TestCase], str, dict[str, str]]] = []
    for cls, method_name, meta in entries:
        if not selftest and tier != "all" and meta["tier"] != tier:
            continue
        if features and meta["feature"].upper() not in features:
            continue
        if scope != "all" and meta["scope"] != scope:
            continue
        selected.append((cls, method_name, meta))
    return selected


def summarize_case_entries(
    entries: list[tuple[type[unittest.TestCase], str, dict[str, str]]],
) -> dict[str, dict[str, int]]:
    by_tier: Counter[str] = Counter()
    by_feature: Counter[str] = Counter()
    by_scope: Counter[str] = Counter()
    for _, _, meta in entries:
        by_tier[meta["tier"]] += 1
        by_feature[meta["feature"]] += 1
        by_scope[meta["scope"]] += 1
    return {
        "by_tier": dict(sorted(by_tier.items())),
        "by_feature": dict(sorted(by_feature.items())),
        "by_scope": dict(sorted(by_scope.items())),
    }


class E2ETestResult(unittest.TestResult):
    """Structured TestResult collecting per-case timings, statuses, and diagnostics."""

    def __init__(self, *, verbose: bool = False) -> None:
        super().__init__()
        self.verbose = verbose
        self.records: list[dict[str, Any]] = []
        self._starts: dict[str, float] = {}
        self._subtest_failures: dict[str, list[tuple[str, str]]] = {}

    def startTest(self, test: unittest.TestCase) -> None:
        super().startTest(test)
        self._starts[test.id()] = time.monotonic()

    def _finish_record(self, test: unittest.TestCase, status: str, detail: str = "") -> None:
        dt = time.monotonic() - self._starts.pop(test.id(), time.monotonic())
        meta = _case_metadata(test)
        tier_tag = f"TIER{meta['tier']}" if meta["tier"].isdigit() else meta["tier"].upper()
        rec = {
            "id": meta["case_id"],
            "test_id": meta["test_id"],
            "test_name": meta["test_name"],
            "feature": meta["feature"],
            "tier": meta["tier"],
            "scope": meta["scope"],
            "status": status,
            "duration_s": round(dt, 4),
            "detail": detail.strip(),
        }
        self.records.append(rec)
        print(
            f"[{tier_tag}][{meta['feature']}][{meta['scope']}] {meta['test_name']} ... {status} ({dt:.2f}s)",
            flush=True,
        )
        if detail.strip() and (status in {"FAIL", "ERROR"} or self.verbose):
            for ln in detail.strip().splitlines():
                print(f"    {ln}", flush=True)

    def addSuccess(self, test: unittest.TestCase) -> None:
        super().addSuccess(test)
        self._finish_record(test, "PASS")

    def addFailure(self, test: unittest.TestCase, err: Any) -> None:
        super().addFailure(test, err)
        detail = self._exc_info_to_string(err, test)
        self._finish_record(test, "FAIL", detail)

    def addError(self, test: unittest.TestCase, err: Any) -> None:
        super().addError(test, err)
        detail = self._exc_info_to_string(err, test)
        self._finish_record(test, "ERROR", detail)

    def addSubTest(self, test: unittest.TestCase, subtest: unittest.TestCase, err: Any) -> None:
        super().addSubTest(test, subtest, err)
        if err is not None:
            status = "FAIL" if issubclass(err[0], test.failureException) else "ERROR"
            self._subtest_failures.setdefault(test.id(), []).append((status, self._exc_info_to_string(err, subtest)))

    def stopTest(self, test: unittest.TestCase) -> None:
        failures = self._subtest_failures.pop(test.id(), [])
        if failures and test.id() in self._starts:
            status = "ERROR" if any(level == "ERROR" for level, _ in failures) else "FAIL"
            self._finish_record(test, status, "\n".join(detail for _, detail in failures))
        super().stopTest(test)

    def addSkip(self, test: unittest.TestCase, reason: str) -> None:
        super().addSkip(test, reason)
        self._finish_record(test, "SKIP", reason)

    def counts(self) -> dict[str, int]:
        c = {"total": len(self.records), "pass": 0, "fail": 0, "error": 0, "skip": 0}
        for r in self.records:
            st = r["status"].lower()
            if st in c:
                c[st] += 1
        return c


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="FreeFuse Mac E2E Test Runner")
    parser.add_argument(
        "--tier",
        choices=["1", "2", "3", "4", "redlines", "all"],
        default="all",
        help="Target E2E test tier (ignored when --selftest is set).",
    )
    parser.add_argument(
        "--feature",
        default="",
        help="Comma-separated feature filter (e.g. F1,F3,RL).",
    )
    parser.add_argument(
        "--scope",
        choices=list(VALID_SCOPE_FILTERS),
        default="all",
        help="Filter E2E cases by scope: non-av, av-gui, or all (default: all).",
    )
    parser.add_argument(
        "--case-id",
        action="append",
        metavar="ID[,ID...]",
        help="Run only explicitly listed case IDs. Repeat or separate with commas.",
    )
    parser.add_argument(
        "--list",
        action="store_true",
        help="List matching E2E test cases and Tier/Feature/Scope summary without instantiating or running any tests.",
    )
    parser.add_argument(
        "--json-out",
        default=None,
        help="Path to write JSON summary report (or case listing when --list is set).",
    )
    parser.add_argument(
        "--selftest",
        action="store_true",
        help="Run fault-injection selftest suite proving analyzers/mocks catch injected faults.",
    )
    parser.add_argument(
        "--skip-freshness-check",
        action="store_true",
        help="Skip binary mtime freshness warnings.",
    )
    parser.add_argument(
        "-v",
        "--verbose",
        action="store_true",
        help="Verbose output.",
    )
    return parser.parse_args(argv)


def _resolve_json_out(raw_path: str | None, *, default_path: Path, repo_root: Path) -> Path:
    p = Path(raw_path) if raw_path else default_path
    if not p.is_absolute():
        p = (repo_root / p).resolve()
    p.parent.mkdir(parents=True, exist_ok=True)
    return p


def _print_list_summary(
    selected_entries: list[tuple[type[unittest.TestCase], str, dict[str, str]]],
    summary: dict[str, dict[str, int]],
    *,
    verbose: bool = False,
) -> None:
    for _, _, meta in selected_entries:
        tier_tag = f"TIER{meta['tier']}" if meta["tier"].isdigit() else meta["tier"].upper()
        desc = f" — {meta['description']}" if verbose and meta["description"] else ""
        print(
            f"[{tier_tag}][{meta['feature']}][{meta['scope']}] {meta['case_id']} "
            f"({meta['test_id']}){desc}",
            flush=True,
        )
    print("-" * 72, flush=True)
    print(f"Listed cases: total={len(selected_entries)}", flush=True)
    tier_str = ", ".join(f"{k}={v}" for k, v in summary["by_tier"].items()) or "none"
    feat_str = ", ".join(f"{k}={v}" for k, v in summary["by_feature"].items()) or "none"
    scope_str = ", ".join(f"{k}={v}" for k, v in summary["by_scope"].items()) or "none"
    print(f"By Tier:    {tier_str}", flush=True)
    print(f"By Feature: {feat_str}", flush=True)
    print(f"By Scope:   {scope_str}", flush=True)


def main(argv: list[str] | None = None, *, e2e_root: Path | None = None) -> int:
    args = parse_args(argv)
    cfg = get_config()
    cfg.ensure_dirs()

    freshness_warnings: list[str] = []
    if not args.skip_freshness_check and not args.list:
        freshness_warnings = check_binary_freshness(cfg)
        for w in freshness_warnings:
            print(f"[FRESHNESS WARN] {w}", file=sys.stderr, flush=True)

    root_dir = (e2e_root or (cfg.repo_root / "scripts" / "e2e")).resolve()
    start_dir = root_dir / ("selftest" if args.selftest else "suites")
    all_entries = discover_case_entries(start_dir=start_dir, top_level_dir=root_dir)
    id_counts = Counter(meta["case_id"] for _, _, meta in all_entries)
    duplicate_ids = sorted(case_id for case_id, count in id_counts.items() if count > 1)
    if duplicate_ids:
        print(f"Duplicate E2E case IDs: {', '.join(duplicate_ids)}", file=sys.stderr)
        return 2

    feature_filter = {f.strip().upper() for f in args.feature.split(",") if f.strip()}

    selected_entries = filter_case_entries(
        all_entries,
        selftest=args.selftest,
        tier=args.tier,
        features=feature_filter,
        scope=args.scope,
    )
    case_filter = {case.strip() for value in (args.case_id or []) for case in value.split(",") if case.strip()}
    if args.case_id is not None:
        selected_ids = {meta["case_id"] for _, _, meta in selected_entries}
        if not case_filter or case_filter - selected_ids:
            invalid = ", ".join(sorted(case_filter - selected_ids)) or "(empty)"
            print(f"Case IDs are empty, unknown, or excluded by other filters: {invalid}", file=sys.stderr)
            return 2
        selected_entries = [entry for entry in selected_entries if entry[2]["case_id"] in case_filter]

    if args.list:
        summary = summarize_case_entries(selected_entries)
        _print_list_summary(selected_entries, summary, verbose=args.verbose)
        if args.json_out:
            json_out_path = _resolve_json_out(args.json_out, default_path=cfg.default_report_path, repo_root=cfg.repo_root)
            list_report = {
                "timestamp": datetime.now(timezone.utc).isoformat(),
                "mode": "list",
                "source": "selftest" if args.selftest else "suites",
                "tier_filter": "selftest" if args.selftest else args.tier,
                "feature_filter": sorted(feature_filter),
                "scope_filter": args.scope,
                "case_id_filter": sorted(case_filter),
                "total": len(selected_entries),
                "summary": summary,
                "cases": [
                    {
                        "id": meta["case_id"],
                        "test_id": meta["test_id"],
                        "test_name": meta["test_name"],
                        "feature": meta["feature"],
                        "tier": meta["tier"],
                        "scope": meta["scope"],
                        "description": meta["description"],
                    }
                    for _, _, meta in selected_entries
                ],
            }
            json_out_path.write_text(json.dumps(list_report, indent=2, ensure_ascii=False), encoding="utf-8")
            print(f"JSON list: {json_out_path}", flush=True)
        return 0

    json_out_path = _resolve_json_out(args.json_out, default_path=cfg.default_report_path, repo_root=cfg.repo_root)

    if not selected_entries:
        msg = (
            f"No E2E test cases matched filter (selftest={args.selftest}, tier={args.tier!r}, "
            f"feature={sorted(feature_filter)}, scope={args.scope!r})."
        )
        print(f"[ERROR] {msg}", file=sys.stderr, flush=True)
        report = {
            "timestamp": datetime.now(timezone.utc).isoformat(),
            "mode": "selftest" if args.selftest else "e2e",
            "tier_filter": "selftest" if args.selftest else args.tier,
            "feature_filter": sorted(feature_filter),
            "scope_filter": args.scope,
            "case_id_filter": sorted(case_filter),
            "freshness_warnings": freshness_warnings,
            "error": msg,
            "counts": {"total": 0, "pass": 0, "fail": 0, "error": 1, "skip": 0},
            "cases": [],
        }
        json_out_path.write_text(json.dumps(report, indent=2, ensure_ascii=False), encoding="utf-8")
        return 1

    selected_cases = [cls(method_name) for cls, method_name, _ in selected_entries]
    suite = unittest.TestSuite(selected_cases)
    result = E2ETestResult(verbose=args.verbose)
    t0 = time.monotonic()
    suite.run(result)
    total_duration = round(time.monotonic() - t0, 4)

    counts = result.counts()
    report = {
        "timestamp": datetime.now(timezone.utc).isoformat(),
        "mode": "selftest" if args.selftest else "e2e",
        "tier_filter": "selftest" if args.selftest else args.tier,
        "feature_filter": sorted(feature_filter),
        "scope_filter": args.scope,
        "case_id_filter": sorted(case_filter),
        "freshness_warnings": freshness_warnings,
        "duration_s": total_duration,
        "counts": counts,
        "cases": result.records,
    }
    json_out_path.write_text(json.dumps(report, indent=2, ensure_ascii=False), encoding="utf-8")

    print("-" * 72, flush=True)
    print(
        f"Summary: total={counts['total']} pass={counts['pass']} fail={counts['fail']} "
        f"error={counts['error']} skip={counts['skip']} ({total_duration:.2f}s)",
        flush=True,
    )
    print(f"JSON report: {json_out_path}", flush=True)

    return 0 if (counts["total"] > 0 and counts["fail"] == 0 and counts["error"] == 0) else 1


if __name__ == "__main__":
    sys.exit(main())
