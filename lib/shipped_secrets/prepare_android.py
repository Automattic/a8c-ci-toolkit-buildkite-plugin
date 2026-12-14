"""Stage Android package contents under their shipped paths for the filesystem scanner."""
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import zipfile
from pathlib import Path


class PackageError(Exception):
    """A diagnostic safe to include in a CI log."""


def find_aapt2():
    sdk = os.environ.get("ANDROID_HOME") or os.environ.get("ANDROID_SDK_ROOT")
    if sdk:
        builds = Path(sdk, "build-tools")
        versions = [p for p in builds.glob("*/aapt2") if os.access(p, os.X_OK) and re.fullmatch(r"\d+(\.\d+)*", p.parent.name)]
        if versions:
            return max(versions, key=lambda p: tuple(map(int, p.parent.name.split("."))))
    tool = shutil.which("aapt2")
    if tool:
        return tool
    raise PackageError("Android resource scans require aapt2 on PATH or in Android SDK build-tools")


def normalize_dex(data):
    # A printable ULEB128 length byte next to a DEX string can change the value
    # a detector sees. Clear only these prefixes; the strings pass also covers
    # byte-array literals outside the string table.
    if not re.fullmatch(rb"dex\n0(35|37|38|39|40)\x00", data[:8]):
        raise PackageError("Unsupported DEX version")
    size, header_size, endian = struct.unpack_from("<III", data, 32)
    count, table = struct.unpack_from("<II", data, 56)
    end_table = table + 4 * count
    if (size != len(data) or header_size != 112 or endian != 0x12345678 or
            size < header_size or end_table > size or (count and table < header_size)):
        raise PackageError("Invalid DEX header")
    for (offset,) in struct.iter_unpack("<I", memoryview(data)[table:end_table]):
        if offset < end_table:
            raise PackageError("Invalid DEX string offset")
        for index in range(offset, offset + 5):
            byte = data[index]
            data[index] = 0
            if byte < 128:
                break
        else:
            raise PackageError("Invalid DEX string length")
    return data


def dump_resource(aapt2, scratch, name, data, manifest, proto, output):
    # AAPT2 reads packaged resources. Give it just this entry and the manifest it
    # requires, so decoding each XML doesn't reload a multi-megabyte resource table.
    table = name in ("resources.pb", "resources.arsc")
    with zipfile.ZipFile(scratch, "w") as package:
        package.writestr("AndroidManifest.xml", manifest if table else data)
        if table:
            package.writestr(name, data)
        elif proto:
            package.writestr("resources.pb", b"")
    args = ["resources"] if table else ["xmltree", "--file", "AndroidManifest.xml"]
    result = subprocess.run([aapt2, "dump", *args, scratch], stdout=output, stderr=subprocess.DEVNULL)
    if result.returncode:
        raise PackageError(f"aapt2 dump {args[0]} exited {result.returncode}")


def write_entry(package, entry, name, manifest, proto, compiled_xml, aapt2, scratch, output):
    with package.open(entry) as source:
        header = source.read(8)
        table = name == ("resources.pb" if proto else "resources.arsc")
        binary_xml = header.startswith(b"\x03\x00\x08\x00")
        proto_xml = proto and (entry.filename in compiled_xml or re.match(r"res/(?!raw(?:-|/))[^/]+/.*\.xml$", name))
        if table or entry.filename == manifest or binary_xml or proto_xml:
            data = header + source.read()
            dump_resource(aapt2, scratch, name, data, package.read(manifest) if table else None,
                          proto and not binary_xml, output)
        elif header.startswith(b"dex\n") or re.fullmatch(r"(?:dex/)?classes\d*\.dex", name):
            output.write(normalize_dex(bytearray(header + source.read())))
        else:
            output.write(header)
            shutil.copyfileobj(source, output)


def prepare(archive, root):
    proto = archive.suffix.lower() == ".aab"
    with zipfile.ZipFile(archive) as package:
        entries = package.infolist()
        names = set(package.namelist())
        if len(entries) != len(names):
            raise PackageError("Duplicate Android package entry")
        required = {"base/manifest/AndroidManifest.xml", "BundleConfig.pb"} if proto else {"AndroidManifest.xml"}
        if not required <= names:
            raise PackageError("Missing Android package manifest or bundle configuration")
        aapt2 = find_aapt2()

        originals = {}
        compiled_xml = set()
        # AAPT2 identifies compiled XML in the table even when optimization shortens
        # res/xml/settings.xml to res/a.xml or removes its original directory.
        entries.sort(key=lambda member: not re.fullmatch(r"[^/]+/resources\.pb", member.filename))
        for index, entry in enumerate(entries):
            parts = entry.filename.split("/")
            if entry.is_dir():
                continue
            if proto and (len(parts) == 1 or parts[0] in ("BUNDLE-METADATA", "META-INF")):
                continue
            if any(part in ("", ".", "..") for part in parts) or "\\" in entry.filename:
                raise PackageError("Invalid Android package entry path")

            name = "/".join(parts[1:]) if proto else entry.filename
            manifest = parts[0] + "/manifest/AndroidManifest.xml" if proto else "AndroidManifest.xml"
            if proto:
                if manifest not in names:
                    raise PackageError("Missing Android module manifest")
                if name != "resources.pb" and "/" not in name:
                    continue  # Module descriptors such as native.pb are for Play.

            # Isolate each basename so case-sensitive Android paths remain distinct on macOS.
            staged = f"{index}/{parts[-1]}"
            originals[staged] = entry.filename
            target = root / staged
            try:
                target.parent.mkdir()
                with target.open("xb") as output:
                    write_entry(package, entry, name, manifest, proto, compiled_xml, aapt2, root.parent / "resource.zip", output)
                if proto and name == "resources.pb":
                    with target.open("rb") as table:
                        for line in table:
                            match = re.match(rb"^\s*\(.*?\) \(file\) (.+?) type=protoXML(?:\s|$)", line)
                            if match:
                                compiled_xml.add(parts[0] + "/" + match[1].decode("utf-8"))
            except PackageError as error:
                raise PackageError(f"{entry.filename!r}: {error}") from None
            except Exception:
                # Tool diagnostics and decoder exceptions can quote the resource itself.
                raise PackageError(f"Could not prepare Android entry {entry.filename!r}") from None
        return originals


if __name__ == "__main__":
    try:
        json.dump(prepare(Path(sys.argv[1]), Path(sys.argv[2])), sys.stdout)
    except PackageError as error:
        sys.exit(str(error))
    except Exception:
        sys.exit("Could not read Android package")
