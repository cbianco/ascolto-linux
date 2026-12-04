"""Check the staged macOS runtime before signing and after relocating the DMG."""

import sqlite3
import ssl
import subprocess
import sys
import tempfile
from pathlib import Path

import certifi
import jwt
import numpy
import requests
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey


def verify(runtime):
    if Path(sys.prefix).resolve() != runtime:
        raise ValueError(f"Python resolved its prefix outside the bundle: {sys.prefix}")
    for module in (certifi, jwt, numpy, requests):
        if not Path(module.__file__).resolve().is_relative_to(runtime):
            raise ValueError(f"{module.__name__} loaded from {module.__file__}")
    # Exercise native extensions and both CA stores used by the workers.
    sqlite3.connect(":memory:").close()
    Ed25519PrivateKey.generate().sign(b"ascolto")
    numpy.dot([1.0], [1.0])
    for cafile in (None, certifi.where()):
        if not ssl.create_default_context(cafile=cafile).get_ca_certs():
            raise ValueError(f"No trusted TLS certificates for {cafile}")

    binaries = []
    for path in runtime.rglob("*"):
        if path.is_symlink() and not path.resolve(strict=True).is_relative_to(runtime):
            raise ValueError(f"Symlink leaves the runtime: {path}")
        if path.is_symlink() or not path.is_file():
            continue
        with path.open("rb") as stream:
            magic = stream.read(4).hex()
        if magic in ("cffaedfe", "cafebabe", "cafebabf"):
            binaries.append(path)
    output = subprocess.check_output(["/usr/bin/otool", "-l", *binaries], text=True)
    command = None
    for line in output.splitlines():
        # The name and path fields cover library IDs, dependencies and LC_RPATH.
        field, _, value = line.strip().partition(" ")
        if field == "cmd":
            command = value
        if field in ("name", "path") and " (offset " in value:
            path = value.split(" (offset ", 1)[0]
            if command == "LC_ID_DYLIB" and "/" not in path:
                continue
            relative = ("@loader_path", "@executable_path", "@rpath")
            if path not in relative and not path.startswith(("/usr/lib/", "/System/Library/", *(p + "/" for p in relative))):
                raise ValueError(f"Unexpected Mach-O loader path: {path}")


def verify_app_bootstrap(runtime):
    app = runtime.parent.parent / "MacOS" / "Ascolto"
    with tempfile.TemporaryDirectory(prefix="ascolto-dmg-", dir="/tmp") as isolated:
        config = Path(isolated) / "config.json"
        config.write_text("{}")
        # Bootstrap runs before model loading. Stop there to avoid starting audio.
        launch = subprocess.run(
            [app, "--config", config, "--socket", config.with_name("socket"), "--model", "/dev/null"],
            cwd="/", env={"HOME": isolated, "PATH": "/usr/bin:/bin", "PYTHONVERBOSE": "1"},
            capture_output=True, text=True, timeout=30,
        )
        if (launch.returncode != 1 or "Failed to load Whistle model at '/dev/null'" not in launch.stderr or
                f"{runtime}/lib/python{sys.version_info.major}.{sys.version_info.minor}/sqlite3/" not in launch.stderr):
            raise ValueError(f"The app failed to bootstrap with its bundled Python: {launch.stderr[-1200:]}")
        with sqlite3.connect(config.with_name("ascolto.sqlite3")) as connection:
            if connection.execute("SELECT platform FROM app_settings WHERE id=1").fetchone() != ("macos",):
                raise ValueError("The installed worker did not bootstrap the macOS database")


if __name__ == "__main__":
    root = Path(sys.argv[1]).resolve()
    verify(root)
    verify_app_bootstrap(root)
