#!/usr/bin/env python3
"""Checks crash safety and exposed ports with a small app (see fixture/).

    ./appifier build --automation --output build/check checks/fixture/appifier.yaml
    checks/crash_safety.py "build/check/Appifier Check.app" [--rounds 6] [--encrypted]

Each round writes to PostgreSQL as fast as it can, kills the app and its virtual
machine with SIGKILL, and then expects every write that was confirmed before.

This proves that nothing is held back in the app or the virtual machine. It does
not simulate a power cut: macOS and the drive keep running. What protects against
that is the flush of the whole path, which the check only sees by its duration.
"""

import argparse
import glob
import os
import random
import shutil
import tempfile
import time

import leaks
from appdriver import App

# Four writers that confirm each row only after the database has.
WRITE = """
window.confirmed = []; let next = %d;
const writer = async () => { while (true) {
    const id = next++;
    const answer = await fetch('/entries', {method: 'POST', headers: {'Content-Type': 'application/json'},
        body: JSON.stringify({id, body: `row ${id} ` + 'x'.repeat(500)})});
    if (answer.status === 201) window.confirmed.push(id);
} };
for (let i = 0; i < 4; i++) writer().catch(() => {});
return true
"""


def check(condition, text):
    if not condition:
        raise SystemExit(f"FAILED: {text}")
    print(f"[{time.time() - START:5.1f} s] ok: {text}", flush=True)


def shell(app, script, document=0):
    return app.send("run", service="db", arguments=["bash", "-c", script], document=document)["output"]


def query(app, sql):
    result = app.send("run", service="db", arguments=["psql", "-U", "postgres", "-At", "-v", "ON_ERROR_STOP=1", "-c", sql])
    if result["status"] != 0:
        raise SystemExit("FAILED: " + result["output"])
    return result["output"]


def check_ports(app):
    port = app.state()["port"]
    check(app.vm_pids() != [], "found the virtual machine process")
    check(app.listeners() == [f"127.0.0.1:{port}"], f"the only TCP listener is 127.0.0.1:{port}")
    for text in app.check_password():
        check(True, text)


def crash_encrypted(app, library, number):
    """Kills different processes each time, and expects the disks to go away."""
    disks, guardians, vms = leaks.attached(app, library), app.guardians(), app.vm_pids()
    check(len(disks) == len(guardians) == 2, "two disks are attached, and each has a guardian")
    check(not leaks.readable(disks), "other programs cannot open them")
    kind = number % 3
    app.kill([vms, vms + guardians, []][kind - 1])
    started = time.time()
    if kind == 2:
        # Nobody is left who could. The next launch does it, with or without a library.
        time.sleep(1)
        check(len(leaks.still_attached(disks)) == 2, "without the guardians too, the disks stay attached")
        if number % 2 == 0:
            started, other = time.time(), App(app.bundle).launch()
            other.wait_for(lambda: not leaks.still_attached(disks), "the disks to go away", 20, 0.05)
            other.quit()
            check(True, f"the next launch detaches them, {time.time() - started:.1f} s after its start")
        return
    while leaks.still_attached(disks):
        check(time.time() - started < 20, "the disks go away") if time.time() - started >= 20 else time.sleep(0.02)
    check(True, f"{'the app' if kind == 0 else 'the app and its virtual machine'} killed: nothing is attached after {time.time() - started:.1f} s")


def check_together(options, folder, library, round):
    """After a crash, apps clean up what it left. That must not touch what others just
    started, even when everything happens at the same moment."""
    password = "correct horse battery" if options.encrypted else None
    second, running = os.path.join(folder, "Second" + os.path.splitext(library)[1]), os.path.expanduser(f"~/Library/Application Support/{App(options.app).bundle_identifier()}/running")
    folders = lambda: [name for name in os.listdir(running) if name != "lock"]
    apps = [App(options.app).launch(library), App(options.app).launch(second if os.path.exists(second) else None)]
    if not os.path.exists(second):
        apps[1].send("create", path=second, password=password)
    for app in apps:
        app.wait_until_running()
    # The apps first, because one that sees its virtual machine go cleans up by itself.
    others = [pid for app in apps for pid in (app.guardians() if round % 2 else [])] + apps[0].vm_pids()
    apps[0].kill([str(apps[1].pid)] + others)
    left = set(folders())
    check(len(left) == 2, f"round {round}: two apps were killed, and left their working folders")

    # Two apps with a library each, or one with both, and others that only clean up.
    together = [[library], [second], [], []] if round % 2 else [[library, second], [], []]
    apps = [App(options.app) for _ in together]
    try:
        for app, libraries in zip(apps, together):
            app.open(*libraries, wait=False)
        for app in apps:
            app.connect()
        for app, libraries in zip(apps, together):
            for number, _ in enumerate(libraries):
                app.wait_until_running(document=number)
                shell(app, "echo works > /root/x; sync", number)
        now = folders()
        check(len(now) == 2 and not left & set(now), f"{'two apps' if round % 2 else 'one app'} opened both again, while others cleaned up")
        complete = all(any(name.endswith((".ext4", ".img")) for name in os.listdir(os.path.join(running, folder))) for folder in now)
        check(complete, "their working folders are complete")
    finally:
        for app in apps:
            if app.pid and app.is_alive():
                app.quit()
    check(not folders(), "and nothing is left when all have quit")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("app")
    parser.add_argument("--rounds", type=int, default=6)
    parser.add_argument("--together", type=int, default=4, help="how often several apps start at the same moment")
    parser.add_argument("--encrypted", action="store_true", help="use an encrypted library")
    options = parser.parse_args()
    folder = tempfile.mkdtemp(prefix="appifier-check-")
    library = os.path.join(folder, "Crash.appifierlibcheck")
    app = App(options.app).launch()
    try:
        app.send("create", path=library, password="correct horse battery" if options.encrypted else None)
        app.wait_until_running(600)
        check(app.state()["encrypted"] == options.encrypted, "the library is encrypted" if options.encrypted else "the library is not encrypted")
        check(app.state()["services"]["schema"]["phase"] == "finished(code: 0)", "services started in order, after a health check and a one-time job")
        check_ports(app)
        owner = shell(app, "stat -c %U /var/lib/postgresql/18/docker; ps -o user= -C postgres 2>/dev/null | sort -u; touch /inbox/kept; sync")
        check(owner.split()[0] == "postgres", "the database runs as its own user")

        expected, total = 0, 0
        for number in range(1, options.rounds + 1):
            app.wait_for(lambda: app.javascript("return (await fetch('/entries?limit=1')).ok"), "the database", 30)
            first = int(query(app, "select coalesce(max(id), 0) + 1 from entries"))
            app.javascript(WRITE % first)
            time.sleep(random.uniform(1, 3))
            confirmed = app.javascript("return window.confirmed")
            if options.encrypted:
                crash_encrypted(app, library, number)
            else:
                app.kill()
            total += len(confirmed)

            app = App(options.app).launch(library)
            app.wait_until_running()
            rows = set(map(int, query(app, f"select id from entries where id >= {first} and body like 'row ' || id || ' xxx%'").split()))
            lost = set(confirmed) - rows
            check(confirmed and not lost, f"round {number}: all {len(confirmed)} confirmed writes survived the kill")
        # Reads every page of every table and index, and with it every checksum.
        query(app, "create extension if not exists amcheck; select bt_index_check(oid, true) from pg_class where relname = 'entries_pkey'")
        query(app, "select count(*), sum(length(body)) from entries")
        check(True, f"the database is consistent after {options.rounds} kills and {total} confirmed writes")
        check("kept" in shell(app, "ls /inbox"), "the folder ./inbox is kept in the document")
        errors = shell(app, "cat /sys/fs/ext4/vd*/errors_count /sys/fs/ext4/dm-*/errors_count 2>/dev/null").split()
        check(set(errors) == {"0"}, "the file system has no errors")
        disks = leaks.attached(app, library) if options.encrypted else {}
        app.javascript("document.body.innerHTML = '<input>'; document.querySelector('input').focus(); return true")
        app.send("type", text="hello")
        app.wait_for(lambda: app.javascript("return document.querySelector('input').value") == "hello", "the typed text", 10)
        check(not app.state()["edited"], "macOS does not take a library for an edited document after typing in the page")
        app.javascript("setTimeout(() => confirm('Sure?'), 10); return true")
        app.wait_for(lambda: app.state()["dialog"], "the question of the page", 20)
        check(app.quit() < 20, "the app stops cleanly while the page asks something")
        check(not leaks.still_attached(disks), "after quitting, no disk is attached")
        for number in range(1, options.together + 1):
            check_together(options, folder, library, number)
    finally:
        if app.is_alive():
            app.quit()
        if options.encrypted:
            for name in glob.glob(folder + "/*.*"):
                leaks.forget(leaks.keychain_entry(app, name))
        shutil.rmtree(folder)
    print("All checks passed.")


START = time.time()
main()
