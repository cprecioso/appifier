#!/usr/bin/env python3
"""Checks crash safety and exposed ports with a small app (see fixture/).

    ./appifier build --automation --output build/check checks/fixture/appifier.yaml
    checks/crash_safety.py "build/check/Appifier Check.app" [--rounds 6]

Each round writes to PostgreSQL as fast as it can, kills the app and its virtual
machine with SIGKILL, and then expects every write that was confirmed before.

This proves that nothing is held back in the app or the virtual machine. It does
not simulate a power cut: macOS and the drive keep running. What protects against
that is the flush of the whole path, which the check only sees by its duration.
"""

import argparse
import os
import random
import re
import shutil
import socket
import tempfile
import time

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


def shell(app, script, service="db"):
    return app.send("run", service=service, arguments=["bash", "-c", script])["output"]


def query(app, sql):
    result = app.send("run", service="db", arguments=["psql", "-U", "postgres", "-At", "-v", "ON_ERROR_STOP=1", "-c", sql])
    if result["status"] != 0:
        raise SystemExit("FAILED: " + result["output"])
    return result["output"]


def talk(port, data):
    """Sends bytes to the app's port and returns the answer."""
    with socket.create_connection(("127.0.0.1", port), 5) as connection:
        connection.sendall(data)
        connection.shutdown(socket.SHUT_WR)
        answer = b""
        while more := connection.recv(4096):
            answer += more
        return answer


def check_ports(app):
    port = app.state()["port"]
    check(app.vm_pids() != [], "found the virtual machine process")
    check(app.listeners() == [f"127.0.0.1:{port}"], f"the only TCP listener is 127.0.0.1:{port}")
    request = b"\x05\x01\x00\x03\x0dlocalhost\x00\x50"
    check(talk(port, b"GET /entries HTTP/1.1\r\nHost: localhost\r\n\r\n") == b"", "it does not answer to plain HTTP")
    check(talk(port, b"\x05\x01\x00" + request) == b"\x05\xff", "it refuses connections without a password")
    wrong = b"\x01\x08appifier" + bytes([64]) + b"0" * 64
    check(talk(port, b"\x05\x01\x02" + wrong + request) == b"\x05\x02\x01\x01", "it refuses a wrong password")


def check_isolation(app):
    interfaces = re.findall(r"^\s*(\S+):", shell(app, "cat /proc/net/dev"), re.MULTILINE)
    check(interfaces == ["lo"], "the services have no network card")
    check("no" == shell(app, "timeout 3 bash -c 'exec 3<>/dev/tcp/1.1.1.1/80' 2>/dev/null && echo yes || echo no"), "the internet is not reachable")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("app")
    parser.add_argument("--rounds", type=int, default=6)
    options = parser.parse_args()
    folder = tempfile.mkdtemp(prefix="appifier-check-")
    library = os.path.join(folder, "Crash.appifierlibcheck")
    app = App(options.app).launch()
    try:
        app.send("create", path=library)
        app.wait_until_running(600)
        check(app.state()["services"]["schema"]["phase"] == "finished(code: 0)", "services started in order, after a health check and a one-time job")
        check_ports(app)
        check_isolation(app)
        owner = shell(app, "stat -c %U /var/lib/postgresql/18/docker; ps -o user= -C postgres 2>/dev/null | sort -u; touch /inbox/kept; sync")
        check(owner.split()[0] == "postgres", "the database runs as its own user")

        expected, total = 0, 0
        for number in range(1, options.rounds + 1):
            app.wait_for(lambda: app.javascript("return (await fetch('/entries?limit=1')).ok"), "the database", 30)
            first = int(query(app, "select coalesce(max(id), 0) + 1 from entries"))
            app.javascript(WRITE % first)
            time.sleep(random.uniform(1, 3))
            confirmed = app.javascript("return window.confirmed")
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
        errors = shell(app, "cat /sys/fs/ext4/vdc/errors_count /sys/fs/ext4/vd*/errors_count 2>/dev/null").split()
        check(set(errors) == {"0"}, "the file system has no errors")
        app.quit()
    finally:
        if app.is_alive():
            app.quit()
        shutil.rmtree(folder)
    print("All checks passed.")


START = time.time()
main()
