"""Decode an `events.payload` column read straight from a core.db copy.

Since step 22 a payload over 1 KB is stored as a zstd frame (BLOB, column `enc` = 'z'); smaller ones stay
JSON text. Scripts that read the column with sqlite3 instead of `Polianka.EventStore.Reader` call
`payload_text(value)` (JSON text) or `payload_json(value)` (decoded). Decoder, first that exists:
`compression.zstd` (Python 3.14), the `zstandard` module, the `zstd` command (`ZSTD` env overrides its path).
"""
import json
import os
import shutil
import subprocess

MAGIC = b"\x28\xb5\x2f\xfd"


def _decoder():
    try:
        from compression import zstd  # type: ignore
        return zstd.decompress
    except ImportError:
        pass
    try:
        import zstandard  # type: ignore
        d = zstandard.ZstdDecompressor()
        return lambda b: d.decompressobj().decompress(b)
    except ImportError:
        pass
    exe = os.environ.get("ZSTD") or shutil.which("zstd")
    if not exe:
        raise RuntimeError("no zstd decoder: use Python 3.14, `pip install zstandard`, or put `zstd` on PATH")
    return lambda b: subprocess.run([exe, "-dc"], input=b, capture_output=True, check=True).stdout


_dec = None


def payload_text(value):
    """JSON text of a payload column value (str passes through, a zstd BLOB is decompressed)."""
    global _dec
    if isinstance(value, (bytes, bytearray, memoryview)):
        value = bytes(value)
        if value[:4] == MAGIC:
            if _dec is None:
                _dec = _decoder()
            value = _dec(value)
        return value.decode("utf-8")
    return value


def payload_json(value):
    return json.loads(payload_text(value))
