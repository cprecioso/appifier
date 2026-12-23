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
import traceback


SCREEN_SOURCE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "screen.swift")
SCREEN = os.path.join(tempfile.gettempdir(), f"appifier-screen-{int(os.path.getmtime(SCREEN_SOURCE))}")  # Kept, because it takes long to compile.


class AppError(Exception):
    pass


# However a check ends, no app stays open: leaving by an exception runs `App.stop`.
# A step is whatever happens between two messages to an app.
STEP_LIMIT, LIMIT = 3 * 60, 20 * 60
STARTED = time.time()


def next_step():
    signal.alarm(max(1, int(min(STEP_LIMIT, STARTED + LIMIT - time.time()))))


def give_up(number, frame):
    if number != signal.SIGALRM:
        raise SystemExit("Stopped.")
    raise SystemExit("FAILED: this took too long:\n" + "".join(traceback.format_stack(frame)))


for number in (signal.SIGALRM, signal.SIGTERM, signal.SIGHUP):
    signal.signal(number, give_up)
next_step()


class App:
    def __init__(self, bundle, environment={}):
        self.bundle = os.path.abspath(bundle)
        self.environment = environment
        self.folder = tempfile.mkdtemp(prefix="appifier-")
        atexit.register(shutil.rmtree, self.folder, ignore_errors=True)
        atexit.register(self.stop)
        self.socket_path = os.path.join(self.folder, "control")
        self.connection = None
        self.pid = None

    def open(self, *documents, wait=True):
        """Starts a new instance the way Finder does, optionally with documents. It
        stays in the background, so the Mac can be used meanwhile."""
        command = ["open", "-n", "-g", "-a", self.bundle]
        command += ["--env", "APPIFIER_AUTOMATION_SOCKET=" + self.socket_path, "--env", "APPIFIER_DOWNLOADS=" + self.folder]
        for name, value in self.environment.items():
            command += ["--env", f"{name}={value}"]
        process = subprocess.Popen(command + [document for document in documents if document])
        if wait and process.wait() != 0:
            raise AppError("the app could not be opened")

    def launch(self, document=None):
        """Like open, and then takes control of the app."""
        self.open(document)
        return self.connect()

    def connect(self):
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

    def refusal(self, document):
        """Opens a document in a new instance that should refuse it, and returns why."""
        other = App(self.bundle).launch(document)
        message = other.wait_for(lambda: other.state()["state"] == "failed" and other.state()["message"], "the refusal", 20)
        other.quit()
        return message

    def send(self, command, **arguments):
        next_step()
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

    def services(self):
        """What the app knows about its services."""
        with open(os.path.join(self.bundle, "Contents/Resources/services.json")) as file:
            return json.load(file)["services"]

    def info(self, key):
        plist = os.path.join(self.bundle, "Contents/Info.plist")
        return subprocess.run(["plutil", "-extract", key, "raw", plist], capture_output=True, text=True, check=True).stdout.strip()

    def document_extension(self):
        return self.info("UTExportedTypeDeclarations.0.UTTypeTagSpecification.public\\.filename-extension.0")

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

        state = self.wait_for(running, "the services", timeout)
        self.wait_for(lambda: self.javascript("return location.protocol", document) == "http:", "the page", 30)
        return state

    def read(self, window):
        """The words that are really on the screen in a window, and where. Needs the
        permission to record the screen, and a display that is on: without one, macOS
        has no picture of the window."""
        if not os.path.exists(SCREEN):
            subprocess.run(["swiftc", "-o", SCREEN, SCREEN_SOURCE], check=True)
        photo = os.path.join(self.folder, "window.png")
        subprocess.run(["caffeinate", "-u", "-t", "1"])
        if os.path.exists(photo):
            os.remove(photo)
        subprocess.run(["screencapture", "-x", "-o", "-l", str(window), photo], capture_output=True)
        return json.loads(subprocess.run([SCREEN, photo], check=True, capture_output=True).stdout)

    def click(self, text):
        """Clicks the first thing in any window that starts with this text."""

        def find():
            words = ({"window": window["number"], **word} for window in self.send("windows") for word in self.read(window["number"]))
            return next((word for word in words if word["text"].startswith(text)), None)

        word = self.wait_for(find, f"“{text}” on the screen", 20)
        self.send("click", window=word["window"], x=word["x"], y=word["y"])

    def answer_password(self, password, repeated=None, end="\r"):
        """Types into the window that asks for a password, or for a new one. Returns
        what is then on the screen, or None once the app no longer asks."""
        self.wait_for(lambda: self.state().get("dialog"), "the question for the password", 20)
        time.sleep(0.7)
        self.send("type", text=password + (f"\t{repeated or password}" if self.state()["state"] != "locked" else "") + end)
        deadline = time.time() + 6
        while time.time() < deadline:
            time.sleep(0.2)
            if not self.state().get("dialog"):
                return None
        return self.text()

    def text(self):
        """All words that are on the screen in windows of the app."""
        return " ".join(word["text"] for window in self.send("windows") for word in self.read(window["number"]))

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
        return self.info("CFBundleIdentifier")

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

    def stop(self):
        """Makes sure that the app and its virtual machine are gone."""
        signal.alarm(60)
        if not self.pid:  # It started, but never answered.
            processes = subprocess.run(["ps", "-axEww", "-o", "pid=,command="], capture_output=True, text=True).stdout.splitlines()
            self.pid = next((int(line.split()[0]) for line in processes if self.socket_path in line), None)
        if self.pid and self.is_alive():
            try:
                self.quit(10)
            except AppError:
                self.kill()

    def quit(self, timeout=90):
        """Quits like the system does; the app gets time to stop its services."""
        started = time.time()
        os.kill(self.pid, signal.SIGTERM)
        self.wait_until_gone(timeout)
        return time.time() - started

    def guardians(self):
        """Processes that detach the disks of encrypted libraries, see AttachedDisk.swift."""
        output = subprocess.run(["ps", "-axo", "pid=,ppid=,command="], capture_output=True, text=True).stdout
        processes = [line.split(None, 2) for line in output.splitlines()]
        return [pid for pid, parent, command in processes if parent == str(self.pid) and "appifier-disk" in command]

    def kill(self, others=None):
        """Simulates a crash of the app, and of its virtual machine or of other processes."""
        others = self.vm_pids() if others is None else others
        for pid in [str(self.pid)] + others:
            try:
                os.kill(int(pid), signal.SIGKILL)
            except ProcessLookupError:
                pass
        self.wait_until_gone()
