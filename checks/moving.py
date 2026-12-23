#!/usr/bin/env python3
"""Checks that libraries can be moved, renamed, copied and deleted at any time.

    ./appifier build --automation --output build/check checks/fixture/appifier.yaml
    checks/moving.py "build/check/Appifier Check.app" [--encrypted]

It makes a small disk image to have another disk, and puts one temporary library
in the Trash and takes it out again. iCloud Drive is only simulated.
"""

import argparse
import atexit
import hashlib
import os
import shutil
import subprocess
import tempfile
import time

import leaks
from appdriver import App

FIRST, SECOND = "correct horse battery", "another fine password"

TOOLS = tempfile.mkdtemp(prefix="appifier-check-")
atexit.register(shutil.rmtree, TOOLS)


def finder(*arguments):
    program = os.path.join(TOOLS, "finder")
    if not os.path.exists(program):
        source = os.path.join(os.path.dirname(os.path.abspath(__file__)), "finder.swift")
        subprocess.run(["xcrun", "swiftc", "-o", program, source], check=True)
    return subprocess.run([program, *arguments], check=True, capture_output=True, text=True).stdout.strip()


def check(condition, text):
    if not condition:
        raise SystemExit(f"FAILED: {text}")
    print(f"[{time.time() - START:5.1f} s] ok: {text}", flush=True)


def query(app, sql):
    result = app.send("run", service="db", arguments=["psql", "-U", "postgres", "-At", "-v", "ON_ERROR_STOP=1", "-c", sql])
    if result["status"] != 0:
        raise SystemExit("FAILED: " + result["output"])
    return result["output"]


def add(app, word):
    query(app, f"insert into entries select coalesce(max(id), 0) + 1, '{word}' from entries")


def rows(app):
    return query(app, "select body from entries order by id").split("\n")


def digest(folder):
    """Everything in a folder, including when it last changed."""
    result = {}
    for parent, _, names in os.walk(folder):
        for name in names:
            path = os.path.join(parent, name)
            with open(path, "rb") as file:
                result[os.path.relpath(path, folder)] = (os.stat(path).st_mtime_ns, hashlib.file_digest(file, "sha256").hexdigest())
    return result


class Place:
    """A folder for one library, which the check moves around in it."""

    def __init__(self, app, folder, decoy):
        self.app, self.folder, self.decoy, self.decoys = app, folder, decoy, []

    def path(self, name):
        path = os.path.join(self.folder, name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        return path

    def leave_decoy(self, path):
        """Puts another library where one was before."""
        check(not os.path.exists(path), f"nothing is left at the old place, {os.path.basename(path)}")
        shutil.copytree(self.decoy, path)
        self.decoys.append((path, digest(path)))

    def check_decoys(self):
        check(all(digest(path) == before for path, before in self.decoys), f"the {len(self.decoys)} other libraries at the old places did not change")


def same(path, other):
    return os.path.exists(path) and os.path.samefile(path, other)


def follows(app, path):
    def is_there():
        state = app.state()
        return same(state["path"], path) and same(state["proxy"], path) and os.path.basename(path) in state["windows"]

    app.wait_for(is_there, "the window to follow", 10)


def closes(app, words, timeout=60):
    """Waits for the message, confirms it, and expects the app to end."""
    alert = app.socket_path + ".alert"
    app.wait_for(lambda: os.path.exists(alert), "the message", timeout)
    with open(alert) as file:
        text = file.read()
    for word in words:
        check(word in text, "the app says: " + " ".join(text.split("\n")))
    app.wait_for(lambda: app.send("dismiss-alert"), "the button of the message", 10)
    app.wait_until_gone()


def check_sealed(options, library):
    if options.encrypted:
        with open(os.path.join(library, "data.asif"), "rb") as file:
            check(file.read(8) == b"encrcdsa", "it is still encrypted")
        # Other apps can have disks of their own, so this only looks for those in the folder of this check.
        folder = os.path.basename(os.path.dirname(library))
        check(subprocess.run(["pgrep", "-f", f"appifier-disk attach .*{folder}"], capture_output=True).returncode == 1, "and no disk was left attached")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("app")
    parser.add_argument("--encrypted", action="store_true")
    options = parser.parse_args()
    folder = os.path.realpath(tempfile.mkdtemp(prefix="appifier-check-"))
    password = FIRST if options.encrypted else None
    app = App(options.app)
    extension = "." + app.document_extension()
    decoy = os.path.join(folder, "Decoy" + extension)
    place = Place(app, folder, decoy)
    volume, entries, trashed = os.path.join(folder, "volume"), [], ""

    def launch(library=None, environment={}):
        nonlocal app
        app = App(options.app, environment).launch(library)
        return app

    try:
        launch()
        app.send("create", path=decoy)
        app.wait_until_running(300)
        app.quit()

        # Open.
        library = place.path("One" + extension)
        launch().send("create", path=library, password=password)
        app.wait_until_running()
        if options.encrypted:
            entries.append(leaks.keychain_entry(app, library))
        add(app, "first")
        app.wait_for(lambda: app.javascript("document.cookie = 'kept=yes; max-age=99999'; localStorage.setItem('kept', 'too'); return true"), "the page", 20)
        old, library = library, place.path("Two" + extension)
        os.rename(old, library)
        follows(app, library)
        check(True, "the title and the icon follow a new name that was given in Terminal")
        place.leave_decoy(old)
        old, library = library, place.path("sub/Three" + extension)
        finder("move", old, library)
        follows(app, library)
        check(True, "and a move in Finder")
        place.leave_decoy(old)
        add(app, "after the move")
        check("already open" in app.refusal(library), "a second open is still refused")
        if options.encrypted:
            app.send("change-password")
            check(app.answer_password(SECOND) is None and leaks.library_key(library, SECOND, AGE), "the new password is in the moved library")
        app.send("restart")
        check(app.state()["state"] == "starting", "the services start again")
        old, library = library, place.path("Four" + extension)
        finder("move", old, library)
        place.leave_decoy(old)
        app.wait_until_running()
        follows(app, library)
        check(rows(app) == ["first", "after the move"], "moved again meanwhile, and all data is there")
        add(app, "after the restart")

        # A parent folder, about which macOS does not tell.
        old, library = library, place.path("parent/Four" + extension)
        os.rename(old, library)
        follows(app, library)
        old, library = library, place.path("renamed parent") + "/Four" + extension
        os.rename(os.path.dirname(old), os.path.dirname(library))
        app.wait_for(lambda: same(app.state()["path"], library), "the window to follow", 10)
        place.leave_decoy(old)
        app.send("restart")
        app.wait_until_running()
        check(len(rows(app)) == 3, "it also follows when the folder around it is renamed")
        app.quit()
        place.check_decoys()
        expected = {"Info.json", "data.asif", "lock"} | ({"Key.age", "Web.sealed"} if options.encrypted else set())
        check(set(os.listdir(library)) == expected, "the library has the files it should, and no others")

        # Starting.
        launch(library)
        old, library = library, place.path("Five" + extension)
        app.wait_for(lambda: app.state()["state"] == "starting", "the start", 10, 0.02)
        os.rename(old, library)
        place.leave_decoy(old)
        app.wait_until_running()
        follows(app, library)
        check(rows(app) == ["first", "after the move", "after the restart"], "moved while it was starting, and all data is there")
        stored = app.wait_for(lambda: app.javascript("return [document.cookie, localStorage.getItem('kept')]"), "the page", 20)
        check(stored == ["kept=yes", "too"], "cookies and local storage survived all moves")
        add(app, "while starting")
        app.quit()

        # Closed.
        old, library = library, place.path("elsewhere/Six" + extension)
        os.rename(old, library)
        launch(environment={"APPIFIER_REOPEN": "1"})
        app.wait_until_running()
        follows(app, library)
        check(len(rows(app)) == 4, "moved while closed, and the app finds it by itself when it starts")
        check(same(app.send("recent")[0], library), "it is the first of the recent documents, at its new place")
        app.quit()
        old, library = library, place.path("elsewhere/Six again" + extension)
        os.rename(old, library)
        launch()
        app.send("open", path=app.send("recent")[0])  # What the menu Open Recent does. It is only filled for a real click.
        app.wait_until_running()
        follows(app, library)
        check(len(rows(app)) == 4, "moved while closed, and opened from the list of recent documents")

        # Copies of an open library.
        app.javascript(f"window.go = true; (async () => {{ let id = 1000; while (window.go) await fetch('/entries', {WRITE}) }})(); return true")
        time.sleep(1)
        before = len(rows(app))
        clone = place.path("Finder copy" + extension)
        subprocess.run(["cp", "-cR", library, clone], check=True)
        app.javascript("window.go = false; return true")
        total = len(rows(app))
        app.quit()
        launch(clone)
        app.wait_until_running()
        check(before <= len(rows(app)) <= total, f"a copy made on the same disk opens, with what was saved by then ({before} <= {len(rows(app))} <= {total} rows)")
        query(app, "create extension if not exists amcheck; select bt_index_check(oid, true) from pg_class where relname = 'entries_pkey'")
        app.quit()

        # The Trash.
        launch(library).wait_until_running()
        add(app, "before the trash")
        trashed = finder("trash", library)
        closes(app, ["is in the Trash"])
        launch(environment={"APPIFIER_REOPEN": "1"})
        time.sleep(1)
        check(".Trash" not in str(app.state().get("path")) and app.state()["windows"], "the app does not open it from there by itself")
        app.quit()
        library = place.path("Seven" + extension)
        os.rename(trashed, library)
        launch(library).wait_until_running()
        check(rows(app)[-1] == "before the trash", "taken out of the Trash, it has all data")

        # iCloud Drive.
        app.quit()
        launch(library, {"APPIFIER_SYNCED_FOLDER": "/Synced folder/"}).wait_until_running()
        add(app, "before iCloud")
        old, library = library, place.path("Synced folder/Seven" + extension)
        finder("move", old, library)
        closes(app, ["iCloud Drive"])
        old, library = library, place.path("Seven" + extension)
        os.rename(old, library)

        # Another disk. Finder copies, and then deletes the original.
        subprocess.run(["hdiutil", "create", "-quiet", "-size", "1g", "-type", "SPARSE", "-fs", "APFS", "-volname", "Check", volume], check=True)
        subprocess.run(["hdiutil", "attach", "-quiet", "-nobrowse", "-mountpoint", volume, volume + ".sparseimage"], check=True)
        launch(library).wait_until_running()
        check(rows(app)[-1] == "before iCloud", "moved out of there, it has all data")
        shutil.copytree(library, os.path.join(volume, "Seven" + extension))
        add(app, "after the copy")
        shutil.rmtree(library)
        closes(app, ["another disk", "Seven (recovered)"])
        library = place.path("Seven (recovered)" + extension)
        check_sealed(options, library)
        launch(library).wait_until_running()
        check(rows(app)[-1] == "after the copy", "the recovered library has what was added after the copy was made")

        # Deleted, and the app quits before it has noticed.
        add(app, "last")
        if options.encrypted:
            leaks.forget(entries[0])
        shutil.rmtree(library)
        os.kill(app.pid, 15)
        closes(app, ["was deleted", "(recovered) (recovered)"])
        library = place.path("Seven (recovered) (recovered)" + extension)
        check_sealed(options, library)
        launch(library)
        if options.encrypted:
            check(app.answer_password(SECOND) is None, "it still opens with its password")
        app.wait_until_running()
        check(rows(app)[-1] == "last", "nothing is lost when it is deleted right before the app quits")
        app.quit()

        # On the other disk itself.
        library = os.path.join(volume, "Eight" + extension)
        launch().send("create", path=library, password=password)
        app.wait_until_running()
        if options.encrypted:
            entries.append(leaks.keychain_entry(app, library))
        add(app, "external")
        old, library = library, os.path.join(volume, "Nine" + extension)
        os.rename(old, library)
        app.send("restart")
        app.wait_until_running()
        follows(app, library)
        check(rows(app) == ["external"], "libraries on another disk can be renamed too")
        app.quit()
        place.check_decoys()
        stray = [name for name in os.listdir(folder) if name.startswith(".") and name != ".DS_Store"]
        check(not stray, f"there are no stray files {stray or ''}")
    finally:
        if app.pid and app.is_alive():
            os.kill(app.pid, 9)
            app.wait_until_gone()
        for entry in entries:
            leaks.forget(entry)
        if os.path.exists(trashed):
            shutil.rmtree(trashed)
        if os.path.ismount(volume):
            subprocess.run(["hdiutil", "detach", "-quiet", "-force", volume])
        shutil.rmtree(folder)
    print("All checks passed.")


WRITE = "{method: 'POST', headers: {'Content-Type': 'application/json'}, body: JSON.stringify({id: id++, body: 'x'.repeat(500)})}"
AGE = os.environ.get("AGE", "age")
START = time.time()
main()
