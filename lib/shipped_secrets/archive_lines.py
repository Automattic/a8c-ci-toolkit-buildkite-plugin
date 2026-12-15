"""Confirm candidate lines at the edge of a TruffleHog chunk in packaged resources."""

import bz2
import codecs
import gzip
import json
import lzma
import signal
import sys
import tarfile
import zipfile
import zlib


class CannotConfirm(Exception):
    pass


def timed_out(_signal, _frame):
    raise CannotConfirm


# Match SkipFile and IsBinary in TruffleHog v3.99.7 (pkg/common/vars.go).
# A member the engine skips must not prevent checking other members' lines.
SKIPPED_SUFFIXES = tuple("." + ext for ext in """
    apng avif avifs bmp dia gif icns ico jpg jpeg jxl png svg svgz tga tif tiff vsdx vsix
    fev fsb m2a m4a mp2 mp3 snag 264 3gp avi flac flv hdv m4p mov mp4 mpg mpeg ogg qt
    swf vob wav webm webp wmv pdf psd eot fnt fon otf ttf woff woff2 glb gltf
    class dll jdo jks ser idx hprof exe bin so o a dylib lib obj pdb dat elf dmg iso
    img out com sys vxd sfx bundle pyo pyc sym rlib pth pbix pbit
""".split())


# The engine reads ordinary binaries as bytes or skips them. Unlike an unknown
# container, an image, font or executable cannot hide an engine-expanded member.
RAW_SIGNATURES = (b"\x89PNG\r\n\x1a\n", b"\xff\xd8\xff", b"GIF87a", b"GIF89a",
                  b"\x7fELF", b"\xfe\xed\xfa", b"\xce\xfa\xed\xfe", b"\xcf\xfa\xed\xfe",
                  b"\xca\xfe\xba\xbe", b"OTTO", b"wOFF", b"wOF2")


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
            raise CannotConfirm
        header = stream.read(512)
        stream.seek(0)
        if header.startswith(b"PK\x03\x04"):
            with zipfile.ZipFile(stream) as archive:
                # The APK handler can return strings from decompiled resources.
                if "AndroidManifest.xml" in archive.namelist():
                    raise CannotConfirm
                for entry in archive.infolist():
                    # zipfile truncates names at NUL. The engine can see a different suffix.
                    if entry.orig_filename != entry.filename:
                        raise CannotConfirm
                    if not entry.is_dir() and not entry.filename.lower().endswith(SKIPPED_SUFFIXES):
                        with archive.open(entry) as member:
                            visit(member, depth + 1)
        elif header.startswith((b"\x1f\x8b", b"BZh", b"\xfd7zXZ\x00")):
            decompress = {b"\x1f\x8b": gzip.open, b"BZ": bz2.open, b"\xfd7": lzma.open}
            with decompress[header[:2]](stream, "rb") as member:
                visit(member, depth + 1)
        elif header[257:262] == b"ustar":
            with tarfile.open(fileobj=stream, mode="r:") as archive:
                for entry in archive:
                    if entry.isfile() and not entry.name.lower().endswith(SKIPPED_SUFFIXES):
                        with archive.extractfile(entry) as member:
                            visit(member, depth + 1)
        elif depth == 0:
            raise CannotConfirm
        else:
            if not header.startswith(RAW_SIGNATURES):
                if b"\x00" in header:
                    raise CannotConfirm
                # A UTF-8 header can end partway through a character.
                codecs.getincrementaldecoder("utf-8")().decode(header)
            if header.startswith(codecs.BOM_UTF8):
                stream.read(len(codecs.BOM_UTF8))
            # The limit bounds memory on newline-free data. Never match a continuation.
            start = True
            while len(found) < len(wanted):
                part = stream.readline(limit)
                if not part:
                    break
                remaining -= len(part)
                if remaining < 0:
                    raise CannotConfirm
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
signal.signal(signal.SIGALRM, timed_out)
for path, values in json.load(sys.stdin).items():
    try:
        signal.alarm(60)
        results[path] = confirmed_lines(path, values)
    except (CannotConfirm, UnicodeDecodeError, RuntimeError, EOFError, OSError,
            zipfile.BadZipFile, tarfile.TarError, lzma.LZMAError, zlib.error):
        # Confirmation is optional. TruffleHog already reported its own scan
        # errors; retain its findings if this reader cannot verify the archive.
        results[path] = None
    except Exception:
        sys.exit(1)  # Decoder exceptions can contain input bytes.
    finally:
        signal.alarm(0)
json.dump(results, sys.stdout)
