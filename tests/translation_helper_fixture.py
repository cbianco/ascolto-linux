#!/usr/bin/env python3
"""Offline responses for the native Apple Translation transport tests."""

import json
import os
import sys

pack = os.environ["ASCOLTO_TEST_TRANSLATION_PACK"]
translations = {
    "Can everyone hear me okay?": "Mi sentite tutti?",
    'He said "hello" to the team.': 'Ha detto "ciao" alla squadra.',
}
for line in sys.stdin:
    request = json.loads(line)
    response = {"id": request["id"], "ok": True}
    if request.get("op") == "status":
        response["status"] = pack
    elif request["source"] == request["target"]:
        response.update(ok=False, error="same_language")
    elif pack == "supported":
        response.update(ok=False, error="not_installed")
    else:
        response["text"] = translations[request["text"]]
    print(json.dumps(response), flush=True)
