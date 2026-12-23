"""Finds out whether something can be read on this Mac outside the virtual machine."""

import base64
import glob
import hmac
import json
import os
import plistlib
import pty
import re
import shutil
import subprocess
import time


def keychain_entry(app, library):
    """Arguments for `security` that name the entry with the library's key."""
    with open(os.path.join(library, "Info.json")) as file:
        return ["-s", app.bundle_identifier() + ".library", "-a", json.load(file)["keyID"]]


def has_keychain_entry(entry):
    # Without -w, so that macOS does not ask for access to the key.
    return subprocess.run(["security", "find-generic-password", *entry], capture_output=True).returncode == 0


def forget(entry):
    subprocess.run(["security", "delete-generic-password", *entry], capture_output=True)


def library_key(library, password, age="age"):
    """Opens Key.age with the age tool, which reads passwords only from a terminal."""
    if not shutil.which(age):
        raise SystemExit(f"FAILED: this check needs the age tool, and there is no {age}")
    result = bytearray()
    pid, terminal = pty.fork()
    if pid == 0:
        os.execvp("sh", ["sh", "-c", '"$0" -d "$1" | xxd -p -c 99', age, os.path.join(library, "Key.age")])
    while b"passphrase" not in result:
        more = os.read(terminal, 1024)
        if not more:  # On macOS, there is no error when the program ended.
            raise SystemExit(f"FAILED: age did not ask for the password: {result.decode()}")
        result += more
    time.sleep(0.3)  # It throws away what was typed before it is ready.
    os.write(terminal, password.encode() + b"\n")
    try:
        while more := os.read(terminal, 1024):
            result += more
    except OSError:
        pass  # The terminal is gone.
    os.waitpid(pid, 0)
    if key := re.search(rb"[0-9a-f]{64}", result):
        return bytes.fromhex(key[0].decode())
    raise SystemExit("FAILED: age could not open Key.age")


def disk_key(key):
    """HKDF-SHA256, as in LibraryKey.swift. The password of the disk image is this in hex."""
    return hmac.digest(hmac.digest(bytes(32), key, "sha256"), b"appifier disk v2\x01", "sha256")


def attached(app, library):
    """The disks of an open library, as {device: identity}: its own, and the one for
    what containers change elsewhere."""
    folders = [library, os.path.expanduser(f"~/Library/Application Support/{app.bundle_identifier()}/running")]
    files = {os.path.realpath(path) for folder in folders for path in glob.glob(folder + "/**/*.asif", recursive=True)}
    files |= {"/.vol/{0.st_dev}/{0.st_ino}".format(os.stat(path)) for path in files}
    images = plistlib.loads(subprocess.run(["hdiutil", "info", "-plist"], capture_output=True, check=True).stdout)["images"]
    devices = [image["system-entities"][0]["dev-entry"] for image in images if image["image-path"] in files]
    return {device: identity(device) for device in devices}


def identity(device):
    """Tells a device from a later one with the same name."""
    try:
        status = os.stat(device)
        return status.st_ino, status.st_ctime
    except FileNotFoundError:
        return None


def still_attached(disks):
    return [device for device, before in disks.items() if identity(device) == before]


def readable(disks):
    """Those that another program of this user can read now."""
    found = []
    for device in disks:
        for path in (device, device.replace("/dev/", "/dev/r")):
            try:
                os.close(os.open(path, os.O_RDONLY))
                found.append(path)
            except OSError:
                pass
    return found


def spellings(name, data):
    """The ways in which a key could end up somewhere."""
    return {name: data, name + " in hex": data.hex().encode(), name + " in base64": base64.b64encode(data).rstrip(b"=")}


def places(app, *libraries):
    """Every place on this Mac where the app could leave something."""
    identifier = app.bundle_identifier()
    home, temporary = os.path.expanduser("~/Library"), os.path.dirname(os.environ["TMPDIR"].rstrip("/"))
    patterns = [f"{home}/{folder}/{identifier}*" for folder in ("Application Support", "WebKit", "Caches", "HTTPStorages", "Logs", "Preferences", "Cookies")]
    patterns += [f"{home}/Saved Application State/{identifier}*", f"{temporary}/*/{identifier}*", f"{temporary}/T/*", app.folder]
    return [*libraries, *{path for pattern in patterns for path in glob.glob(pattern)}]


def search(needles, places, since, ignore=()):
    """Returns {name of needle: files} for the files that changed since then."""
    found, size = {}, 0
    longest = max(map(len, needles.values()))
    for place in places:
        files = [place] if os.path.isfile(place) else [os.path.join(folder, name) for folder, _, names in os.walk(place) for name in names]
        for path in files:
            if any(path.startswith(other) for other in ignore):
                continue
            try:
                if not os.path.isfile(path) or os.path.islink(path) or os.stat(path).st_mtime < since:
                    continue
                with open(path, "rb") as file:
                    for data in chunks(file, longest):
                        size += len(data)
                        for name, needle in needles.items():
                            if needle in data:
                                found.setdefault(name, set()).add(path)
            except OSError:
                pass  # Temporary files of others come and go.
    return found, size


def chunks(file, overlap, size=64 << 20):
    """The parts of a file that are not empty. Disks can be 64 GB with little in them."""
    end, position = os.fstat(file.fileno()).st_size, 0
    while position < end:
        try:
            start = os.lseek(file.fileno(), position, os.SEEK_DATA)
        except OSError:
            return
        stop = os.lseek(file.fileno(), start, os.SEEK_HOLE)
        while start < stop:
            data = os.pread(file.fileno(), min(size, stop - start) + overlap, start)
            if not data:
                return
            yield data
            start += size
        position = stop


def system_log(app, since):
    """What the app told the system log."""
    process = os.path.basename(app.bundle).removesuffix(".app")
    predicate = f'process == "{process}" OR subsystem BEGINSWITH "{app.bundle_identifier()}" OR process CONTAINS "Virtualization"'
    start = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(since))
    return subprocess.run(
        ["log", "show", "--info", "--debug", "--style", "compact", "--start", start, "--predicate", predicate], capture_output=True
    ).stdout
