#!/usr/bin/env python3
"""End-to-end check of a real Paperless app, driven through its own window.

    ./appifier build --automation --output build/check examples/paperless/appifier.yaml
    checks/paperless.py "build/check/Paperless Check.app" [--keep <folder>]

    ./appifier build --automation --output build/check checks/paperless-unencrypted.yaml
    checks/paperless.py "build/check/Paperless Check.app" --unencrypted

The first run downloads the images.
"""

import argparse
import os
import shutil
import tempfile
import time

import leaks
from appdriver import App

# Draws a page of text, so that only OCR can find the words, and gives it to the
# page's own file input, as if it was picked in the open panel.
UPLOAD = """
const canvas = document.createElement('canvas'); canvas.width = 1400; canvas.height = 700;
const g = canvas.getContext('2d'); g.fillStyle = '#fff'; g.fillRect(0, 0, 1400, 700);
g.fillStyle = '#000'; g.font = '56px Helvetica';
g.fillText('Invoice from %(word)s', 100, 160); g.fillText('Total 42 euros, thank you', 100, 320);
const blob = await new Promise(done => canvas.toBlob(done, 'image/png'));
const files = new DataTransfer(); files.items.add(new File([blob], '%(word)s.png', {type: 'image/png'}));
const input = document.querySelector('input[type=file]'); input.files = files.files;
window.sameDocument = true;
input.dispatchEvent(new Event('change', {bubbles: true})); return true
"""

PASSWORD = "correct horse battery"

DOCUMENTS = "return (await (await fetch('/api/documents/?ordering=id')).json()).results.map(d => ({id: d.id, title: d.title, content: d.content}))"


SETTINGS = "return (await (await fetch('/api/ui_settings/')).json())"


def step(text):
    print(f"[{time.time() - START:6.1f} s] {text}", flush=True)


def check(condition, text):
    if not condition:
        raise SystemExit(f"FAILED: {text}")
    step(f"ok: {text}")


def text_on_page(app):
    return app.javascript("return document.body.innerText")


def go_to(app, path, ready):
    """Loads a page and waits until the script expression `ready` is true in it."""
    app.javascript(f"window.isOldPage = true; location.href = '{path}'; return true")
    app.wait_for(lambda: app.javascript(f"return !window.isOldPage && !!({ready})"), f"{path} to load")


def upload(app, word):
    """Uploads through the dashboard and waits until the page itself says it is done."""
    go_to(app, "/dashboard", "document.querySelector('input[type=file]')")
    app.javascript(UPLOAD % {"word": word})
    # The page only learns about progress from its WebSocket. It does not poll.
    app.wait_for(
        lambda: app.javascript("return window.sameDocument && /Added: 1/.test(document.body.innerText)"),
        f"the live update about {word}",
        90,
    )


def check_signed_in(app, text):
    app.wait_for(lambda: "Dashboard" in text_on_page(app), "the dashboard", 60)
    user = app.javascript(SETTINGS)["user"]
    check(user["username"] == "admin" and user["is_superuser"], text)


def check_updates_are_off(app):
    """The page keeps the answer in the settings of the account, and only asks the
    server to look for updates when that is yes."""
    app.wait_for(lambda: app.javascript(SETTINGS)["settings"].get("update_checking", {}).get("enabled") is False, "the update setting", 20)
    check(app.javascript("return !document.querySelector('.version-check')"), "there is no question about update checks")
    seen = app.javascript("return performance.getEntriesByType('resource').map(e => e.name)")
    check(seen and not any("remote_version" in url for url in seen), "the page asked for no update check")
    check(all(url.startswith("http://paperless-check.localhost/") for url in seen), f"all {len(seen)} requests of the page went to Paperless")


def documents(app):
    return app.javascript(DOCUMENTS)


def has(app, word):
    return any(word.lower() in document["content"].lower() for document in documents(app))


def download(app, identifier):
    before = len(app.state()["downloads"])
    button = "[...document.querySelectorAll('button')].find(b => b.innerText.trim() === 'Download' && !b.disabled)"
    # The button is there before the document is, and then asks for nothing.
    go_to(app, f"/documents/{identifier}", f"document.querySelector('pngx-input-text input')?.value && {button}")
    app.javascript(f"({button}).click(); return true")
    path = app.wait_for(lambda: app.state()["downloads"][before:], "the download", 30)[0]
    try:
        with open(path, "rb") as file:
            return file.read()
    finally:
        os.remove(path)


def search_leaks(app, folder, needles, encrypted, when):
    """Looks for the first document and the secrets outside the virtual machine. In
    an unencrypted library they have to turn up, or the search is no good."""
    found, size = leaks.search(needles, leaks.places(app, folder), START)
    if encrypted:
        check(not found, f"while {when}: no text, document, secret or key in {size >> 20} MB of files {found or ''}")
        log = leaks.system_log(app, START)
        check(not [name for name, needle in needles.items() if needle in log], f"nor in {len(log) >> 10} kB of the system log")
    else:
        check(set(found) == set(needles), f"while {when}: all of {', '.join(needles)} can be read, as expected")


def check_listeners(app):
    port = app.state()["port"]
    listeners = app.listeners()
    check(listeners == [f"127.0.0.1:{port}"], f"the only TCP listener is {', '.join(listeners)}")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("app")
    parser.add_argument("--keep", help="folder for the library and screenshots, kept afterwards")
    parser.add_argument("--unencrypted", dest="encrypted", action="store_false", help="use a library without encryption, see paperless-unencrypted.yaml")
    parser.add_argument("--age", default="age", help="the age tool, for encrypted libraries")
    options = parser.parse_args()
    folder = os.path.abspath(options.keep or tempfile.mkdtemp(prefix="appifier-check-"))
    os.makedirs(folder, exist_ok=True)
    library = os.path.join(folder, "Check.paperlesslibcheck")
    screenshot = lambda name: app.send("screenshot", path=os.path.join(folder, name + ".png"))

    app = App(options.app).launch()
    try:
        screenshot("welcome")
        if options.encrypted:
            app.click("New ")
            window = app.wait_for(lambda: app.send("panel-open"), "the save dialog", 20)
            time.sleep(1)
            text = " ".join(word["text"] for word in app.read(window))
            check("Password:" in text and "Repeat:" in text, "the dialog for a new library asks for a password")
            for password, repeated in [("", ""), ("short", "short"), (PASSWORD, PASSWORD + "x")]:
                answer = app.send("fill-panel", path=library, password=password, repeated=repeated)
                check(answer["problem"] and app.send("panel-open") and not os.path.exists(library), "it refuses a bad password and stays open")
            check(app.send("fill-panel", path=library, password=PASSWORD)["problem"] == "", "it accepts a good password")
            app.wait_for(lambda: app.state()["state"] != "none", "the library", 900)
        else:
            app.send("create", path=library)
        app.wait_until_running(900)
        check(os.path.isdir(library), "a new library was created and Paperless started")
        check(len(app.state()["windows"]) == 1, "the welcome window made way for the library")
        check_signed_in(app, "the new library opened signed in, without a question")
        check_updates_are_off(app)
        check(app.vm_pids() != [], "found the virtual machine process")
        check_listeners(app)
        for text in app.check_password():
            check(True, text)

        upload(app, "Zanzibar")
        check(True, "the page announced the finished document through its WebSocket")
        app.wait_for(lambda: has(app, "Zanzibar"), "OCR", 30)
        check(True, "OCR found the words in the uploaded picture")
        screenshot("dashboard")
        first = documents(app)[0]["id"]
        original = download(app, first)
        check(len(original) > 1000, f"downloaded the document ({len(original)} bytes)")
        screenshot("document")

        environment = app.send("run", service="webserver", arguments=["printenv", "PAPERLESS_SECRET_KEY", "PAPERLESS_DBPASS"])["output"].split()
        middle = len(original) // 2
        needles = {"text": b"Invoice from Zanzibar", "document": original[middle : middle + 64], "secret key": environment[0].encode()}
        if options.encrypted:
            key = leaks.library_key(library, PASSWORD, options.age)
            needles |= {"password": PASSWORD.encode()} | leaks.spellings("library key", key) | leaks.spellings("disk key", leaks.disk_key(key))
        app.send("run", service="webserver", arguments=["sync"])
        search_leaks(app, folder, needles, options.encrypted, "open")

        alert = App(options.app).alert_after_opening(library)
        check("already open" in alert, "a second open is refused: " + alert.replace("\n", " "))
        check(has(app, "Zanzibar"), "the first window is not affected")

        for service in ["webserver", "db", "broker"]:
            app.send("crash", service=service)
            app.wait_for(lambda: app.state()["services"][service]["restarts"] == 1, f"{service} to restart", 30)
        app.wait_for(lambda: has(app, "Zanzibar"), "Paperless after the crashes", 120)
        check(True, "webserver, db and broker came back after a crash")
        app.wait_for(lambda: app.state()["services"]["webserver"]["health"] == "healthy", "a healthy webserver", 60)
        upload(app, "Reykjavik")
        check(has(app, "Reykjavik"), "a document can be added after the crashes")

        app.javascript("location.href = '/accounts/logout/'; return true")
        time.sleep(2)
        check_signed_in(app, "logging out signs in again")

        seconds = app.quit()
        check(True, f"quit after a clean shutdown of {seconds:.1f} s")
        check(app.vm_pids() == [], "no virtual machine is left")
        search_leaks(app, folder, needles, options.encrypted, "closed")

        app = App(options.app).launch(library)
        app.wait_until_running()
        app.wait_for(lambda: has(app, "Zanzibar") and has(app, "Reykjavik"), "the documents")
        check(app.send("dialog") is None, "reopened with both documents, without a question")
        check_signed_in(app, "still signed in")
        check(download(app, first) == original, "the first document is still identical")

        upload(app, "Valparaiso")
        app.kill()
        check(True, "killed the app and its virtual machine with SIGKILL right after an upload")
        app = App(options.app).launch(library)
        app.wait_until_running()
        app.wait_for(lambda: all(has(app, word) for word in ["Zanzibar", "Reykjavik", "Valparaiso"]), "the documents")
        check(download(app, first) == original, "after the kill all documents are there and the first is identical")
        upload(app, "Casablanca")
        check(has(app, "Casablanca"), "a document can be added after the kill")
        check_listeners(app)
        screenshot("after-kill")
        app.send("close")
        app.wait_until_gone()
        check(app.vm_pids() == [], "closing the window stops everything and quits the app")

        app = App(options.app, {"APPIFIER_FIREWALL": "offline"}).launch(library)
        app.wait_until_running()
        check_signed_in(app, "opens signed in when the services cannot reach any network")
        upload(app, "Montevideo")
        check(has(app, "Montevideo"), "a document can be added then too")
    finally:
        if app.is_alive():
            app.quit()
        if options.encrypted and os.path.exists(library):
            leaks.forget(leaks.keychain_entry(app, library))
        if not options.keep:
            shutil.rmtree(folder)
    print("All checks passed.")


START = time.time()
main()
