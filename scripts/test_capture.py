"""Exercise the actual menu start/stop actions, microphone, and a slow device startup."""

import json
import os
import sqlite3
from pathlib import Path
import re
import subprocess
import tempfile


root = Path(__file__).resolve().parent.parent
app = root / "bin/Ascolto.app/Contents/MacOS/Ascolto"

with tempfile.TemporaryDirectory(prefix="ascolto-capture-") as directory:
    # A stored legacy call audio device (any non-zero AudioDeviceID, here an
    # arbitrary input id) once made SYS record an input instead of the tap.
    for name, delay, inventory_delay, permission_delay, rounds, tap_subdevice, stored_sys in (
        ("real-microphone", None, None, None, 3, None, None),
        ("slow-device", "5000", None, None, 1, None, None),
        ("slow-device-inventory", None, "5000", None, 1, None, None),
        ("pending-permission", None, None, "10000", 1, None, None),
        ("input-subdevice-tap", None, None, None, 1, "BuiltInMicrophoneDevice", None),
        ("stored-input-as-system", None, None, None, 1, None, 90),
    ):
        case_directory = Path(directory) / name
        case_directory.mkdir()
        config = case_directory / "config.json"
        settings = {"auto_trigger_mic": False, "save_audio": False,
                    "output_dir": directory, "language": "it"}
        if stored_sys:
            settings["sys_device_id"] = stored_sys
        config.write_text(json.dumps(settings))
        plays_system_sound = bool(tap_subdevice or stored_sys)
        environment = os.environ.copy()
        environment.pop("ASCOLTO_CAPTURE_TEST_START_DELAY_MS", None)
        environment.pop("ASCOLTO_DEVICE_TEST_DELAY_MS", None)
        environment.pop("ASCOLTO_CAPTURE_TEST_PERMISSION_DELAY_MS", None)
        environment.pop("ASCOLTO_CAPTURE_TEST_TAP_SUBDEVICE_UID", None)
        environment["ASCOLTO_CAPTURE_TEST_ROUNDS"] = str(rounds)
        if delay:
            environment["ASCOLTO_CAPTURE_TEST_START_DELAY_MS"] = delay
        if inventory_delay:
            environment["ASCOLTO_DEVICE_TEST_DELAY_MS"] = inventory_delay
        if permission_delay:
            environment["ASCOLTO_CAPTURE_TEST_PERMISSION_DELAY_MS"] = permission_delay
        if tap_subdevice:
            environment["ASCOLTO_CAPTURE_TEST_TAP_SUBDEVICE_UID"] = tap_subdevice
        with (Path(directory) / f"{name}.log").open("w+") as log:
            process = subprocess.Popen([str(app), "--config", str(config), "--capture-smoke-test"],
                                       cwd=root, env=environment, stdout=log, stderr=subprocess.STDOUT)
            player = None
            if plays_system_sound:
                # Play system audio inside the smoke-test capture window.
                player = subprocess.Popen(
                    ["sh", "-c", "sleep 2; afplay /System/Library/Sounds/Submarine.aiff; "
                                 "afplay /System/Library/Sounds/Submarine.aiff"],
                    stdout=subprocess.DEVNULL, stderr=subprocess.STDOUT)
            try:
                result = process.wait(timeout=rounds * 7 + 11)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
                result = 124
            if player is not None:
                try:
                    player.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    player.kill()
                    player.wait()
            log.seek(0)
            output = log.read()
        print(f"[{name}] exit={result}")
        print(output, end="", flush=True)
        if (result or output.count("Start: PASS") != rounds or output.count("Stop: PASS") != rounds
                or "FAIL" in output):
            raise SystemExit(result or 1)
        if inventory_delay:
            for expected in ("Menu during slow inventory: PASS",
                             "Start completion during menu tracking: PASS",
                             "Device cache populated: PASS"):
                if expected not in output:
                    raise SystemExit(f"Missing verification: {expected}")
        if permission_delay:
            if "Stop during pending permission: PASS" not in output:
                raise SystemExit("Permission wait did not stop promptly")
            if "Starting microphone" in output:
                raise SystemExit("Microphone started before permission completed")
            diagnostics = (case_directory / "diagnostics.log").read_text()
            if "Capture waiting for permission test delay" not in diagnostics or "HAL begin" in diagnostics:
                raise SystemExit("Hardware capture must remain closed during permission wait")
        if tap_subdevice:
            diagnostics = (case_directory / "diagnostics.log").read_text()
            layout = [line for line in diagnostics.splitlines() if "sys tap layout" in line]
            if not layout:
                raise SystemExit("Missing system tap layout diagnostics")
            if " tap_buffer=1 " not in layout[-1]:
                raise SystemExit(f"Tap buffer does not follow the sub-device inputs: {layout[-1]}")
            peaks = [float(value) for value in re.findall(r"sys tap peak=([0-9.]+)", diagnostics)]
            # The tap plays a system sound; the sub-device microphone only hears it faintly.
            if not peaks or max(peaks) < 0.05:
                raise SystemExit(f"System tap recorded no system audio: {peaks}")
            print(f"[{name}] system tap peak max={max(peaks):.5f}")
            print(f"[{name}] {layout[-1]}")
        if stored_sys:
            diagnostics = (case_directory / "diagnostics.log").read_text()
            if "sys tap layout" not in diagnostics:
                raise SystemExit("A stored call audio device bypassed the system tap")
            peaks = [float(value) for value in re.findall(r"sys tap peak=([0-9.]+)", diagnostics)]
            if not peaks or max(peaks) < 0.05:
                raise SystemExit(f"System tap recorded no system audio: {peaks}")
            with sqlite3.connect(case_directory / "ascolto.sqlite3") as database:
                stored = database.execute("SELECT sys_device_ref FROM app_settings").fetchone()[0]
            if stored != "default":
                raise SystemExit(f"Stored call audio device was not reset: {stored}")
            print(f"[{name}] system tap peak max={max(peaks):.5f}, sys_device_ref={stored}")
