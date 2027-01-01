"""Helpers preloaded into the jcode ipython kernel.

Ported from pi-ipython-subagents' pi_rlm_runtime: show_image, rg_files,
rg_search, read_lines, plus a thin `swarm` adapter that calls jcode's native
tools through the host channel. A kernel hint nudges models from shell
rg/grep/find/cat/head/tail/sed toward these helpers (see `_install_shell_hint`).
"""
from __future__ import annotations

import base64
import io
import json
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import threading
from typing import Any, Iterable

__all__ = ["show_image", "rg_files", "rg_search", "read_lines", "sh", "swarm", "recall", "fold", "jcode_tool", "tools", "store", "state", "reset_state"]

_RG_TIMEOUT_SECONDS = 60
_RG_MAX_LINE_CHARS = 400


class FileList(list):
    def __init__(self, paths: Iterable[str] = (), truncated: bool = False, command: str = ""):
        super().__init__(paths)
        self.truncated = truncated
        self.command = command
        self.hint = ""

    def __str__(self) -> str:
        lines = list(self)
        if self.truncated:
            lines.append("… output truncated; narrow with path= or glob=")
        return "\n".join(lines) or (f"(no files found: {self.hint})" if self.hint else "(no files found)")

    __repr__ = __str__


class SearchResult(str):
    def __new__(cls, matches: Iterable[str] = (), truncated: bool = False, command: str = ""):
        lines = tuple(matches)
        rendered = "\n".join(lines)
        if truncated:
            rendered += "\n… output truncated; narrow with path= or glob="
        obj = super().__new__(cls, rendered)
        obj.matches = lines
        obj.truncated = truncated
        obj.command = command
        return obj

    def __str__(self) -> str:
        return str.__str__(self) or "(no matches)"

    __repr__ = __str__


def _search_path(path: str) -> str:
    if not isinstance(path, str) or not path.strip():
        raise ValueError("path must be a non-empty string")
    expanded = os.path.expanduser(path)
    resolved = os.path.realpath(expanded)
    if resolved in {"/", "/home", os.path.realpath(os.path.expanduser("~"))}:
        raise ValueError(f"Scope the search to the project or a subdirectory; {resolved} is too large")
    return expanded


def _search_paths(path: str | Iterable[str]) -> list[str]:
    if isinstance(path, (str, os.PathLike)):
        return [_search_path(os.fspath(path))]
    paths = [_search_path(os.fspath(p)) for p in path]
    if not paths:
        raise ValueError("path must be a non-empty string or list of strings")
    return paths


def _globs(glob: str | Iterable[str] | None) -> list[str]:
    if not glob:
        return []
    return [glob] if isinstance(glob, str) else list(glob)


_hint_tls = threading.local()


def _hint_seen_set() -> set[str]:
    seen = getattr(_hint_tls, "seen", None)
    if seen is None:
        seen = set()
        _hint_tls.seen = seen
    return seen


def _run_rg(args: list[str], limit: int):
    binary = shutil.which("rg")
    if not binary:
        raise RuntimeError("ripgrep (rg) is not installed or not on PATH")
    command = shlex.join([binary, *args])
    _hint_tls.in_helper = True  # the shell hint must not fire on the helpers' own rg
    try:
        res = subprocess.run([binary, *args], capture_output=True, text=True, errors="replace",
                             timeout=_RG_TIMEOUT_SECONDS)
    except subprocess.TimeoutExpired as e:
        raise RuntimeError(f"rg timed out after {_RG_TIMEOUT_SECONDS}s; narrow the search") from e
    finally:
        _hint_tls.in_helper = False
    if res.returncode not in (0, 1):
        raise RuntimeError(res.stderr.strip() or f"rg exited with status {res.returncode}")
    raw = res.stdout.splitlines()
    return [l[:_RG_MAX_LINE_CHARS] for l in raw[:limit]], len(raw) > limit, command


def rg_files(glob: str | list[str] | None = None, path: str | list[str] = ".", *, hidden: bool = False,
             no_ignore: bool = False, max_files: int = 200) -> FileList:
    """List files with rg --files (bounded). glob first, then directory: rg_files('*.py', 'src')."""
    # Forgiving swapped arguments: rg_files('crates', '*.rs').
    if (isinstance(glob, str) and isinstance(path, str) and any(c in path for c in "*?[{")
            and not any(c in glob for c in "*?[{") and os.path.isdir(os.path.expanduser(glob))):
        glob, path = path, glob
    if (isinstance(glob, str) and path == "." and not any(c in glob for c in "*?[{")
            and os.path.isdir(os.path.expanduser(glob))):
        glob, path = None, glob  # rg_files('crates') meant the directory
    args = ["--files"]
    if hidden:
        args.append("--hidden")
    if no_ignore:
        args.append("--no-ignore")
    for g in _globs(glob):
        args += ["-g", g]
    args += ["--", *_search_paths(path)]
    out = FileList(*_run_rg(args, max_files))
    if not out and isinstance(glob, str) and os.path.isdir(os.path.expanduser(glob)):
        out.hint = f"glob={glob!r} is a glob, did you mean path={glob!r}?"
    return out


def rg_search(pattern: str, path: str | list[str] = ".", glob: str | list[str] | None = None, *,
              literal: bool = False, ignore_case: bool = False, context: int = 0,
              before: int = 0, after: int = 0, files_only: bool = False, count: bool = False,
              max_count: int | None = None, type: str | None = None, max_matches: int = 100,
              hidden: bool = False, no_ignore: bool = False) -> SearchResult:
    """Search contents with rg (bounded): rg_search('def run', 'src', '*.py'); path/glob may be lists.

    Flags mirror rg: before/after/context (-B/-A/-C), files_only (-l), count (-c),
    max_count (-m, per file), type (-t), literal (-F), ignore_case (-i).
    """
    if not pattern:
        raise ValueError("pattern must be a non-empty string")
    args = ["--color", "never"]
    if files_only:
        args.append("--files-with-matches")
    elif count:
        args += ["--count", "--with-filename"]
    else:
        args += ["--line-number", "--no-heading"]
    for flag, on in (("--hidden", hidden), ("--no-ignore", no_ignore),
                     ("--fixed-strings", literal), ("--ignore-case", ignore_case)):
        if on:
            args.append(flag)
    if not files_only and not count:
        for flag, n in (("-C", context), ("-B", before), ("-A", after)):
            if n:
                args += [flag, str(int(n))]
    if max_count:
        args += ["-m", str(int(max_count))]
    if type:
        args += ["-t", type]
    for g in _globs(glob):
        args += ["-g", g]
    args += ["--", pattern, *_search_paths(path)]
    return SearchResult(*_run_rg(args, max_matches))


def read_lines(path: str, start: int = 1, end: int | None = None, *, numbered: bool = True,
               max_lines: int = 400) -> str:
    """Show lines start..end (1-based, inclusive) of a file, numbered and bounded.

    read_lines('src/a.rs', 40, 80); read_lines('src/a.rs', -30) shows the last 30 lines;
    read_lines('f.txt') shows the first 400 lines. Replaces cat, head, tail and sed -n.
    """
    path = os.path.expanduser(os.fspath(path))
    if os.path.isdir(path):
        raise IsADirectoryError(f"{path} is a directory; use rg_files('*', {path!r}) to list it")
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        lines = f.read().splitlines()
    total = len(lines)
    if start < 0:
        start, end = max(total + start + 1, 1), total
    start = max(int(start), 1)
    end = total if end is None else min(int(end), total)
    stop = min(end, start + max_lines - 1)
    width = len(str(stop))
    body = [f"{i:>{width}}\t{lines[i - 1][:_RG_MAX_LINE_CHARS * 5]}" if numbered else lines[i - 1][:_RG_MAX_LINE_CHARS * 5]
            for i in range(start, stop + 1)]
    footer = f"[lines {start}-{stop} of {total}" + (f"; truncated at max_lines={max_lines}" if stop < end else "") + "]"
    return "\n".join(body + [footer]) if body else f"(no lines in range; file has {total} lines)"


def _image_mime(data: bytes) -> str | None:
    if data.startswith(b"\x89PNG\r\n\x1a\n"):
        return "image/png"
    if data.startswith(b"\xff\xd8\xff"):
        return "image/jpeg"
    if data[:6] in (b"GIF87a", b"GIF89a"):
        return "image/gif"
    if data[:4] == b"RIFF" and data[8:12] == b"WEBP":
        return "image/webp"
    return None


def _encode_pil(image: Any, max_size: int | None):
    if max_size is not None and max(image.size) > max_size:
        image = image.copy()
        image.thumbnail((max_size, max_size))
    buf = io.BytesIO()
    if image.mode in ("RGBA", "LA", "P"):
        image.save(buf, format="PNG")
        return buf.getvalue(), "image/png"
    if image.mode not in ("RGB", "L"):
        image = image.convert("RGB")
    image.save(buf, format="JPEG", quality=90)
    return buf.getvalue(), "image/jpeg"


def show_image(image: Any, *, max_size: int | None = 1568) -> str:
    """Attach an image (path, bytes, PIL image, or matplotlib figure) to the cell result."""
    label = "image"
    data = None
    pil = None
    if hasattr(image, "savefig"):
        buf = io.BytesIO()
        image.savefig(buf, format="png", bbox_inches="tight")
        data, label = buf.getvalue(), "matplotlib figure"
    elif hasattr(image, "save") and hasattr(image, "size") and hasattr(image, "mode"):
        pil, label = image, "PIL image"
    elif isinstance(image, (bytes, bytearray, memoryview)):
        data = bytes(image)
    else:
        label = os.path.expanduser(os.fspath(image))
        with open(label, "rb") as f:
            data = f.read()
    mime = _image_mime(data) if data is not None else None
    if pil is None and mime is not None and max_size is not None:
        try:
            from PIL import Image
            with Image.open(io.BytesIO(data)) as probe:
                if max(probe.size) > max_size and not getattr(probe, "is_animated", False):
                    pil = probe.copy()
        except Exception:
            pass
    if pil is not None or mime is None:
        if pil is None:
            try:
                from PIL import Image
            except ImportError as e:
                raise ValueError("show_image supports PNG, JPEG, GIF, WebP without Pillow") from e
            pil = Image.open(io.BytesIO(data))
        data, mime = _encode_pil(pil, max_size)
    from IPython.display import publish_display_data

    desc = f"[{label}: {mime}, {len(data)} bytes]"
    publish_display_data({mime: base64.b64encode(data).decode("ascii"), "text/plain": desc})
    return desc


def jcode_tool(name: str, **args: Any) -> str:
    """Call any jcode tool by name from the kernel; returns its text output."""
    args.setdefault("intent", f"ipython {name}")
    return _jcode_host_call(name, args)  # noqa: F821 (injected by the driver)


def swarm(action: str, **kwargs: Any) -> str:
    """Thin adapter to jcode's native `swarm` tool. kwargs are its exact schema.

    Example:
        swarm("spawn", label="auth-review",
              prompt="Review the authorization flow and report findings.")
        swarm("await_members", mode="all", timeout_minutes=30)
        swarm("message", to_session="auth-review", message="Check tests next.")
    """
    return jcode_tool("swarm", action=action, **kwargs)


def recall(**kwargs: Any) -> Any:
    """Read originals, search the session, or inspect fold state (jcode `recall` tool).

    Returns a dict for status/search and a str for read. Examples:
        recall(action="status")
        recall(action="search", query="migration deadline")
        recall(action="read", refs=["m00040..m00092"], budget_tokens=4000)
    """
    return _decode_tool_output(jcode_tool("recall", **kwargs))


def fold(**kwargs: Any) -> Any:
    """Fold consumed ranges, consolidate folds, unfold or pin (jcode `fold` tool).

    Returns a dict. Examples:
        fold(ranges=[{"start": "m00040", "end": "m00092", "summary": "..."}])
        fold(dry_run=True, ranges=[{"start": "m00040", "end": "m00092"}])
        fold(folds=["f12", "f13"], summary="...")
        fold(unfold=["f12"])
    """
    return _decode_tool_output(jcode_tool("fold", **kwargs))


def _decode_tool_output(text: str) -> Any:
    stripped = text.strip()
    if stripped[:1] in ("{", "["):
        try:
            return json.loads(stripped)
        except Exception:
            pass
    return text


class _ToolsProxy:
    """Pythonic access to jcode tools: tools.read(file_path=...), tools("read", ...)."""

    def __getattr__(self, name: str):
        if name.startswith("_"):
            raise AttributeError(name)
        return lambda *args, **kwargs: self(name, *args, **kwargs)

    def __call__(self, name: str, args: dict | None = None, **kwargs: Any) -> Any:
        if args:
            kwargs = {**args, **kwargs}
        text = jcode_tool(name, **kwargs)
        return _decode_tool_output(text)

    def list(self, filter: str | None = None) -> list:
        args: dict[str, Any] = {"action": "list"}
        if filter:
            args["filter"] = filter
        text = jcode_tool("__jcode_tools__", **args)
        return _decode_tool_output(text)

    def describe(self, tool_name: str) -> Any:
        return _decode_tool_output(jcode_tool("__jcode_tools__", action="describe", name=tool_name))

    def parallel(self, calls: list) -> list:
        """Run independent calls concurrently: calls=[("read", {"file_path": p}), ...]."""
        from concurrent.futures import ThreadPoolExecutor

        def run(item):
            if isinstance(item, dict):
                return self(item.pop("name"), item)
            name, args = item
            return self(name, **(args or {}))

        if not calls:
            return []
        with ThreadPoolExecutor(max_workers=min(len(calls), 8)) as pool:
            futures = [pool.submit(run, item) for item in calls]
            return [f.result() for f in futures]


tools = _ToolsProxy()


class _StoreProxy:
    """Session-scoped JSON store shared with codemode (`~/.jcode/codemode/<session>.json`)."""

    def _rpc(self, action: str, **args: Any) -> Any:
        payload = {"action": action, **args}
        text = _jcode_host_call("__jcode_store__", payload)  # noqa: F821
        return _decode_tool_output(text)

    @staticmethod
    def _jsonable(value: Any) -> Any:
        try:
            json.dumps(value)
        except (TypeError, ValueError) as exc:
            raise TypeError(f"store values must be JSON-serializable: {exc}") from None
        return value

    def __getitem__(self, key: str) -> Any:
        result = self._rpc("get", key=key)
        if not isinstance(result, dict) or not result.get("found"):
            raise KeyError(key)
        return result.get("value")

    def __setitem__(self, key: str, value: Any) -> None:
        self._rpc("set", key=key, value=self._jsonable(value))

    def __delitem__(self, key: str) -> None:
        result = self._rpc("delete", key=key)
        if not isinstance(result, dict) or not result.get("deleted"):
            raise KeyError(key)

    def __iter__(self):
        return iter(self.keys())

    def __len__(self) -> int:
        keys = self.keys()
        return len(keys) if isinstance(keys, list) else len(str(keys))

    def __contains__(self, key: object) -> bool:
        try:
            self[key]
            return True
        except KeyError:
            return False

    def keys(self) -> list:
        result = self._rpc("keys")
        return result if isinstance(result, list) else []

    def items(self) -> list:
        result = self._rpc("items")
        return list(result.items()) if isinstance(result, dict) else []

    def clear(self) -> None:
        self._rpc("clear")

    def __repr__(self) -> str:
        keys = self.keys()
        preview = ", ".join(repr(k) for k in keys[:8])
        if len(keys) > 8:
            preview += ", ..."
        return f"store({len(keys)} keys: {preview})"


store = _StoreProxy()


def _variable_preview(name: str, value: Any) -> dict:
    info: dict[str, Any] = {"type": type(value).__name__}
    shape = getattr(value, "shape", None)
    if isinstance(shape, tuple) and shape:
        info["shape"] = str(shape)
    else:
        try:
            info["len"] = len(value)
        except Exception:
            pass
    try:
        text = repr(value).replace("\n", " ")
        info["preview"] = text[:60] + ("…" if len(text) > 60 else "")
    except Exception:
        info["preview"] = "<unrepresentable>"
    return info


def state() -> dict:
    """Summarize live kernel state: user variables, store keys, kernel environment."""
    try:
        from IPython import get_ipython
        shell = get_ipython()
    except Exception:
        shell = None
    ns = getattr(shell, "user_ns", {}) if shell else {}
    ignored = {"In", "Out", "get_ipython", "exit", "quit", "open", "tools", "state",
               "store", "reset_state", "sh", "swarm", "jcode_tool", "show_image",
               "rg_files", "rg_search", "read_lines"}
    variables = {
        k: _variable_preview(k, v)
        for k, v in ns.items()
        if not k.startswith("_") and k not in ignored
    }
    try:
        store_keys = store.keys()
    except Exception:
        store_keys = []
    return {
        "variables": variables,
        "store_keys": store_keys,
        "execution_count": getattr(shell, "execution_count", None),
        "python": sys.executable,
        "python_version": sys.version.split()[0],
    }


def reset_state(include_store: bool = False) -> str:
    """Clear user-defined variables (and optionally the shared store, and checkpoint files)."""
    try:
        from IPython import get_ipython
        shell = get_ipython()
    except Exception:
        shell = None
    ns = getattr(shell, "user_ns", {}) if shell else {}
    ignored = {"In", "Out", "get_ipython", "exit", "quit", "open", "tools", "state",
               "store", "reset_state", "sh", "swarm", "jcode_tool", "show_image",
               "rg_files", "rg_search", "read_lines"}
    cleared = [k for k in list(ns) if not k.startswith("_") and k not in ignored]
    for key in cleared:
        ns.pop(key, None)
    for name in ("In", "Out"):
        value = ns.get(name)
        if hasattr(value, "clear"):
            try:
                value.clear()
            except Exception:
                pass
    if include_store:
        try:
            store.clear()
        except Exception:
            pass
    try:
        _jcode_host_call("__jcode_store__", {"action": "reset_checkpoints"})  # noqa: F821
    except Exception:
        pass
    return f"cleared {len(cleared)} variable(s)" + (" and store" if include_store else "")


def sh(command: str | Iterable[str], *, cwd: str | None = None, timeout: float | None = 60,
       input: str | None = None, check: bool = False, env: dict | None = None):
    """Run a shell command in its own process group; timeout or Ctrl-C kills only its children."""
    argv = command if isinstance(command, (list, tuple)) else ["/bin/sh", "-c", command]
    _hint_tls.in_helper = True
    proc = subprocess.Popen(
        argv, stdin=subprocess.PIPE if input is not None else subprocess.DEVNULL,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, errors="replace",
        cwd=cwd, env=env, start_new_session=True,
    )
    try:
        cell = _driver_cell()  # noqa: F821
    except Exception:
        cell = None
    if cell is not None:
        cell.register_child(proc.pid)

    def _kill_group():
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        try:
            proc.kill()
        except Exception:
            pass

    try:
        if cell is not None and timeout is not None:
            import time as _time
            deadline = _time.monotonic() + float(timeout)
            while True:
                if cell.interrupted.is_set():
                    _kill_group()
                    raise KeyboardInterrupt
                remaining = deadline - _time.monotonic()
                if remaining <= 0:
                    _kill_group()
                    raise subprocess.TimeoutExpired(argv, timeout)
                try:
                    stdout, stderr = proc.communicate(input=input, timeout=min(0.1, remaining))
                    break
                except subprocess.TimeoutExpired:
                    continue
        else:
            stdout, stderr = proc.communicate(input=input, timeout=timeout)
        if cell is not None and cell.interrupted.is_set():
            raise KeyboardInterrupt
    except subprocess.TimeoutExpired:
        _kill_group()
        proc.communicate()
        raise RuntimeError(f"command timed out after {timeout}s") from None
    except BaseException:
        _kill_group()
        try:
            proc.communicate(timeout=1)
        except Exception:
            pass
        raise
    finally:
        _hint_tls.in_helper = False
        if cell is not None:
            cell.unregister_child(proc.pid)
    result = subprocess.CompletedProcess(argv, proc.returncode, stdout, stderr)
    if check:
        result.check_returncode()
    return result


# --- shell hint -----------------------------------------------------------
# After a cell that ran rg/grep/find/cat/head/tail/sed through a shell, print one
# stderr line pointing at the helpers above (at most once per _HINT_EVERY cells).
# A Popen audit hook sees the real argv (subprocess, os.system, sh wrappers);
# `%%bash` bodies and `!` lines are scanned from the cell source. Never blocks
# or changes a command. Disable with JCODE_IPYTHON_SHELL_HINT=0.
_HINT_EVERY = 5
_HINT_ALT = {
    "rg": "rg_search('pat', 'dir', glob='*.ext') / rg_files('*.ext', 'dir')",
    "grep": "rg_search('pat', 'dir', glob='*.ext')",
    "find": "rg_files('*.ext', 'dir')",
    "cat": "read_lines('path', a, b)",
    "head": "read_lines('path', 1, 40)",
    "tail": "read_lines('path', -40)",
    "sed": "read_lines('path', a, b)",
}
_HINT_SPLIT = re.compile(r"\|\||&&|;|\n|&(?!>)")
_hint_state = {"n": 0, "last": -10**9}
_hint_lock = threading.Lock()


def _hint_command(segment: str) -> str | None:
    """Name of the search/read command that heads one shell pipeline, if it is one.

    Only the command in command position counts: filters after a single `|`
    (`git log | grep x`), heredoc writes, `sed -i` and `tail -f` are legitimate.
    """
    head = segment.split("|", 1)[0].strip().lstrip("(").strip()
    try:
        words = shlex.split(head)
    except ValueError:
        words = head.split()
    while words and (re.fullmatch(r"\w+=\S*", words[0]) or words[0] in ("time", "sudo", "command", "exec")):
        words.pop(0)
    if not words:
        return None
    cmd, args = os.path.basename(words[0]), words[1:]
    if cmd in ("rg", "grep", "egrep", "fgrep", "find"):
        return "grep" if cmd in ("egrep", "fgrep") else cmd
    if cmd == "cat":
        return None if any(w.startswith((">", "<<")) or w in (">", ">>") for w in words) else cmd
    if cmd == "sed":
        return cmd if "-n" in args and not any(w.startswith("-i") or w == "--in-place" for w in args) else None
    if cmd in ("head", "tail"):
        has_file = any(not w.startswith("-") and not w.lstrip("+").isdigit() for w in args)
        return cmd if has_file and not any(w in ("-f", "-F", "--follow") for w in args) else None
    return None


def _hint_scan(text: str) -> None:
    for segment in _HINT_SPLIT.split(text):
        cmd = _hint_command(segment)
        if cmd:
            _hint_seen_set().add(cmd)


def _hint_audit(event, args):
    if event != "subprocess.Popen" or getattr(_hint_tls, "in_helper", False):
        return
    try:
        argv = args[1]
        argv = [argv] if isinstance(argv, (str, bytes)) else list(argv or [])
        if not argv:
            return
        first = os.fsdecode(argv[0]) if isinstance(argv[0], bytes) else str(argv[0])
        if os.path.basename(first) in ("sh", "bash", "zsh", "dash") and "-c" in argv:
            _hint_scan(str(argv[-1]))
        else:
            _hint_scan(shlex.join([os.path.basename(first), *map(str, argv[1:])]))
    except Exception:
        pass


def _hint_pre(info) -> None:
    _hint_tls.seen = set()
    with _hint_lock:
        _hint_state["n"] += 1
        _hint_tls.n = _hint_state["n"]
    cell = getattr(info, "raw_cell", "") or ""
    if cell.lstrip().startswith(("%%bash", "%%sh")):
        _hint_scan(cell.split("\n", 1)[-1])
    for line in cell.splitlines():
        if line.lstrip().startswith("!"):
            _hint_scan(line.lstrip()[1:])


def _hint_post(result) -> None:
    seen = getattr(_hint_tls, "seen", None) or set()
    n = getattr(_hint_tls, "n", None)
    if not seen or n is None:
        return
    with _hint_lock:
        fire = n - _hint_state["last"] >= _HINT_EVERY
        if fire:
            _hint_state["last"] = n
    if fire:
        alts = "; ".join(sorted({_HINT_ALT[t] for t in seen}))
        print(f"hint: use {alts} instead of shell {'/'.join(sorted(seen))} "
              "(bounded, scoped, no quoting).", file=sys.stderr)


def _install_shell_hint() -> None:
    if os.environ.get("JCODE_IPYTHON_SHELL_HINT", "1") == "0":
        return
    try:
        from IPython import get_ipython
    except ImportError:
        return
    ip = get_ipython()
    if ip is None:
        return
    sys.addaudithook(_hint_audit)  # cannot be removed; it only records command names
    ip.events.register("pre_run_cell", _hint_pre)
    ip.events.register("post_run_cell", _hint_post)


_install_shell_hint()
