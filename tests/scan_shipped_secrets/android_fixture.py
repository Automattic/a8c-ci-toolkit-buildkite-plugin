"""Build a tiny APK or AAB with real AAPT2-compiled resources."""
import runpy
import struct
import subprocess
import sys
import zipfile
from pathlib import Path

directory, extension, token = sys.argv[1:]
helper = Path(__file__).resolve().parents[2] / "lib/shipped_secrets/prepare_android.py"
android = runpy.run_path(str(helper))
try:
    aapt2 = android["find_aapt2"]()
except android["PackageError"]:
    sys.exit(77)
work = Path(directory)
manifest = work / "AndroidManifest.xml"
manifest.write_text('<manifest package="org.example.scanner"><application/></manifest>')
for kind, content in (
    ("values", f'<resources><string name="zendesk_token">{token}</string></resources>'),
    ("xml", f'<config zendesk="{token}"/>'),
):
    folder = work / "res" / kind
    folder.mkdir(parents=True)
    (folder / "test.xml").write_text(content)
subprocess.run([aapt2, "compile", "--dir", work / "res", "-o", work / "compiled.zip"], check=True)
link = [aapt2, "link", "--manifest", manifest, "-o", work / "resources.zip", work / "compiled.zip"]
if extension == "aab":
    link.append("--proto-format")
subprocess.run(link, check=True)
resources = work / "resources.zip"
if extension == "aab":
    resources = work / "shortened.zip"
    subprocess.run([aapt2, "optimize", "--shorten-resource-paths", "-o", resources, work / "resources.zip"], check=True)

# Keep the keyword in a different scanner chunk, as it can be in a sorted DEX pool.
# The prefixed Stripe fixture can be detected without a nearby keyword.
stripe = "sk_live_" + token[:24]
strings = sorted([token.encode(), (stripe + " " * 16).encode(), b"t" * 32768, b"zendesk"])
dex = bytearray(112 + 4 * len(strings))
dex[:8] = b"dex\n039\0"
struct.pack_into("<II", dex, 56, len(strings), 112)
for index, value in enumerate(strings):
    struct.pack_into("<I", dex, 112 + index * 4, len(dex))
    length = len(value)
    while length >= 128:
        dex.append((length & 127) | 128)
        length >>= 7
    dex.append(length)
    dex.extend(value + b"\0")

struct.pack_into("<III", dex, 32, len(dex), 112, 0x12345678)

with zipfile.ZipFile(resources) as compiled, zipfile.ZipFile(work / ("demo." + extension), "w") as archive:
    prefix = "feature/" if extension == "aab" else ""
    for name in compiled.namelist():
        target = name
        if extension == "aab" and name == "AndroidManifest.xml":
            target = "manifest/" + name
            archive.writestr("base/" + target, compiled.read(name))
        archive.writestr(prefix + target, compiled.read(name))
    archive.writestr(prefix + ("dex/" if prefix else "") + "classes2.dex", dex)
    archive.writestr(prefix + "lib/arm64-v8a/libdemo.so", b"\x7fELF\0zendesk\0" + token.encode("utf-16le"))
    archive.writestr(prefix + "assets/settings.txt", "zendesk " + token)
    archive.writestr(prefix + "assets/Settings.txt", "zendesk " + token)
    if prefix:
        archive.writestr("BundleConfig.pb", b"")
        archive.writestr("BUNDLE-METADATA/build.txt", "zendesk " + token)
