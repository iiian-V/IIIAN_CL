"""Publish ClaudeLegacy/legacy-transpiler.js for installed apps to download.

The app fetches remote/transpiler.json from GitHub, then remote/legacy-transpiler.js,
and uses it only if the ECDSA P-256 signature in the manifest checks out against
the public key built into the app (TranspilerUpdater.m) and the revision is newer
than the one it has. Push the two files under remote/ to main to publish.

    python tools/publish-transpiler.py             # sign and write a new revision
    python tools/publish-transpiler.py --init-key  # make the signing key (once)

The private key stays outside the repository, by default in
~/.iiiancli/transpiler-signing-key.pem (or $IIIANCLI_SIGNING_KEY). Keep a backup:
without it no new revision can be published to apps that already shipped.
"""
import base64
import hashlib
import json
import os
import pathlib
import re
import sys

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec

ROOT = pathlib.Path(__file__).resolve().parent.parent
SOURCE = ROOT / "ClaudeLegacy" / "legacy-transpiler.js"
REMOTE = ROOT / "remote"
MANIFEST = REMOTE / "transpiler.json"
REMOTE_JS = REMOTE / "legacy-transpiler.js"
KEY = pathlib.Path(os.environ.get("IIIANCLI_SIGNING_KEY",
                                  pathlib.Path.home() / ".iiiancli" / "transpiler-signing-key.pem"))
MARKER = re.compile(r"^// iiiancli-transpiler-revision: (\d+)\n")


def signed_message(revision: int, sha256: str) -> bytes:
    # Must match TranspilerUpdater.m.
    return f"iiiancli-transpiler\n{revision}\n{sha256}".encode()


def public_key_base64(private_key) -> str:
    raw = private_key.public_key().public_bytes(serialization.Encoding.X962,
                                                 serialization.PublicFormat.UncompressedPoint)
    return base64.b64encode(raw).decode()


def init_key() -> None:
    if KEY.exists():
        sys.exit(f"{KEY} already exists; not overwriting it.")
    KEY.parent.mkdir(parents=True, exist_ok=True)
    key = ec.generate_private_key(ec.SECP256R1())
    KEY.write_bytes(key.private_bytes(serialization.Encoding.PEM,
                                      serialization.PrivateFormat.PKCS8,
                                      serialization.NoEncryption()))
    print(f"Wrote {KEY}. Back it up somewhere safe.")
    print("Public key for TranspilerUpdater.m (kTranspilerPublicKey):")
    print(public_key_base64(key))


def publish() -> None:
    key = serialization.load_pem_private_key(KEY.read_bytes(), password=None)
    text = SOURCE.read_bytes().decode("utf-8").replace("\r\n", "\n")
    body = MARKER.sub("", text, count=1)

    previous = json.loads(MANIFEST.read_text(encoding="utf-8"))["revision"] if MANIFEST.exists() else 0
    match = MARKER.match(text)
    bundled = int(match.group(1)) if match else 0
    revision = max(previous, bundled) + 1

    out = f"// iiiancli-transpiler-revision: {revision}\n{body}"
    data = out.encode("utf-8")
    sha256 = hashlib.sha256(data).hexdigest()
    signature = key.sign(signed_message(revision, sha256), ec.ECDSA(hashes.SHA256()))

    # The app bundles the same file, so the next build knows this revision too.
    SOURCE.write_bytes(data)
    REMOTE.mkdir(exist_ok=True)
    REMOTE_JS.write_bytes(data)
    MANIFEST.write_text(json.dumps({
        "revision": revision,
        "sha256": sha256,
        "signature": base64.b64encode(signature).decode(),
    }, indent=2) + "\n", encoding="utf-8", newline="\n")
    print(f"revision {revision}  sha256 {sha256}  ({len(data)} bytes)")
    print("Commit ClaudeLegacy/legacy-transpiler.js and remote/, then push to main.")


if __name__ == "__main__":
    init_key() if "--init-key" in sys.argv else publish()
