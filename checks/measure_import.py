#!/usr/bin/env python3
"""Compares how long Paperless takes to import documents, with both disk sync modes
or with and without encryption.

    ./appifier build --automation --disk-sync full  --output build/full  examples/paperless/appifier.yaml
    ./appifier build --automation --disk-sync fsync --output build/fsync examples/paperless/appifier.yaml
    checks/measure_import.py "build/full/Paperless Check.app" "build/fsync/Paperless Check.app"

    checks/measure_import.py --encryption "build/full/Paperless Check.app"  # built from paperless-unencrypted.yaml

Every measurement starts with a new library and imports the same documents: half
pictures that need OCR, half text files. The two variants take turns.
"""

import argparse
import os
import re
import shutil
import statistics
import tempfile
import time

import leaks
from appdriver import App

UPLOAD = """
const csrf = (document.cookie.match(/csrftoken[^=]*=([^;]+)/) || [])[1];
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
    const answer = await fetch('/api/documents/post_document/', {method: 'POST', body: form, headers: csrf ? {'X-CSRFToken': csrf} : {}});
    if (!answer.ok) throw new Error('upload failed: ' + answer.status);
}
while ((await (await fetch('/api/documents/?page_size=1')).json()).count < files.length) await new Promise(done => setTimeout(done, 100));
return (performance.now() - window.started) / 1000
"""


def measure(bundle, count, is_encrypted):
    folder = tempfile.mkdtemp(prefix="appifier-check-")
    app = App(bundle).launch()
    try:
        library = os.path.join(folder, "Measure.paperlesslibcheck")
        app.send("create", path=library, password="correct horse battery" if is_encrypted else None)
        app.wait_until_running(900)
        app.wait_for(lambda: app.javascript("return document.body.innerText.includes('Dashboard')"), "the dashboard")
        time.sleep(3)  # Let the first page finish loading.
        seconds = app.javascript(UPLOAD % count)
        test = "/usr/lib/postgresql/18/bin/pg_test_fsync -s 1 -f /var/lib/postgresql/test; rm -f /var/lib/postgresql/test"
        output = app.send("run", service="db", arguments=["bash", "-c", test])["output"]
        flush = float(re.search(r"fdatasync .*?(\d+) usecs", output).group(1)) / 1000
        return seconds, flush
    finally:
        app.quit()
        if is_encrypted:
            leaks.forget(leaks.keychain_entry(app, library))
        shutil.rmtree(folder)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("apps", nargs="+")
    parser.add_argument("--documents", type=int, default=20)
    parser.add_argument("--runs", type=int, default=3)
    parser.add_argument("--encryption", action="store_true", help="measure every app with and without encryption")
    options = parser.parse_args()
    variants = [(app, encrypted) for app in options.apps for encrypted in ([False, True] if options.encryption else [False])]
    results = {variant: [] for variant in variants}
    name = lambda variant: variant[0] + (" (encrypted)" if variant[1] else "")
    for number in range(options.runs):
        # Alternate the order, so that neither always goes first.
        for variant in variants if number % 2 == 0 else reversed(variants):
            seconds, flush = measure(variant[0], options.documents, variant[1])
            results[variant].append(seconds)
            print(f"{name(variant)}: {options.documents} documents in {seconds:.1f} s, {flush:.2f} ms per flush", flush=True)
    for variant, seconds in results.items():
        print(f"{name(variant)}: median {statistics.median(seconds):.1f} s, {statistics.median(seconds) / options.documents:.2f} s per document")


main()
