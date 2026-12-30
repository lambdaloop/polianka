"""jcode IPython driver: a multiplexed line-protocol REPL over a private fd.

Cells run concurrently: each `exec` request starts a worker thread and the main
thread keeps reading the host channel so replies to `call` messages, further
`exec`s, and `interrupt` requests are all delivered while cells are running.

Protocol (JSON lines). Host -> driver on stdin:
  {"type": "exec", "id": int, "code": str}
  {"type": "reply", "id": int, "ok": bool, "output": str, "error": str}
  {"type": "interrupt", "id": int}
Driver -> host on the protocol fd (the original stdout):
  {"type": "ready", "python": str, "version": str}
  {"type": "call", "id": int, "exec_id": int, "tool": str, "args": dict}
  {"type": "result", "id": int|None (the exec id), "stdout": str, "stderr": str, "result": str|None,
   "error": {...}|None, "images": [{"mime": str, "data": b64}]}
User code writes to fd 1/2 go to stderr, which the host drains separately.
"""
import base64
import ctypes
import io
import json
import os
import signal
import sys
import threading
import time

_proto = os.fdopen(os.dup(1), "w", buffering=1, encoding="utf-8")
os.dup2(2, 1)
# The protocol pipe must not be inherited by user subprocesses: a child that reads fd 0 (`rg PATTERN` with
# no path, `cat`, `git` prompting) would swallow the host's next exec line, so every later cell would hang
# until its timeout. Keep the pipe on a private non-inheritable fd and point fd 0 at /dev/null.
_stdin = os.fdopen(os.dup(0), "r", encoding="utf-8")
_devnull = os.open(os.devnull, os.O_RDONLY)
os.dup2(_devnull, 0)
os.close(_devnull)
sys.stdin = open(os.devnull)

_send_lock = threading.Lock()


def _send(msg):
    line = json.dumps(msg) + "\n"
    with _send_lock:
        _proto.write(line)
        _proto.flush()


# Per-worker-thread state. `_tls.ctx` is the cell currently executing on this
# thread; code outside any cell (shell startup) sees no context.
_tls = threading.local()


class _Cell:
    def __init__(self, exec_id, code, exec_count):
        self.id = exec_id
        self.code = code
        self.exec_count = exec_count
        self.stdout = io.StringIO()
        self.stderr = io.StringIO()
        self.outputs = []
        self.interrupted = threading.Event()
        self.thread = None
        self.thread_ident = None
        self.compiler = None
        self.in_interruptible = False
        self.done = False


_cells_lock = threading.Lock()
_cells = {}
_next_exec_count = 1


class _ThreadStream:
    """Routes sys.stdout/sys.stderr to the calling cell's buffer."""

    encoding = "utf-8"
    errors = "replace"

    def __init__(self, name, fallback):
        self._name = name
        self._fallback = fallback

    def _target(self):
        ctx = getattr(_tls, "ctx", None)
        if ctx is None:
            return self._fallback
        return ctx.stdout if self._name == "stdout" else ctx.stderr

    def write(self, s):
        return self._target().write(s)

    def writelines(self, lines):
        target = self._target()
        for line in lines:
            target.write(line)

    def flush(self):
        self._target().flush()

    def isatty(self):
        return False

    def fileno(self):
        return self._fallback.fileno()

    @property
    def buffer(self):
        return self._target().buffer

    def writable(self):
        return True


_stdout_proxy = _ThreadStream("stdout", sys.stdout)
_stderr_proxy = _ThreadStream("stderr", sys.stderr)
sys.stdout = _stdout_proxy
sys.stderr = _stderr_proxy


# Host tool calls are multiplexed over the same channel; replies are matched by
# call id so several cells can wait for their own tool call at once.
_pending_lock = threading.Lock()
_pending_replies = {}
_call_lock = threading.Lock()
_call_id = 0


def _deliver_reply(msg):
    cid = msg.get("id")
    with _pending_lock:
        entry = _pending_replies.pop(cid, None)
    if entry is None:
        return
    event, box = entry
    box["ok"] = bool(msg.get("ok"))
    box["output"] = msg.get("output", "")
    box["error"] = msg.get("error") or "jcode tool call failed"
    event.set()


def _host_call(tool, args):
    """Run a jcode tool from the kernel and return its text output."""
    global _call_id
    ctx = getattr(_tls, "ctx", None)
    with _call_lock:
        _call_id += 1
        cid = _call_id
    event = threading.Event()
    box = {}
    with _pending_lock:
        _pending_replies[cid] = (event, box)
    msg = {"type": "call", "id": cid, "tool": tool, "args": args}
    if ctx is not None:
        msg["exec_id"] = ctx.id
    try:
        _send(msg)
        while not event.wait(0.05):
            if ctx is not None and ctx.interrupted.is_set():
                raise KeyboardInterrupt
        if not box.get("ok"):
            raise RuntimeError(box.get("error") or "jcode tool call failed")
        return box.get("output", "")
    finally:
        with _pending_lock:
            _pending_replies.pop(cid, None)


# IPython is not thread-safe as a singleton: its execution count, displayhook
# state, namespace display cache and compiler flags are shared. Keep the parts
# that must be per-cell on the worker thread's context, and disable the traps
# and tee wrapper that swap process-global state around each cell.
from IPython.core.builtin_trap import BuiltinTrap  # noqa: E402
from IPython.core.displayhook import DisplayHook  # noqa: E402
from IPython.core.displaypub import DisplayPublisher  # noqa: E402
from IPython.core.display_trap import DisplayTrap  # noqa: E402
from IPython.core.interactiveshell import InteractiveShell  # noqa: E402


class _ConcurrentDisplayHook(DisplayHook):
    @property
    def exec_result(self):
        return getattr(_tls, "exec_result", None)

    @exec_result.setter
    def exec_result(self, value):
        _tls.exec_result = value

    @property
    def is_active(self):
        return getattr(_tls, "display_active", False)

    def start_displayhook(self):
        _tls.display_active = True

    def finish_displayhook(self):
        try:
            super().finish_displayhook()
        finally:
            _tls.display_active = False

    def quiet(self):
        ctx = getattr(_tls, "ctx", None)
        if ctx is None:
            return super().quiet()
        return self.semicolon_at_end_of_expression(ctx.code)


class _ThreadDisplayPublisher(DisplayPublisher):
    def publish(self, data, metadata=None, source=None, *, transient=None, update=False):
        ctx = getattr(_tls, "ctx", None)
        if ctx is None:
            return
        ctx.outputs.append(
            {
                "data": data,
                "metadata": metadata or {},
                "transient": transient,
                "update": update,
            }
        )

    def clear_output(self, wait=False):
        ctx = getattr(_tls, "ctx", None)
        if ctx is not None:
            ctx.outputs.clear()


class _NoopContext:
    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False


class _NoopBuiltinTrap(BuiltinTrap):
    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False


class _NoopDisplayTrap(DisplayTrap):
    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False


class _ConcurrentShell(InteractiveShell):
    @property
    def execution_count(self):
        ctx = getattr(_tls, "ctx", None)
        if ctx is not None:
            return ctx.exec_count
        return getattr(self, "_idle_execution_count", 1)

    @execution_count.setter
    def execution_count(self, value):
        ctx = getattr(_tls, "ctx", None)
        if ctx is not None:
            ctx.exec_count = value
        else:
            self._idle_execution_count = value

    @property
    def compile(self):
        ctx = getattr(_tls, "ctx", None)
        if ctx is None:
            return self._compile_default
        if ctx.compiler is None:
            compiler = self.compiler_class()
            compiler.flags = getattr(self._compile_default, "flags", compiler.flags)
            ctx.compiler = compiler
        return ctx.compiler

    @compile.setter
    def compile(self, value):
        self._compile_default = value


shell = _ConcurrentShell.instance(colors="NoColor")
# The traps normally activate/deactivate process-global state around each cell.
# Keep the builtin trap active for the kernel's whole lifetime and make the
# contexts no-ops, so concurrent cells do not restore each other's state.
shell.builtin_trap.activate()
shell.builtin_trap = _NoopBuiltinTrap(shell=shell)
shell.displayhook = _ConcurrentDisplayHook(shell=shell)
sys.displayhook = shell.displayhook
shell.display_trap = _NoopDisplayTrap(hook=shell.displayhook)
shell.display_pub = _ThreadDisplayPublisher(shell=shell)
# run_cell wraps execution in _tee(), which temporarily replaces
# sys.stdout.write/sys.stderr.write process-wide. Our streams are already
# per-thread, so make _tee a no-op.
shell._tee = lambda channel=None: _NoopContext()

shell.display_formatter.active_types = ["text/plain", "image/png", "image/jpeg", "image/gif", "image/webp"]
shell.ex(
    "import sys as _jc_sys\n"
    f"_jc_sys.path.insert(0, {os.path.dirname(os.path.abspath(__file__))!r})\n"
)
shell.user_ns["_jcode_host_call"] = _host_call
shell.ex("from jcode_ipython_helpers import *")
sys.modules["jcode_ipython_helpers"]._jcode_host_call = _host_call
try:
    import matplotlib

    matplotlib.use("Agg")
except Exception:
    pass

_IMAGE_TYPES = ("image/png", "image/jpeg", "image/gif", "image/webp")

# A cell timeout interrupts its worker thread. Python only runs signal handlers
# on the main thread, so use an async exception for Python loops and an
# interruptible sleep for the common blocking case.
_set_async_exc = ctypes.pythonapi.PyThreadState_SetAsyncExc
_set_async_exc.argtypes = (ctypes.c_ulong, ctypes.py_object)
_set_async_exc.restype = ctypes.c_int
_real_sleep = time.sleep


def _raise_async(ident, exc):
    if not ident:
        return
    try:
        count = _set_async_exc(ctypes.c_ulong(ident), ctypes.py_object(exc))
        if count > 1:
            # Should not happen, but clear a stray injection if it does.
            _set_async_exc(ctypes.c_ulong(ident), ctypes.py_object(None))
    except Exception:
        pass


def _interruptible_sleep(seconds):
    ctx = getattr(_tls, "ctx", None)
    if ctx is None:
        return _real_sleep(seconds)
    seconds = float(seconds)
    if seconds < 0:
        raise ValueError("sleep length must be non-negative")
    deadline = time.monotonic() + seconds
    ctx.in_interruptible = True
    try:
        while True:
            if ctx.interrupted.is_set():
                raise KeyboardInterrupt
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return
            if ctx.interrupted.wait(min(remaining, 0.05)):
                raise KeyboardInterrupt
    finally:
        ctx.in_interruptible = False


time.sleep = _interruptible_sleep


def _interrupt(exec_id):
    if exec_id is None:
        return
    with _cells_lock:
        ctx = _cells.get(exec_id)
    if ctx is None or ctx.done or ctx.interrupted.is_set():
        return
    ctx.interrupted.set()
    if not ctx.in_interruptible:
        _raise_async(ctx.thread_ident, KeyboardInterrupt)


def _build_result(ctx, res, internal=None):
    images = []
    for out in list(ctx.outputs):
        data_map = out.get("data") or {}
        for mime in _IMAGE_TYPES:
            if mime in data_map:
                data = data_map[mime]
                if isinstance(data, bytes):
                    data = base64.b64encode(data).decode("ascii")
                images.append({"mime": mime, "data": data})
                break
    error = None
    err = internal
    if err is None and res is not None:
        err = getattr(res, "error_before_exec", None) or getattr(res, "error_in_exec", None)
    if err is not None:
        error = {"ename": type(err).__name__, "evalue": str(err)}
        if isinstance(err, KeyboardInterrupt):
            error["ename"] = "KeyboardInterrupt"
    result = None
    value = getattr(res, "result", None) if res is not None else None
    if value is not None:
        try:
            result = repr(value)
        except Exception as exc:  # pragma: no cover
            result = f"<unrepresentable: {exc}>"
    return {
        "type": "result",
        "id": ctx.id,
        "stdout": ctx.stdout.getvalue(),
        "stderr": ctx.stderr.getvalue(),
        "result": result,
        "error": error,
        "images": images,
    }


def _run_cell(ctx):
    _tls.ctx = ctx
    _tls.exec_result = None
    _tls.display_active = False
    ctx.thread_ident = threading.get_ident()
    res = None
    internal = None
    try:
        if ctx.interrupted.is_set():
            internal = KeyboardInterrupt()
        else:
            try:
                res = shell.run_cell(ctx.code, store_history=True)
            except BaseException as exc:
                internal = exc
        ctx.done = True
        try:
            msg = _build_result(ctx, res, internal)
        except BaseException as exc:
            msg = _build_result(ctx, res, exc)
        try:
            _send(msg)
        except BaseException:
            pass
    finally:
        if ctx.id is not None:
            with _cells_lock:
                if _cells.get(ctx.id) is ctx:
                    _cells.pop(ctx.id, None)
        _tls.ctx = None
        _tls.exec_result = None
        _tls.display_active = False


def _start_exec(msg):
    global _next_exec_count
    with _cells_lock:
        exec_id = msg.get("id")
        count = _next_exec_count
        _next_exec_count += 1
        ctx = _Cell(exec_id, msg.get("code", ""), count)
        if exec_id is not None:
            _cells[exec_id] = ctx
    thread = threading.Thread(target=_run_cell, args=(ctx,), name=f"jcode-cell-{exec_id}", daemon=True)
    ctx.thread = thread
    thread.start()


def main():
    signal.signal(signal.SIGINT, signal.default_int_handler)
    _send({"type": "ready", "python": sys.executable, "version": sys.version.split()[0]})
    try:
        while True:
            try:
                line = _stdin.readline()
            except KeyboardInterrupt:
                continue
            if not line:
                return
            try:
                msg = json.loads(line)
            except Exception:
                continue
            typ = msg.get("type")
            if typ == "exec":
                _start_exec(msg)
            elif typ == "interrupt":
                _interrupt(msg.get("id"))
            elif typ == "reply":
                _deliver_reply(msg)
    finally:
        with _pending_lock:
            for event, box in _pending_replies.values():
                box["ok"] = False
                box["error"] = "jcode host closed the kernel channel"
                event.set()
            _pending_replies.clear()


if __name__ == "__main__":
    main()
