"""A small Debug Adapter Protocol client, and the process bookkeeping run.py and torture.py share. Standard library only.

Every request is accounted for by its `seq`: a response is matched on `request_seq`, and what is still unanswered, answered
twice or answered without having been asked is kept for the torture suite to fail on."""
import ctypes, json, os, re, signal, socket, subprocess, threading, time
from pathlib import Path


class Failure(Exception):
    """An answer was wrong, missing or late."""


class Died(Failure):
    """The adapter left."""


class Client:
    """One debug adapter session over a pair of byte streams. A reader thread stamps each message as it arrives."""

    def __init__(self, process, reader, writer, log, connection=None):
        self.process, self.reader, self.writer, self.log, self.connection = process, reader, writer, log, connection
        self.changed, self.write_lock = threading.Condition(), threading.Lock()
        self.seq = 0
        self.sent = {}  # seq -> command
        self.responses = {}  # request_seq -> (message, time)
        self.answered = set()
        self.unexpected = []  # responses nobody asked for, or a second one to a request
        self.events = []  # (message, time)
        self.closed = None
        self.thread = threading.Thread(target=self.read, daemon=True)
        self.thread.start()

    def send(self, message):
        body = json.dumps(message).encode()
        try:
            with self.write_lock:
                self.writer.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
                self.writer.flush()
        except (OSError, ValueError) as e:
            raise Died(f"the adapter left: {e}")

    def start(self, command, arguments=None):
        """Sends a request without waiting; returns its seq."""
        with self.changed:
            self.seq += 1
            seq = self.seq
            self.sent[seq] = command
        message = dict(seq=seq, type="request", command=command)
        if arguments is not None:
            message["arguments"] = arguments
        self.send(message)
        return seq

    def read(self):
        reason = "it closed its output"
        try:
            while True:
                length = None
                while (line := self.reader.readline()) not in (b"\r\n", b"\n"):
                    if not line:
                        return
                    name, _, value = line.partition(b":")
                    if name.strip().lower() == b"content-length":
                        length = int(value)
                if length is None:
                    raise ValueError("a message without Content-Length")
                body = self.reader.read(length)
                at = time.perf_counter()
                if len(body) < length:
                    return
                self.receive(json.loads(body), at)
        except (ValueError, OSError, Died) as e:
            reason = str(e)
        finally:
            with self.changed:
                self.closed = reason
                self.changed.notify_all()

    def receive(self, message, at):
        kind = message.get("type")
        if kind == "request":  # runInTerminal, startDebugging: this client offers neither
            with self.changed:
                self.seq += 1
                seq = self.seq
            self.send(dict(seq=seq, type="response", request_seq=message["seq"], command=message["command"],
                           success=False, message="not supported"))
            return
        with self.changed:
            if kind == "response":
                seq = message.get("request_seq")
                if seq not in self.sent or seq in self.answered:
                    self.unexpected.append(message)
                else:
                    self.answered.add(seq)
                    self.responses[seq] = (message, at)
            else:
                self.events.append((message, at))
                if message.get("event") == "output" and self.log:
                    self.log.write(str(message.get("body", {}).get("output", "")).encode(errors="replace"))
            self.changed.notify_all()

    def wait(self, ready, timeout, what):
        deadline = time.perf_counter() + timeout
        with self.changed:
            while (found := ready()) is None:
                if self.closed:
                    raise Died(f"the adapter left while waiting for {what}: {self.closed}")
                left = deadline - time.perf_counter()
                if left <= 0:
                    raise Failure(f"no {what} within {timeout:g} s")
                self.changed.wait(left)
            return found

    def response(self, seq, timeout, check=True):
        """The response to request `seq` and when it arrived."""
        command = self.sent[seq]
        message, at = self.wait(lambda: self.responses.pop(seq, None), timeout, f"answer to {command}")
        if check and not message.get("success"):
            raise Failure(f"{command}: {message.get('message') or message.get('body')}")
        return message, at

    def request(self, command, arguments=None, timeout=60.0, check=True):
        message, _ = self.response(self.start(command, arguments), timeout, check)
        return message if not check else message.get("body") or {}

    def event(self, names, timeout, since=0):
        """The first event after index `since` of one of `names`, with its time; it stays in the list."""
        def find():
            for message, at in self.events[since:]:
                if message.get("event") in names:
                    return message, at
        return self.wait(find, timeout, " or ".join(names) + " event")

    def mark(self):
        with self.changed:
            return len(self.events)

    def unanswered(self):
        with self.changed:
            return {seq: name for seq, name in self.sent.items() if seq not in self.answered}

    def close_input(self):
        """Closes the adapter's input, as an editor that went away does."""
        try:
            if self.connection:
                self.connection.shutdown(socket.SHUT_RDWR)
                self.connection.close()
            else:
                self.writer.close()
        except (OSError, ValueError):
            pass


# --- Processes ---

PR_SET_PTRACER, PR_SET_PTRACER_ANY, PR_SET_CHILD_SUBREAPER = 0x59616D61, ctypes.c_ulong(-1), 36
_libc = ctypes.CDLL(None, use_errno=True)


def adopt_orphans():
    """Makes this process the parent of whatever a debugger leaves behind, so that a leak shows as a descendant."""
    _libc.prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0)


def child_setup(cpus, traceable=False):
    """For Popen's preexec_fn: the CPUs the debugger and the debuggee share, and for a target the adapter did not start,
    leave to trace it (Linux's Yama otherwise lets only an ancestor)."""
    def setup():
        if cpus:
            os.sched_setaffinity(0, cpus)
        if traceable:
            _libc.prctl(PR_SET_PTRACER, PR_SET_PTRACER_ANY, 0, 0, 0)
    return setup


def stat_of(pid):
    """The state letter and parent of a process, or None once it is gone."""
    try:
        fields = Path(f"/proc/{pid}/stat").read_text().rpartition(")")[2].split()
        return fields[0], int(fields[1])
    except (OSError, IndexError, ValueError):
        return None


def children(pid):
    found = []
    try:
        for task in os.listdir(f"/proc/{pid}/task"):
            try:
                found += map(int, Path(f"/proc/{pid}/task/{task}/children").read_text().split())
            except OSError:
                pass
    except OSError:
        pass
    return found


def descendants(pid=None):
    found, queue = [], [pid or os.getpid()]
    while queue:
        for child in children(queue.pop()):
            found.append(child)
            queue.append(child)
    return found


def command_line(pid):
    try:
        return Path(f"/proc/{pid}/cmdline").read_bytes().replace(b"\0", b" ").decode(errors="replace").strip()
    except OSError:
        return ""


def rss_kib(pid):
    try:
        for line in Path(f"/proc/{pid}/status").read_text().splitlines():
            if line.startswith("VmRSS:"):
                return int(line.split()[1])
    except (OSError, ValueError):
        pass
    return 0


def daemon(pid):
    """Whether a process is Haxeon's compile server, which a build starts to stay for the next one: neither part of a
    session's memory nor a leak of the debugger's."""
    # Both forms, ahead of time and on the VM, name the session's files in the directory the harness gave the builds.
    return bool(re.search(r"/sessions/[0-9a-f]{64}", command_line(pid)))


def session_processes():
    return [pid for pid in descendants() if not daemon(pid)]


class Memory:
    """The peak, over a session, of the resident memory this process's descendants hold together: the adapter, the
    debugger it runs and the debuggee."""

    def __init__(self, interval=0.01):
        self.interval, self.peak, self.stop = interval, 0, threading.Event()
        self.thread = threading.Thread(target=self.run, daemon=True)
        self.thread.start()

    def run(self):
        while not self.stop.is_set():
            self.peak = max(self.peak, sum(map(rss_kib, session_processes())))
            self.stop.wait(self.interval)

    def close(self):
        self.stop.set()
        self.thread.join()
        return self.peak / 1024


def leftovers(grace=5.0):
    """The processes still alive below this one after `grace` seconds, as `pid: command`; reaps the dead. Call it once
    the session's adapter and target have been waited for, so that anything left is a leak."""
    deadline = time.perf_counter() + grace
    while True:
        alive = []
        for pid in descendants():
            if daemon(pid):
                continue
            state = stat_of(pid)
            if state is None:
                continue
            if state[0] == "Z":
                try:
                    os.waitpid(pid, os.WNOHANG)
                except ChildProcessError:
                    pass
            else:
                alive.append(pid)
        if not alive or time.perf_counter() > deadline:
            return {pid: command_line(pid) for pid in alive}
        time.sleep(0.02)


def kill_all(pids):
    for pid in pids:
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    leftovers(2.0)
