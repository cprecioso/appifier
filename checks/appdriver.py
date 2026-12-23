"""Drives an app that was built with --automation. See AutomationServer.swift."""

import atexit
import json
import os
import shutil
import signal
import socket
import subprocess
import tempfile
import time


SCREEN = os.path.join(tempfile.gettempdir(), f"appifier-screen-{os.getpid()}")
atexit.register(lambda: os.path.exists(SCREEN) and os.remove(SCREEN))


class AppError(Exception):
    pass


class App:
    def __init__(self, bundle, environment={}):
        self.bundle = os.path.abspath(bundle)
        self.environment = environment
        self.folder = tempfile.mkdtemp(prefix="appifier-")
        atexit.register(shutil.rmtree, self.folder, ignore_errors=True)
        self.socket_path = os.path.join(self.folder, "control")
        self.connection = None
        self.pid = None

    def open(self, document=None):
        """Starts a new instance the way Finder does, optionally with a document."""
        command = ["open", "-n", "-a", self.bundle]
        command += ["--env", "APPIFIER_AUTOMATION_SOCKET=" + self.socket_path, "--env", "APPIFIER_DOWNLOADS=" + self.folder]
        for name, value in self.environment.items():
            command += ["--env", f"{name}={value}"]
        subprocess.run(command + ([document] if document else []), check=True)

    def launch(self, document=None):
        """Like open, and then takes control of the app."""
        self.open(document)
        deadline = time.time() + 20
        while True:
            try:
                connection = socket.socket(socket.AF_UNIX)
                connection.connect(self.socket_path)
                break
            except OSError:
                if time.time() > deadline:
                    raise AppError("the app did not start")
                time.sleep(0.1)
        connection.settimeout(120)
        self.connection = connection.makefile("rw")
        self.pid = self.state()["pid"]
        return self

    def alert_after_opening(self, document, timeout=30):
        """Opens a document in a new instance, and returns the text of the alert that
        it shows. Ends that instance."""
        self.open(document)
        deadline = time.time() + timeout
        while not os.path.exists(self.socket_path + ".alert"):
            if time.time() > deadline:
                raise AppError("the app did not show an alert")
            time.sleep(0.1)
        time.sleep(1)  # Let it appear, which must not disturb the other instance.
        # Only this instance has the socket open.
        pid = subprocess.run(["lsof", "-t", self.socket_path], capture_output=True, text=True).stdout.split()
        for identifier in pid:
            os.kill(int(identifier), signal.SIGKILL)
        with open(self.socket_path + ".alert") as file:
            return file.read()

    def send(self, command, **arguments):
        self.connection.write(json.dumps({"command": command, **arguments}) + "\n")
        self.connection.flush()
        try:
            line = self.connection.readline()
        except TimeoutError:
            # Usually an alert, which stops everything else.
            alert = self.socket_path + ".alert"
            raise SystemExit("The app does not answer. " + (open(alert).read() if os.path.exists(alert) else ""))
        if not line:
            raise AppError("the app went away")
        answer = json.loads(line)
        if "error" in answer:
            raise AppError(answer["error"])
        return answer["result"]

    def manifest(self):
        with open(os.path.join(self.bundle, "Contents/Resources/manifest.json")) as file:
            return json.load(file)

    def document_extension(self):
        return self.manifest()["app"]["documentExtension"]

    def frontend_service(self):
        return self.manifest()["frontend"]["service"]

    def frontend_port(self):
        return self.manifest()["frontend"]["port"]

    # An app can have several documents open. They are counted from 0.

    def state(self, document=0):
        return self.send("state", document=document)

    def javascript(self, code, document=0):
        """Runs the body of an async function in the page and returns its result."""
        return self.send("javascript", code=code, document=document)

    def wait_for(self, condition, what, timeout=120, interval=0.25):
        """Waits until condition() returns something true, and returns that."""
        deadline = time.time() + timeout
        error = None
        while time.time() < deadline:
            try:
                value = condition()
                if value:
                    return value
            except AppError as problem:
                error = problem
                if "went away" in str(problem):
                    raise
            time.sleep(interval)
        raise AppError(f"timed out waiting for {what} ({error}); state: {self.state()}")

    def wait_until_running(self, timeout=240, document=0):
        def running():
            state = self.state(document)
            if state["state"] == "failed":
                raise SystemExit("The app failed: " + state["message"])
            return state["state"] == "running" and state

        return self.wait_for(running, "the services", timeout)

    def read(self, window):
        """The words that are really on the screen in a window, and where. Needs the
        permission to record the screen."""
        if not os.path.exists(SCREEN):
            subprocess.run(["swiftc", "-o", SCREEN, os.path.join(os.path.dirname(os.path.abspath(__file__)), "screen.swift")], check=True)
        photo = os.path.join(self.folder, "window.png")
        subprocess.run(["screencapture", "-x", "-o", "-l", str(window), photo], capture_output=True)
        return json.loads(subprocess.run([SCREEN, photo], check=True, capture_output=True).stdout)

    def click(self, text):
        """Clicks the first thing in any window that starts with this text."""

        def find():
            words = ({"window": window["number"], **word} for window in self.send("windows") for word in self.read(window["number"]))
            return next((word for word in words if word["text"].startswith(text)), None)

        word = self.wait_for(find, f"“{text}” on the screen", 20)
        self.send("click", window=word["window"], x=word["x"], y=word["y"])

    def answer_password(self, password, repeated=None):
        """Answers the password dialog. Returns what is wrong, or None once it is gone."""
        self.wait_for(lambda: self.send("dialog"), "the password dialog", 20)
        self.send("answer-dialog", password=password, repeated=repeated or password)
        dialog = self.wait_for(lambda: (self.send("dialog") or {"problem": None, "busy": False}), "an answer", 20)
        while dialog["busy"]:
            time.sleep(0.1)
            dialog = self.send("dialog") or {"problem": None, "busy": False}
        return dialog["problem"]

    def listeners(self):
        """TCP listeners of the app and of the virtual machine process it uses."""
        pids = [str(self.pid)] + self.vm_pids()
        output = subprocess.run(
            ["lsof", "-nP", "-a", "-iTCP", "-sTCP:LISTEN", "-Fn", "-p", ",".join(pids)], capture_output=True, text=True
        ).stdout
        return sorted({line[1:] for line in output.splitlines() if line.startswith("n")})

    def check_password(self):
        """Tries the app's port as another program on this Mac would, and returns what held."""

        def talk(data):
            with socket.create_connection(("127.0.0.1", self.state()["port"]), 5) as connection:
                connection.sendall(data)
                connection.shutdown(socket.SHUT_WR)
                answer = b""
                while more := connection.recv(4096):
                    answer += more
                return answer

        connect = b"\x05\x01\x00\x03\x0dlocalhost\x00\x50"
        page = b"GET / HTTP/1.1\r\nHost: localhost\r\n\r\n"
        wrong = b"\x01\x08appifier" + bytes([64]) + b"0" * 64
        attempts = [
            ("it does not answer to plain HTTP", page, b""),
            ("it refuses connections without a password", b"\x05\x01\x00" + connect + page, b"\x05\xff"),
            ("it refuses a wrong password", b"\x05\x01\x02" + wrong + connect + page, b"\x05\x02\x01\x01"),
        ]
        for text, data, expected in attempts:
            answer = talk(data)
            if answer != expected:
                raise SystemExit(f"FAILED: {text}: {answer[:200]}")
        return [text for text, _, _ in attempts]

    def vm_pids(self):
        """Virtual machine processes that have this app's open document."""
        output = subprocess.run(["ps", "-axo", "pid=,comm="], capture_output=True, text=True).stdout
        candidates = [line.split()[0] for line in output.splitlines() if "com.apple.Virtualization.VirtualMachine" in line]
        return [pid for pid in candidates if self._is_responsible_for(pid)]

    def _is_responsible_for(self, pid):
        # The VM process is an XPC service, so its parent is launchd. It has the
        # app's files open, though.
        files = subprocess.run(["lsof", "-nP", "-Fn", "-p", pid], capture_output=True, text=True).stdout
        return self.data_directory_name() in files

    def data_directory_name(self):
        return "/" + self.bundle_identifier() + "/"

    def bundle_identifier(self):
        plist = os.path.join(self.bundle, "Contents/Info.plist")
        return subprocess.run(
            ["plutil", "-extract", "CFBundleIdentifier", "raw", plist], capture_output=True, text=True, check=True
        ).stdout.strip()

    def is_alive(self):
        try:
            os.kill(self.pid, 0)
            return True
        except OSError:
            return False

    def wait_until_gone(self, timeout=90):
        deadline = time.time() + timeout
        while self.is_alive():
            if time.time() > deadline:
                raise AppError("the app did not quit")
            time.sleep(0.1)

    def quit(self):
        """Quits like the system does; the app gets time to stop its services."""
        started = time.time()
        os.kill(self.pid, signal.SIGTERM)
        self.wait_until_gone()
        return time.time() - started

    def kill(self):
        """Simulates a crash of the app and of its virtual machine."""
        vms = self.vm_pids()
        for pid in [str(self.pid)] + vms:
            try:
                os.kill(int(pid), signal.SIGKILL)
            except ProcessLookupError:
                pass
        self.wait_until_gone()
