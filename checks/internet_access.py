#!/usr/bin/env python3
"""Checks that `internet: true` lets services out, but nobody in.

    ./appifier build --automation --output build/check checks/fixture/appifier-online.yaml
    checks/internet_access.py "build/check/Appifier Online Check.app"

A second virtual machine on the same network tries to connect to the services,
because macOS does not let scripts on the Mac do so without the Local Network
permission. A first run without the firewall proves that it could.

With --from-mac, this script itself tries too. Run that from Terminal, or allow
the program you run it from in System Settings, Privacy & Security, Local Network.
"""

import argparse
import os
import shutil
import socket
import tempfile

from appdriver import App


def check(condition, text):
    if not condition:
        raise SystemExit(f"FAILED: {text}")
    print(f"ok: {text}", flush=True)


def shell(app, script):
    return app.send("run", service="db", arguments=["bash", "-c", script])["output"]


def addresses(app):
    """Every address of the virtual machine's network card, with each service's port."""
    found = [ip for ip in shell(app, "grep -B1 'host LOCAL' /proc/net/fib_trie | grep -oE '[0-9.]{7,}' | sort -u").split() if not ip.startswith("127.")]
    for line in shell(app, "cat /proc/net/if_inet6").splitlines():
        digits, *_, card = line.split()
        if card != "lo":
            text = ":".join(digits[i : i + 4] for i in range(0, 32, 4))
            found.append(f"[{text}%{card}]" if digits.startswith("fe8") else f"[{text}]")
    return [f"{address}:{port}" for address in found for port in (3000, 5432)]


def reachable_from_mac(address):
    host, port = address.rsplit(":", 1)
    try:
        socket.create_connection((host, int(port)), 4).close()
        return True
    except OSError as error:
        print(f"   {address} from the Mac: {error}")
        return False


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("app")
    parser.add_argument("--from-mac", action="store_true")
    options = parser.parse_args()
    folder = tempfile.mkdtemp(prefix="appifier-check-")
    library = os.path.join(folder, "Online.appifieronlinelibcheck")
    try:
        for firewall in ["off", "on"]:
            app = App(options.app, {"APPIFIER_FIREWALL": firewall}).launch(library if firewall == "on" else None)
            try:
                if firewall == "off":
                    app.send("create", path=library)
                app.wait_until_running(600)
                targets = addresses(app)
                results = app.send("neighbour", addresses=targets)
                mac = [reachable_from_mac(address) for address in targets if options.from_mac and "[" not in address]
                if firewall == "off":
                    open_ones = [address for address in targets if results[address] == "connected"]
                    hosts = lambda addresses: {address.rsplit(":", 1)[0] for address in addresses}
                    check(open_ones and hosts(open_ones) == hosts(targets), f"control: without the firewall, {', '.join(open_ones)} accept connections")
                    check(all(mac), "control: also from the Mac" if mac else "control: not tried from the Mac")
                else:
                    check(targets and all("timeout" in result for result in results.values()), f"with it, nobody can connect to {', '.join(targets)}")
                    check(not any(mac), "nor from the Mac" if mac else "not tried from the Mac")
                    check(not any("[" in address for address in targets), "IPv6 is off, because the kernel cannot filter it")
                answer = shell(app, "timeout 10 bash -c 'exec 3<>/dev/tcp/example.com/80; printf \"HEAD / HTTP/1.0\\r\\nHost: example.com\\r\\n\\r\\n\" >&3; head -1 <&3'")
                check("200" in answer, "services can use the internet, by name")
                check(app.javascript("return (await fetch('/entries')).status") == 200, "the page works")
                check(app.listeners() == [f"127.0.0.1:{app.state()['port']}"], "the app itself only listens on 127.0.0.1")
            finally:
                app.quit()
    finally:
        shutil.rmtree(folder)
    print("All checks passed.")


main()
