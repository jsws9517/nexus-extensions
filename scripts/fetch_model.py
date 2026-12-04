r"""Download the Florence-2 snapshot once, so the service can run fully offline.

Usage:
  .\.venv\Scripts\python.exe scripts\fetch_model.py [--model microsoft/Florence-2-base]

This intentionally does NOT set the offline env flags: it needs network access.
"""

import argparse
import sys

MODEL_ID = "microsoft/Florence-2-base"


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--model", default=MODEL_ID)
    args = parser.parse_args()

    # Imported lazily so `--help` stays instant even without torch installed.
    from transformers import AutoModelForCausalLM, AutoProcessor

    print(f"Downloading {args.model} (this can take a while)...", flush=True)
    AutoModelForCausalLM.from_pretrained(args.model, trust_remote_code=True)
    AutoProcessor.from_pretrained(args.model, trust_remote_code=True)
    print("Done. The snapshot is now cached; the service can load it offline.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
