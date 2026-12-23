#!/usr/bin/env python3
"""Checks that services can get out to the network, but nobody can get in.

    ./appifier build --automation --output build/check checks/fixture/appifier.yaml
    checks/network.py "build/check/Appifier Check.app" [--with <another app>]

A second virtual machine on the same network tries to connect to the services,
because macOS does not let scripts on the Mac do so without the Local Network
permission. A first run without the firewall proves that it could.

Then it opens two documents of the app at once, and one of another app if given.

With --from-mac, this script itself tries to connect too. Run that from Terminal,
or allow the program you run it from in System Settings, Privacy & Security,
Local Network.
"""

import argparse
import os
import shutil
import socket
import tempfile

import leaks
from appdriver import App

GET_OUT = r'''timeout 10 bash -c 'exec 3<>/dev/tcp/example.com/80; printf "HEAD / HTTP/1.0\r\nHost: example.com\r\n\r\n" >&3; head -1 <&3' 2>&1'''


def check(condition, text):
    if not condition:
        raise SystemExit(f"FAILED: {text}")
    print(f"ok: {text}", flush=True)


def shell(app, script, document=0, service="db"):
    return app.send("run", service=service, arguments=["sh", "-c", script], document=document)["output"]


def gets_out(app, document=0):
    return "200" in shell(app, GET_OUT, document)


def addresses(app, document=0, service="db"):
    """Every address of the virtual machine's network card."""
    show = "grep -B1 'host LOCAL' /proc/net/fib_trie | grep -oE '[0-9.]{7,}' | sort -u"
    found = [ip for ip in shell(app, show, document, service).split() if not ip.startswith("127.")]
    for line in shell(app, "cat /proc/net/if_inet6", document, service).splitlines():
        digits, *_, card = line.split()
        if card != "lo":
            text = ":".join(digits[i : i + 4] for i in range(0, 32, 4))
            found.append(f"[{text}%{card}]" if digits.startswith("fe8") else f"[{text}]")
    return found


def reachable_from_mac(address):
    host, port = address.rsplit(":", 1)
    try:
        socket.create_connection((host, int(port)), 4).close()
        return True
    except OSError as error:
        print(f"   {address} from the Mac: {error}")
        return False


def page_works(app, document=0):
    return app.javascript("return (await fetch('/entries')).status", document) == 200


def check_firewall(options, library):
    for firewall in ["off", "install"]:
        app = App(options.app, {"APPIFIER_FIREWALL": firewall}).launch(None if firewall == "off" else library)
        try:
            if firewall == "off":
                app.send("create", path=library, password=options.password)
            app.wait_until_running(600)
            hosts = addresses(app)
            targets = [f"{host}:{port}" for host in hosts for port in (3000, 5432)]
            results = app.send("neighbour", addresses=targets)
            mac = [reachable_from_mac(address) for address in targets if options.from_mac and "[" not in address]
            if firewall == "off":
                open_ones = [address for address in targets if results[address] == "connected"]
                check(hosts and all(any(address.startswith(host + ":") for address in open_ones) for host in hosts), f"control: without the firewall, {', '.join(open_ones)} accept connections")
                check(all(mac), "control: also from the Mac" if mac else "control: not tried from the Mac")
            else:
                check(targets and all("timeout" in result for result in results.values()), f"with it, nobody can connect to {', '.join(targets)}")
                check(not any(mac), "nor from the Mac" if mac else "not tried from the Mac")
                check(not any("[" in host for host in hosts), "IPv6 is off, because the kernel cannot filter it")
            check(gets_out(app), "services can use the internet, by name")
            check(page_works(app), "the page works")
            check(app.listeners() == [f"127.0.0.1:{app.state()['port']}"], "the app itself only listens on 127.0.0.1")
        finally:
            app.quit()


def check_failures(options, library):
    app = App(options.app, {"APPIFIER_FIREWALL": "broken"}).launch(library)
    try:
        state = app.wait_for(lambda: (state := app.state())["state"] in ("failed", "running") and state, "an answer", 60)
        check(state["state"] == "failed" and "could not be protected" in state["message"], "without a firewall, the app does not start")
        check(not any("running" in service["phase"] for service in state["services"].values()), "and neither do the services")
    finally:
        app.quit()
    app = App(options.app, {"APPIFIER_FIREWALL": "offline"}).launch(library)
    try:
        app.wait_until_running(60)
        check(not gets_out(app), "when the services cannot reach any network,")
        check(page_works(app), "the app opens and the page works")
    finally:
        app.quit()


def check_several(options, library, folder):
    app = App(options.app).launch(library)
    other = None
    try:
        app.wait_until_running()
        app.send("create", path=os.path.join(folder, "Second.appifierlibcheck"))
        app.wait_for(lambda: app.state(1)["state"] != "none", "the second document", 30)
        app.wait_until_running(document=1)
        app.javascript("await fetch('/entries', {method: 'POST', headers: {'Content-Type': 'application/json'}, body: '{\"id\": 1, \"body\": \"second\"}'})", 1)
        count = "return (await (await fetch('/entries')).json()).length"
        check([app.javascript(count, 0), app.javascript(count, 1)] == [0, 1], "two documents are open at once, each with its own data")
        check(gets_out(app, 0) and gets_out(app, 1), "both can use the internet")
        others = [f"{host} 5432" for host in addresses(app, 1)]
        if options.other:
            other = App(options.other).launch()
            other.send("create", path=os.path.join(folder, "Other." + other.document_extension()))
            other.wait_until_running(600)
            check(page_works(app, 0) and page_works(app, 1), "another app is open at the same time, and all pages work")
            service, port = other.state()["frontend"]
            others += [f"{host} {port}" for host in addresses(other, service=service)]
        for target in others:
            answer = shell(app, f"timeout 4 bash -c 'exec 3<>/dev/tcp/{target.replace(' ', '/')}' 2>/dev/null; echo $?").strip()
            check(answer != "0", f"the services of the first cannot connect to {target}")
    finally:
        if other:
            other.quit()
        app.quit()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("app")
    parser.add_argument("--with", dest="other", help="another app to open at the same time")
    parser.add_argument("--from-mac", action="store_true")
    parser.add_argument("--encrypted", dest="password", action="store_const", const="correct horse battery", help="use an encrypted library")
    options = parser.parse_args()
    folder = tempfile.mkdtemp(prefix="appifier-check-")
    library = os.path.join(folder, "First.appifierlibcheck")
    try:
        check_firewall(options, library)
        check_failures(options, library)
        check_several(options, library, folder)
    finally:
        if options.password:
            leaks.forget(leaks.keychain_entry(App(options.app), library))
        shutil.rmtree(folder)
    print("All checks passed.")


main()
