#!/usr/bin/env python3
"""Compares how long Paperless takes to import documents in both disk sync modes.

    ./appifier build --automation --disk-sync full  --output build/full  examples/paperless/appifier.yaml
    ./appifier build --automation --disk-sync fsync --output build/fsync examples/paperless/appifier.yaml
    checks/measure_import.py "build/full/Paperless Check.app" "build/fsync/Paperless Check.app"

Every measurement starts with a new library and imports the same documents: half
pictures that need OCR, half text files. The two apps take turns.
"""

import argparse
import os
import re
import shutil
import statistics
import tempfile
import time

from appdriver import App

SIGN_UP = """
for (const [name, value] of Object.entries({username: 'admin', password1: 'only-for-this-check', password2: 'only-for-this-check'}))
    document.querySelector(`input[name=${name}]`).value = value;
document.querySelector('form').submit(); return true
"""

UPLOAD = """
const csrf = document.cookie.match(/csrftoken[^=]*=([^;]+)/)[1];
const files = [];
for (let i = 0; i < %d; i++) {
    const lines = Array.from({length: 24}, (_, n) => `Document ${i} line ${n}: the quick brown fox owes ${i * 31 + n * 7} euros`);
    if (i %% 2) { files.push(new File([lines.join('\\n')], `text-${i}.txt`, {type: 'text/plain'})); continue }
    const canvas = document.createElement('canvas'); canvas.width = 1654; canvas.height = 2339;
    const g = canvas.getContext('2d'); g.fillStyle = '#fff'; g.fillRect(0, 0, 1654, 2339);
    g.fillStyle = '#000'; g.font = '36px Helvetica'; lines.forEach((line, n) => g.fillText(line, 120, 200 + n * 80));
    files.push(new File([await new Promise(done => canvas.toBlob(done, 'image/png'))], `scan-${i}.png`, {type: 'image/png'}));
}
window.started = performance.now();
for (const file of files) {
    const form = new FormData(); form.append('document', file);
    const answer = await fetch('/api/documents/post_document/', {method: 'POST', body: form, headers: {'X-CSRFToken': csrf}});
    if (!answer.ok) throw new Error('upload failed: ' + answer.status);
}
while ((await (await fetch('/api/documents/?page_size=1')).json()).count < files.length) await new Promise(done => setTimeout(done, 100));
return (performance.now() - window.started) / 1000
"""


def measure(bundle, count):
    folder = tempfile.mkdtemp(prefix="appifier-check-")
    app = App(bundle).launch()
    try:
        app.send("create", path=os.path.join(folder, "Measure.paperlesslibcheck"))
        app.wait_until_running(900)
        app.wait_for(lambda: app.javascript("return !!document.querySelector('input[name=password1]')"), "the sign-up form")
        app.javascript(SIGN_UP)
        app.wait_for(lambda: app.javascript("return document.body.innerText.includes('Dashboard')"), "the dashboard")
        time.sleep(3)  # Let the first page finish loading.
        seconds = app.javascript(UPLOAD % count)
        test = "/usr/lib/postgresql/18/bin/pg_test_fsync -s 1 -f /var/lib/postgresql/test; rm -f /var/lib/postgresql/test"
        output = app.send("run", service="db", arguments=["bash", "-c", test])["output"]
        flush = float(re.search(r"fdatasync .*?(\d+) usecs", output).group(1)) / 1000
        return seconds, flush
    finally:
        app.quit()
        shutil.rmtree(folder)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("apps", nargs="+")
    parser.add_argument("--documents", type=int, default=20)
    parser.add_argument("--runs", type=int, default=3)
    options = parser.parse_args()
    results = {app: [] for app in options.apps}
    for number in range(options.runs):
        # Alternate the order, so that neither always goes first.
        for app in options.apps if number % 2 == 0 else reversed(options.apps):
            seconds, flush = measure(app, options.documents)
            results[app].append(seconds)
            print(f"{app}: {options.documents} documents in {seconds:.1f} s, {flush:.2f} ms per flush", flush=True)
    for app, seconds in results.items():
        print(f"{app}: median {statistics.median(seconds):.1f} s, {statistics.median(seconds) / options.documents:.2f} s per document")


main()
