"""Unit tests for the stdio JSON-lines framing (no torch, no model load)."""

from __future__ import annotations

import os
import sys
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "src"))

import local_vision_stdio as stdio  # noqa: E402


def _analyze(image, question, max_new_tokens=512):
    return f"{image}|{question}|{max_new_tokens}"


def _decode(value):
    return value


class RequestTests(unittest.TestCase):
    def test_round_trip_echoes_id(self):
        response = stdio.handle_request(
            {"id": "7", "image": "abc", "question": "Extract the text"},
            _analyze,
            _decode,
        )
        self.assertEqual(
            response,
            {"id": "7", "content": "abc|Extract the text|512"},
        )

    def test_accepts_image_b64_alias(self):
        response = stdio.handle_request(
            {"image_b64": "xyz", "question": "Describe"}, _analyze, _decode
        )
        self.assertEqual(response["content"], "xyz|Describe|512")

    def test_custom_max_tokens(self):
        response = stdio.handle_request(
            {"image": "x", "question": "q", "max_tokens": 128},
            _analyze,
            _decode,
        )
        self.assertEqual(response["content"], "x|q|128")

    def test_missing_image_is_an_error(self):
        with self.assertRaises(ValueError):
            stdio.handle_request({"question": "q"}, _analyze, _decode)

    def test_shutdown_returns_none(self):
        self.assertIsNone(stdio.handle_request({"cmd": "shutdown"}))

    def test_non_object_request_is_an_error(self):
        with self.assertRaises(ValueError):
            stdio.handle_request(["not", "an", "object"], _analyze, _decode)


if __name__ == "__main__":
    unittest.main()
