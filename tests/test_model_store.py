"""Unit tests for runtime/model layout resolution (no torch, no network)."""

from __future__ import annotations

import contextlib
import io
import os
import sys
import tempfile
import unittest
from unittest import mock

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "src"))

import model_store  # noqa: E402


def _clean_env():
    names = {
        model_store.RUNTIME_ENV,
        model_store.HOME_ENV,
        model_store.MODEL_DIR_ENV,
        model_store.PYTHON_ENV,
        model_store.STDIO_ENV,
        model_store.SERVER_ENV,
        "LLMA_VISION_PYTHON",
        "LLMA_VISION_SERVER",
        "USERPROFILE",
        "HOME",
    }
    return mock.patch.dict(os.environ, {name: "" for name in names}, clear=False)


def _make_snapshot(directory):
    for name in model_store.REQUIRED_SNAPSHOT_FILES:
        with open(os.path.join(directory, name), "w", encoding="utf-8") as handle:
            handle.write("stub")


class RuntimeTests(unittest.TestCase):
    def test_default_is_legacy(self):
        with _clean_env():
            self.assertEqual(model_store.get_runtime(), "legacy")

    def test_explicit_values(self):
        self.assertEqual(model_store.get_runtime("modern"), "modern")
        self.assertEqual(model_store.get_runtime("legacy"), "legacy")

    def test_env_value(self):
        with _clean_env():
            os.environ[model_store.RUNTIME_ENV] = "modern"
            self.assertEqual(model_store.get_runtime(), "modern")

    def test_unknown_falls_back_to_legacy(self):
        with _clean_env():
            os.environ[model_store.RUNTIME_ENV] = "typo"
            self.assertEqual(model_store.get_runtime(), "legacy")


class HomeTests(unittest.TestCase):
    def test_explicit_home_wins(self):
        with _clean_env():
            os.environ[model_store.HOME_ENV] = r"D:\from-env"
            self.assertEqual(
                model_store.resolve_home(r"D:\explicit"),
                os.path.abspath(r"D:\explicit"),
            )

    def test_env_home(self):
        with _clean_env():
            os.environ[model_store.HOME_ENV] = r"D:\from-env"
            self.assertEqual(
                model_store.resolve_home(), os.path.abspath(r"D:\from-env")
            )

    def test_derives_from_legacy_server(self):
        with _clean_env():
            os.environ["LLMA_VISION_SERVER"] = (
                r"D:\local-vision\src\local_vision_server.py"
            )
            self.assertEqual(
                model_store.resolve_home(), os.path.abspath(r"D:\local-vision")
            )

    def test_derives_from_legacy_python(self):
        with _clean_env():
            os.environ["LLMA_VISION_PYTHON"] = (
                r"D:\local-vision\.venv\Scripts\python.exe"
            )
            self.assertEqual(
                model_store.resolve_home(), os.path.abspath(r"D:\local-vision")
            )

    def test_default_user_level_home(self):
        with _clean_env():
            os.environ["USERPROFILE"] = r"C:\Users\tester"
            self.assertEqual(
                model_store.resolve_home(),
                os.path.join(r"C:\Users\tester", ".nexus", "local-vision"),
            )


class ModelSourceTests(unittest.TestCase):
    def test_legacy_returns_repo_id(self):
        with _clean_env():
            self.assertEqual(
                model_store.resolve_model_source("legacy", "microsoft/Florence-2-base"),
                "microsoft/Florence-2-base",
            )

    def test_modern_requires_model_dir(self):
        with _clean_env():
            with self.assertRaises(FileNotFoundError):
                model_store.resolve_model_source("modern")

    def test_modern_missing_directory(self):
        with _clean_env(), tempfile.TemporaryDirectory() as temp:
            missing = os.path.join(temp, "missing")
            with self.assertRaises(FileNotFoundError):
                model_store.resolve_model_source("modern", model_dir=missing)

    def test_modern_incomplete_directory(self):
        with _clean_env(), tempfile.TemporaryDirectory() as temp:
            with self.assertRaises(FileNotFoundError):
                model_store.resolve_model_source("modern", model_dir=temp)

    def test_modern_complete_directory(self):
        with _clean_env(), tempfile.TemporaryDirectory() as temp:
            _make_snapshot(temp)
            self.assertEqual(
                model_store.resolve_model_source("modern", model_dir=temp),
                os.path.abspath(temp),
            )

    def test_modern_reads_env(self):
        with _clean_env(), tempfile.TemporaryDirectory() as temp:
            _make_snapshot(temp)
            os.environ[model_store.MODEL_DIR_ENV] = temp
            self.assertEqual(
                model_store.resolve_model_source("modern"), os.path.abspath(temp)
            )

    def test_layout(self):
        with tempfile.TemporaryDirectory() as temp:
            self.assertEqual(model_store.layout_for_source(temp), "project")
        self.assertEqual(
            model_store.layout_for_source("microsoft/Florence-2-base"), "cache"
        )

    def test_legacy_ignores_model_dir_and_logs(self):
        # A model directory handed to the legacy runtime is NEVER used: the
        # loader reads the HF cache, and the user is TOLD on stderr that the
        # value was ignored. This printed line is the source of truth for
        # "where do the weights actually live in legacy mode" (they live in
        # the HF cache, not in any model-dir), so pin it verbatim.
        with _clean_env():
            sink = io.StringIO()
            with contextlib.redirect_stderr(sink):
                source = model_store.resolve_model_source(
                    "legacy",
                    "microsoft/Florence-2-base",
                    model_dir=r"D:\unused\model",
                )
            self.assertEqual(source, "microsoft/Florence-2-base")
            output = sink.getvalue()
            self.assertIn(
                "[local-vision] LOCAL_VISION_MODEL_DIR is ignored in legacy "
                "runtime (D:\\unused\\model)",
                output,
            )


if __name__ == "__main__":
    unittest.main()
