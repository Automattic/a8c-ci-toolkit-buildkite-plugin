"""Confirm candidate lines at the edge of a TruffleHog chunk in packaged resources."""

import bz2
import gzip
import json
import lzma
import signal
import sys
import tarfile
import zipfile


class UnknownFormat(Exception):
    pass


def confirmed_lines(path, candidates):
    wanted = {value.encode("ascii"): index for index, value in enumerate(candidates)}
    found = set()
    limit = max(65536, max(map(len, wanted)) + 2)
    # Match the pinned engine's archive work limits. Never extract member names to disk.
    remaining = 2 << 30

    def visit(stream, depth):
        nonlocal remaining
        if len(found) == len(wanted):
            return
        if depth > 5:
            raise ValueError("archive depth")
        header = stream.read(512)
        stream.seek(0)
        if header.startswith(b"PK\x03\x04"):
            with zipfile.ZipFile(stream) as archive:
                for entry in archive.infolist():
                    if not entry.is_dir():
                        with archive.open(entry) as member:
                            visit(member, depth + 1)
        elif header.startswith((b"\x1f\x8b", b"BZh", b"\xfd7zXZ\x00")):
            decompress = {b"\x1f\x8b": gzip.open, b"BZ": bz2.open, b"\xfd7": lzma.open}
            with decompress[header[:2]](stream, "rb") as member:
                visit(member, depth + 1)
        elif header[257:262] == b"ustar":
            with tarfile.open(fileobj=stream, mode="r:") as archive:
                for entry in archive:
                    if entry.isfile():
                        with archive.extractfile(entry) as member:
                            visit(member, depth + 1)
        elif depth == 0 or b"\x00" in header:
            raise UnknownFormat
        else:
            # An opaque member can contain another format that only the engine
            # expands. Keep its findings when we cannot inspect the same text.
            try:
                header.decode("utf-8")
            except UnicodeDecodeError:
                raise UnknownFormat from None
            # The limit bounds memory on newline-free data. Never match a continuation.
            start = True
            while len(found) < len(wanted):
                part = stream.readline(limit)
                if not part:
                    break
                remaining -= len(part)
                if remaining < 0:
                    raise ValueError("archive size")
                line = part.rstrip(b"\n")
                if part.endswith(b"\n") and line.endswith(b"\r"):
                    line = line[:-1]
                if start and line in wanted:
                    found.add(wanted[line])
                start = part.endswith(b"\n")

    with open(path, "rb") as source:
        visit(source, 0)
    return sorted(found)


results = {}
for path, values in json.load(sys.stdin).items():
    try:
        signal.alarm(60)
        results[path] = confirmed_lines(path, values)
    except (UnknownFormat, NotImplementedError):
        results[path] = None  # The engine owns decoding for this format.
    except Exception:
        sys.exit(1)  # Decoder exceptions can contain input bytes.
    finally:
        signal.alarm(0)
json.dump(results, sys.stdout)
