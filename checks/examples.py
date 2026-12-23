#!/usr/bin/env python3
"""End-to-end check of the other example apps, driven through their own windows.

    ./appifier build --automation --output build/check examples/memos/appifier.yaml
    checks/examples.py memos "build/check/Memos Check.app" [--keep <folder>]

For each app: make the first account, do the main thing the app is for, crash
every service, quit, reopen, and expect everything to be there.
"""

import argparse
import base64
import json
import os
import shutil
import tempfile
import time

import leaks
from appdriver import App, AppError

PASSWORD = "only-for-this-check"

# Helpers for the scripts below. Frameworks only notice values set this way.
HELPERS = """
const fill = (element, value) => {
    const type = element.tagName === 'TEXTAREA' ? HTMLTextAreaElement : HTMLInputElement;
    Object.getOwnPropertyDescriptor(type.prototype, 'value').set.call(element, value);
    for (const name of ['input', 'change']) element.dispatchEvent(new Event(name, {bubbles: true}));
};
const inputs = () => [...document.querySelectorAll('input:not([type=file]):not([type=hidden])')];
const button = text => [...document.querySelectorAll('button, a')].find(b => b.innerText.trim().startsWith(text) && !b.disabled);
const shows = text => document.body.innerText.includes(text);
const picture = part => [...document.images].some(i => i.src.includes(part) && i.naturalWidth > 100);
const post = async (path, body) => {
    const answer = await fetch(path, {method: 'POST', headers: {'Content-Type': 'application/json'}, body: JSON.stringify(body)});
    return answer.ok ? await answer.json() : null;
};
"""


class Page:
    """The page in the app's window. Pages navigate at any time, which ends the
    scripts in them, so scripts are short and all the waiting happens here."""

    def __init__(self, app):
        self.app = app

    def run(self, code):
        return self.app.javascript(HELPERS + code)

    def until(self, test, timeout=60):
        try:
            return self.app.wait_for(lambda: self.run(f"return !!({test})"), test, timeout)
        except AppError:
            print(self.run("return location.href + '\\n' + document.body.innerText.slice(0, 1000)"))
            raise

    def press(self, text):
        self.until(f"button({text!r})")
        time.sleep(0.5)  # The page may still be attaching its handlers.
        # Clicking can navigate, so answer first.
        self.run(f"const found = button({text!r}); setTimeout(() => found.click(), 50); return true")
        time.sleep(0.5)

    def fill(self, *values):
        self.until(f"inputs().length === {len(values)}")
        time.sleep(1)
        self.run(f"{json.dumps(values)}.forEach((value, i) => fill(inputs()[i], value)); return true")

    def go(self, path):
        self.run(f"setTimeout(() => location.href = {path!r}, 50); return true")
        self.until(f"location.pathname + location.search === {path!r} && document.readyState === 'complete'")


class Memos:
    extension = "memoslibcheck"

    def sign_up(self, page):
        page.fill("carol", PASSWORD)
        page.press("Create admin account")
        page.press("Skip")

    def act(self, page):
        page.until("document.querySelector('.memo-editor-root')")
        time.sleep(2)
        page.run("document.querySelector('.memo-editor-root').focus(); return document.execCommand('insertText', false, 'Remember Zanzibar')")
        page.press("Save")
        page.until("!document.querySelector('.memo-editor-root').innerText.includes('Zanzibar')")

    def verify(self, page):
        page.until("shows('Remember Zanzibar')")


class Karakeep:
    extension = "karakeeplibcheck"

    def sign_up(self, page):
        page.until("shows('Sign up')")
        page.go("/signup")
        page.fill("Carol", "carol@example.com", PASSWORD, PASSWORD)
        page.press("Sign up")
        page.until("location.pathname === '/dashboard/bookmarks'")

    def act(self, page):
        page.until("document.querySelector('textarea')")
        time.sleep(1)
        page.run("const text = document.querySelector('textarea'); text.focus(); fill(text, 'https://example.com'); return true")
        page.press("Save")

    def verify(self, page):
        page.go("/dashboard/bookmarks")
        # The title comes from the crawler, the picture from the Chrome service.
        page.until("shows('Example Domain')", 120)
        page.until("picture('/api/assets/')", 120)
        # Meilisearch answers this one. The word is only in the text of the page,
        # which is added to the index a little later than the title.
        time.sleep(5)
        page.go("/dashboard/search?q=documentation")
        page.until("shows('Example Domain')")


class Immich:
    extension = "immichlibcheck"
    photo = "/Library/User Pictures/Flowers/Yellow Daisy.heic"

    def sign_up(self, page):
        page.press("Getting Started")
        page.fill("admin@example.com", PASSWORD, PASSWORD, "Carol")
        page.press("Sign up")
        page.fill("admin@example.com", PASSWORD)
        page.press("Login")
        page.until("location.pathname.includes('onboarding')")
        for _ in range(20):
            if page.run("return location.pathname") == "/photos":
                return
            page.run("[...document.querySelectorAll('button')].filter(b => b.innerText.trim()).at(-1).click(); return true")
            time.sleep(1)
        raise SystemExit("FAILED: the introduction does not end")

    def act(self, page):
        with open(self.photo, "rb") as file:
            data = base64.b64encode(file.read()).decode()
        # WebKit has no file system entry for a file that a script made.
        page.run(f"""DataTransferItem.prototype.webkitGetAsEntry = () => null; const bytes = Uint8Array.from(atob('{data}'), c => c.charCodeAt(0));
            const files = new DataTransfer(); files.items.add(new File([bytes], 'daisy.heic', {{type: 'image/heic'}}));
            for (const name of ['dragenter', 'dragover', 'drop'])
                document.body.dispatchEvent(new DragEvent(name, {{bubbles: true, cancelable: true, dataTransfer: files}}));
            return true""")

    def verify(self, page):
        page.until("picture('/thumbnail')", 120)
        # The machine learning service answers this one, and first downloads its model.
        page.until("(await post('/api/search/smart', {query: 'a yellow flower'}))?.assets.items.length", 300)
        size = page.run("""const found = await post('/api/search/metadata', {});
            const file = await fetch(`/api/assets/${found.assets.items[0].id}/original`); return (await file.arrayBuffer()).byteLength""")
        if size != os.path.getsize(self.photo):
            raise SystemExit(f"FAILED: the original photo has {size} bytes")


def step(text):
    print(f"[{time.time() - START:6.1f} s] {text}", flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("example", choices=["memos", "karakeep", "immich"])
    parser.add_argument("app")
    parser.add_argument("--encrypted", action="store_true", help="use an encrypted library, although the example does not offer it")
    parser.add_argument("--keep", help="folder for the library and screenshots, kept afterwards")
    options = parser.parse_args()
    example = {"memos": Memos, "karakeep": Karakeep, "immich": Immich}[options.example]()
    folder = os.path.abspath(options.keep or tempfile.mkdtemp(prefix="appifier-check-"))
    os.makedirs(folder, exist_ok=True)
    library = os.path.join(folder, f"{options.example}.{example.extension}")

    app = App(options.app).launch()
    page = Page(app)
    screenshot = lambda name: app.send("screenshot", path=os.path.join(folder, f"{options.example}-{name}.png"))
    try:
        app.send("create", path=library, password="correct horse battery" if options.encrypted else None)
        app.wait_until_running(900)
        step("ok: started")
        example.sign_up(page)
        step("ok: made the first account")
        example.act(page)
        step("ok: did the main thing")
        example.verify(page)
        screenshot("done")
        port = app.state()["port"]
        if app.listeners() != [f"127.0.0.1:{port}"]:
            raise SystemExit(f"FAILED: listens on {app.listeners()}")
        step(f"ok: the app only listens on 127.0.0.1:{port}")

        services = [name for name, status in app.state()["services"].items() if status["phase"].startswith("running")]
        restarts = {name: app.state()["services"][name]["restarts"] for name in services}
        policies = {service["name"]: service["restart"]["policy"] for service in app.manifest()["services"]}
        for name in services:
            if policies[name] == "no":
                step(f"note: {name} has no restart policy, so it is not crashed")
                continue
            app.send("crash", service=name)
            app.wait_for(lambda: app.state()["services"][name]["restarts"] > restarts[name], f"{name} to restart", 30)
        app.wait_for(lambda: page.run("return (await fetch('/')).ok"), "the page after the crashes", 120)
        if any(policies[name] != "no" for name in services):
            step("ok: every service with a restart policy came back after a crash")

        step(f"ok: quit in {app.quit():.1f} s")
        old, library = library, os.path.join(folder, "moved", f"renamed.{example.extension}")
        os.makedirs(os.path.dirname(library), exist_ok=True)
        os.rename(old, library)
        app = App(options.app).launch(library)
        page = Page(app)
        app.wait_until_running()
        example.verify(page)
        screenshot("reopened")
        step("ok: renamed, moved and reopened, still logged in, with everything there")
        step(f"ok: quit in {app.quit():.1f} s")

        app = App(options.app, {"APPIFIER_FIREWALL": "offline"}).launch(library)
        page = Page(app)
        app.wait_until_running()
        example.verify(page)
        step("ok: everything is also there when the services cannot reach any network")
        app.quit()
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
