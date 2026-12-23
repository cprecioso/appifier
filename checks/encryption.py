#!/usr/bin/env python3
"""Checks encrypted libraries with a small app (see fixture/).

    ./appifier build --automation --output build/check checks/fixture/appifier.yaml
    checks/encryption.py "build/check/Appifier Check.app" [--age <age tool>] [--screenshots <folder>] [--sign <identity>]

Everything runs in temporary libraries. Their Keychain entries are removed again.
"""

import argparse
import hashlib
import os
import secrets
import shutil
import subprocess
import tempfile
import time

import leaks
from appdriver import App, AppError

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FIRST, SECOND = "correct horse battery", "another fine password"
WORD = "Zanzibar" + secrets.token_hex(4)  # Other apps have names of cities in their files too.

# What the page stores in the browser, and a cookie that only the server can read.
STORE = """
document.cookie = 'plain=%(word)s-cookie; max-age=99999; path=/'; document.cookie = 'temporary=%(word)s-session; path=/';
localStorage.setItem('word', '%(word)s-storage');
return (await fetch('/rpc/set_cookie', {method: 'POST'})).status
"""
STORED = """
return {cookie: document.cookie, storage: localStorage.getItem('word'), hidden: await (await fetch('/rpc/get_cookie', {method: 'POST'})).json()}
"""
FUNCTIONS = """
create or replace function set_cookie() returns void language sql as $$
  select set_config('response.headers', '[{"Set-Cookie": "hidden=%s-hidden; HttpOnly; Max-Age=99999; Path=/; SameSite=Lax"}]', true) $$;
create or replace function get_cookie() returns text language sql as $$
  select current_setting('request.cookies', true)::json->>'hidden' $$;
notify pgrst, 'reload schema';
"""


def check(condition, text):
    if not condition:
        raise SystemExit(f"FAILED: {text}")
    print(f"[{time.time() - START:5.1f} s] ok: {text}", flush=True)


def query(app, sql, document=0):
    result = app.send("run", service="db", arguments=["psql", "-U", "postgres", "-At", "-v", "ON_ERROR_STOP=1", "-c", sql], document=document)
    if result["status"] != 0:
        raise SystemExit("FAILED: " + result["output"])
    return result["output"]


def write(app, word, document=0):
    query(app, f"insert into entries select coalesce(max(id), 0) + 1, 'text about {word}' from entries; checkpoint", document)


def words(app, document=0):
    return query(app, "select body from entries order by id", document)


def digest(path):
    with open(path, "rb") as file:
        return hashlib.file_digest(file, "sha256").digest()


def unencrypted(library):
    return lambda path: shutil.copyfile(os.path.join(library, "data.asif"), path)


def foreign(folder):
    """An image that Apple's tools encrypted with another key."""

    def damage(path):
        os.remove(path)
        arguments = ["diskutil", "image", "create", "blank", "--stdinpassphrase", "--encrypt", "--format", "ASIF", "--size", "64g", "--fs", "none", path]
        subprocess.run(arguments, input=b"another key", check=True, capture_output=True)

    return damage


def garbled(path):
    """Noise everywhere behind the header with the keys."""
    with open(path, "r+b") as file:
        file.seek(1 << 20)
        file.write(os.urandom(os.path.getsize(path) - (1 << 20)))


def read_dialog(app, how):
    """Opens the dialog for a new library like people do, and returns the words that are really in it."""
    app.click("New ") if how == "click" else app.send("new-panel")
    window = app.wait_for(lambda: app.send("panel-open"), "the save dialog", 20)
    time.sleep(1)
    return " ".join(word["text"] for word in app.read(window))


def strict_build(folder, sign):
    """The same app, but built to encrypt every new library."""
    subprocess.run([os.path.join(ROOT, "appifier"), "build", "--automation", "--output", folder, "--sign", sign,
                    os.path.join(ROOT, "checks/fixture/encrypted.yaml")], check=True, stdout=subprocess.DEVNULL)
    return os.path.join(folder, "Appifier Check.app")


def create(app, library, **fields):
    """Makes a library through the real dialog, and returns what the dialog said."""
    if not app.send("panel-open"):
        app.send("new-panel")
        app.wait_for(lambda: app.send("panel-open"), "the save dialog", 20)
        time.sleep(1)
    return app.send("fill-panel", path=library, **fields)["problem"].replace('UserFacingError(message: "', "").replace('", detail: "', " ").removesuffix('")')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("app")
    parser.add_argument("--age", default="age")
    parser.add_argument("--screenshots")
    parser.add_argument("--sign", default="-", help="the identity that the app was signed with")
    options = parser.parse_args()
    folder = tempfile.mkdtemp(prefix="appifier-check-")
    entries = []
    app = App(options.app)
    extension = app.document_extension()
    path = lambda name: os.path.join(folder, f"{name}.{extension}")
    plain, secret, copy = path("Plain"), path("Secret"), path("Copy")

    def screenshot(name):
        if options.screenshots:
            app.send("screenshot", path=os.path.join(os.path.abspath(options.screenshots), name + ".png"))

    try:
        app.launch()
        # The dialog for a new library.
        for how in ("click", "menu", "click"):
            check("Encrypt this library with a password" in read_dialog(app, how), f"the dialog offers encryption on the screen, opened by {how}")
            app.send("cancel-panel")
        check(create(app, plain) == "" and app.wait_until_running(300)["encrypted"] is False, "without the tick, the library is not encrypted")
        check(sorted(os.listdir(plain)) == ["Info.json", "data.asif", "lock"], "and it is made as before")
        write(app, "Plainville")
        query(app, FUNCTIONS % "Plainville")
        app.wait_for(lambda: app.javascript(STORE % {"word": "Plainville"}) in (200, 204), "the cookie function", 20)
        problem = create(app, secret, encrypt=True, password="short")
        check("too short" in problem and app.send("panel-open"), "a short password keeps the dialog open: " + problem)
        problem = create(app, secret, encrypt=True, password=FIRST, repeated=FIRST + "x")
        check("not the same" in problem and app.send("panel-open"), "so do two different ones: " + problem)
        check(not os.path.exists(secret), "and nothing was made")
        screenshot("save-dialog")
        check(create(app, secret, encrypt=True, password=FIRST) == "", "the dialog accepts a good password")
        app.wait_for(lambda: app.state(1)["state"] != "none", "the second library", 60)
        check(app.wait_until_running(document=1)["encrypted"], "with the tick, the library is encrypted")
        entries.append(leaks.keychain_entry(app, secret))
        check(leaks.has_keychain_entry(entries[-1]), "the Keychain has its key")

        # Two libraries at once.
        write(app, WORD, 1)
        check(WORD in words(app, 1) and WORD not in words(app), "both libraries are open at once, each with its own data")
        query(app, FUNCTIONS % WORD, 1)
        app.wait_for(lambda: app.javascript(STORE % {"word": WORD}, 1) in (200, 204), "the cookie function", 20)

        # What can be read from outside.
        password = app.send("run", service="db", arguments=["printenv", "POSTGRES_PASSWORD"], document=1)["output"]
        plain_password = app.send("run", service="db", arguments=["printenv", "POSTGRES_PASSWORD"])["output"]
        query(app, f"do $$ begin raise warning 'log about {WORD}'; end $$", 1)
        app.send("run", service="db", arguments=["sh", "-c", f"echo 'scratch about {WORD}' > /root/x; sync"], document=1)
        app.send("run", service="db", arguments=["sh", "-c", "echo 'scratch about Plainville' > /root/x; sync"])
        app.send("show-logs", document=1)
        app.wait_for(lambda: f"log about {WORD}" in app.send("shown-logs", document=1), "the logs", 20)
        check(True, "the app shows the logs of the encrypted library")
        key = leaks.library_key(secret, FIRST, options.age)
        check(len(key) == 32, "the age tool opens Key.age with the password")
        needles = {"text": WORD.encode(), "database password": password.encode(), "password": FIRST.encode()}
        needles |= leaks.spellings("library key", key) | leaks.spellings("disk key", leaks.disk_key(key))
        controls = {"text": b"text about Plainville", "scratch": b"scratch about Plainville", "database password": plain_password.encode()}

        def search(when):
            found, size = leaks.search(controls, leaks.places(app, folder), START)
            missing = set(controls) - set(found) - ({"scratch"} if when == "closed" else set())
            check(not missing, f"while {when}: the search finds what the other library leaves ({size >> 20} MB)")
            found, _ = leaks.search(needles, leaks.places(app, folder), START)
            check(not found, f"while {when}: nothing of the encrypted library can be read {found or ''}")

        disks = leaks.attached(app, secret)
        check(len(disks) == 2 and not leaks.readable(disks), "other programs cannot open its attached disks")
        search("open")
        app.quit()
        check(not leaks.still_attached(disks), "after quitting, they are detached")
        check(sorted(os.listdir(secret)) == ["Info.json", "Key.age", "Web.sealed", "data.asif", "lock"], "the closed library has only the files it should")
        search("closed")
        log = leaks.system_log(app, START)
        check(len(log) > 1000 and not [name for name, needle in needles.items() if needle in log], f"nor in the system log ({len(log) >> 10} kB)")

        # Opening again.
        app = App(options.app).launch(secret)
        app.wait_until_running()
        check(not app.state()["dialog"] and WORD in words(app), "it opens again without a question")
        stored = app.wait_for(lambda: app.javascript(STORED), "the page", 20)
        check(
            stored == {"cookie": f"plain={WORD}-cookie", "storage": f"{WORD}-storage", "hidden": f"{WORD}-hidden"},
            "cookies and local storage are still there, except for the cookie of the session",
        )

        # A new password.
        app.send("change-password")
        problem = app.answer_password("short")
        check("too short" in problem, "a new password has to be long enough too")
        screenshot("change-password")
        check(app.answer_password(SECOND) is None, "changed the password")
        check(leaks.library_key(secret, SECOND, options.age) == key, "the key is still the same")
        app.quit()

        # Like on another Mac: no Keychain entry.
        shutil.copytree(secret, copy)
        leaks.forget(entries[-1])
        check(not leaks.has_keychain_entry(entries[-1]), "removed the Keychain entry")
        app = App(options.app).launch(copy)
        problem = app.answer_password(FIRST)
        check("not right" in problem, "the old password is refused: " + problem)
        screenshot("wrong-password")
        check(app.answer_password(SECOND) is None, "the new one is accepted")
        app.wait_until_running()
        check(WORD in words(app), "the copy has the data")
        check(leaks.has_keychain_entry(entries[-1]), "and this Mac knows the key again")
        app.quit()

        # Changing your mind.
        leaks.forget(entries[-1])
        app = App(options.app).launch(copy)
        app.wait_for(lambda: app.state().get("dialog"), "the question for the password", 20)
        time.sleep(0.7)
        app.send("type", text="\x1b")
        app.wait_for(lambda: app.state()["state"] == "none" and "Welcome to" in app.text(), "the welcome window", 10)
        check(app.is_alive() and not os.path.exists(app.socket_path + ".alert"), "after Cancel, the app shows its welcome window and no error")
        app.quit()

        # Damage.
        with open(os.path.join(copy, "Key.age"), "r+b") as file:
            file.truncate(100)
        app = App(options.app).launch(copy)
        problem = app.answer_password(SECOND)
        check("key file is damaged" in problem, "a damaged key file: " + problem)
        app.quit()
        app = App(options.app).launch(secret)
        check(app.answer_password(SECOND) is None, "the original still opens")
        app.wait_until_running()
        app.send("change-password")
        app.wait_for(lambda: app.state()["dialog"], "the question for a new password", 20)
        check(app.quit() < 20, "the app stops cleanly while it asks for a password")
        app = App(options.app).launch(copy)
        check(app.answer_password(FIRST) is None, "with the Keychain entry, a library with a damaged key file opens and asks for a new password")
        check(leaks.library_key(copy, FIRST, options.age) == key, "which repairs the key file")
        app.wait_until_running()
        app.quit()

        disk = os.path.join(copy, "data.asif")
        for name, damage in {"unencrypted": unencrypted(plain), "foreign": foreign(folder), "garbled": garbled, "cut off": lambda path: os.truncate(path, 5 << 20)}.items():
            shutil.copyfile(os.path.join(secret, "data.asif"), disk)
            damage(disk)
            before = digest(disk)
            app = App(options.app).launch(copy)
            failed = app.wait_for(lambda: app.state()["state"] == "failed" and app.state(), "the failure", 60)
            check("damaged" in failed["message"] and "backup" in failed["message"], f"a disk that is {name} is reported: " + " ".join(failed["message"].split("\n")[:2]))
            check(not leaks.attached(app, copy), "and not left attached")
            app.quit()
            check(digest(disk) == before, "nor formatted or changed")

        # A new build of the app.
        # This one encrypts every new library.
        strict = strict_build(os.path.join(folder, "strict"), options.sign)
        app = App(strict).launch(secret)
        if options.sign == "-":
            check(app.answer_password(SECOND) is None, "when macOS keeps the key from a rebuilt app, the password still works")
        app.wait_until_running()
        check(not app.state()["dialog"] and WORD in words(app), "the rebuilt app opens the library" + (" without a question" if options.sign != "-" else ""))
        app.quit()

        # With `encrypted: true`.
        app = App(strict).launch()
        for how in ("click", "menu"):
            text = read_dialog(app, how)
            check("Password:" in text and "Repeat:" in text and "Encrypt this" not in text, f"with encrypted: true, the dialog always asks for a password, opened by {how}")
            if how == "click":
                app.send("cancel-panel")
        for fields in ({}, {"password": "short"}, {"password": FIRST, "repeated": SECOND}):
            problem = create(app, path("Strict"), **fields)
            check(problem and app.send("panel-open"), "it stays open: " + problem)
        try:
            app.send("create", path=path("Strict"))
            check(False, "it never makes a library without a password")
        except AppError as error:
            check("needs a password" in str(error) and not os.path.exists(path("Strict")), "it never makes a library without a password")
        check(create(app, path("Strict"), password=FIRST) == "", "it accepts a good password")
        app.wait_for(lambda: app.state()["state"] != "none", "the library", 60)
        check(app.wait_until_running()["encrypted"], "the library is encrypted")
        entries.append(leaks.keychain_entry(app, path("Strict")))
        app.quit()
        app = App(strict).launch(plain)
        check(app.wait_until_running()["encrypted"] is False and "Plainville" in words(app), "a library without encryption from before still opens")
        app.quit()
        subprocess.run([LSREGISTER, "-u", strict], capture_output=True)
    finally:
        if app.pid and app.is_alive():
            app.quit()
        for entry in entries:
            leaks.forget(entry)
        shutil.rmtree(folder)
    check(not any(map(leaks.has_keychain_entry, entries)), "removed the Keychain entries of the check")
    print("All checks passed.")


LSREGISTER = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
START = time.time()
main()
