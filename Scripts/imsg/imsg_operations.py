"""Run the published imsg operations on the selected Mac."""
from datetime import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import stat
import tempfile
import time

HERE = Path(__file__).resolve().parent
# Fields that name a file for imsg to read. A multipart message's file parts are confined as well.
FILE_FIELDS = ("file", "photo", "parts_file", "format_file")
# Keys that native parameters could use for a file.
NATIVE_FILE_KEYS = {"file", "files", "file_path", "path", "paths", "photo", "parts_file", "format_file"}
# How far ahead Messages' Send Later accepts a time.
SEND_LATER_LEAD = 14 * 24 * 60 * 60
# An ISO 8601 time with a UTC offset, as imsg parses send_at.
INTERNET_TIME = re.compile(r"(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.\d+)?(Z|[+-]\d{2}:\d{2})")


def multipart_parts(value):
    """Parse multipart parts as imsg does: 1 to 20 objects, each with text or with a file alone.

    Mentions are refused, since the confirmation window can't show whom they notify.
    """
    try:
        parts = json.loads(value)
    except ValueError:
        parts = None
    if not isinstance(parts, list) or not 1 <= len(parts) <= 20:
        raise ValueError("parts must be a JSON array of 1 to 20 parts")
    for part in parts:
        keys = set(part) if isinstance(part, dict) else None
        if keys == {"file"}:
            valid = isinstance(part["file"], str) and bool(part["file"].strip()) and "\x00" not in part["file"]
        else:
            valid = (keys is not None and "text" in keys and keys <= {"text", "text_formatting"}
                     and isinstance(part["text"], str) and bool(part["text"])
                     and isinstance(part.get("text_formatting", []), list))
        if not valid:
            raise ValueError("Each part needs text, with optional text_formatting, or file alone")
    return parts


def check_send_at(value, now=None):
    """Require a time with a UTC offset, in the future and at most 14 days ahead, as Messages does."""
    match = INTERNET_TIME.fullmatch(value)
    try:
        moment = datetime.fromisoformat(match[1] + ("+00:00" if match[2] == "Z" else match[2]))
    except (TypeError, ValueError):
        raise ValueError("send_at must be an ISO 8601 time with a UTC offset, "
                         "such as 2026-01-02T09:00:00+01:00") from None
    lead = moment.timestamp() - (time.time() if now is None else now)
    if not 0 < lead <= SEND_LATER_LEAD:
        raise ValueError("send_at must be in the future and at most 14 days ahead")


def confine_path(key, value, root):
    path = Path(value).expanduser()
    if not path.is_absolute():
        raise ValueError(f"{key} must be an absolute path")
    try:
        real = path.resolve(strict=True)
    except RuntimeError:  # Python 3.9 reports a symlink loop this way.
        raise ValueError(f"{key} is a symbolic link loop") from None
    if root not in real.parents or not real.is_file():
        raise ValueError(f"{key} must be a file inside the folder chosen in Settings > Messages")
    return str(real)


def confine_files(params, mode, folder):
    """Resolve each file field and file part, and require it inside the folder chosen in Settings > Messages.

    imsg and imsg-vm read the file on this Mac. Over SSH the path names a file on the
    remote Mac, which this Mac cannot check. A path resolves once, so a file swapped for
    a link after the check still needs write access to the chosen folder.
    """
    paths = {key: params[key] for key in FILE_FIELDS if key in params}
    parts = multipart_parts(params["parts"]) if "parts" in params else []
    file_parts = [part for part in parts if "file" in part]
    if mode == "ssh" or not (paths or file_parts):
        return params
    if not isinstance(folder, str) or not folder:
        raise ValueError("Choose a folder for files to send in Settings > Messages")
    root = Path(folder).resolve(strict=True)
    confined = dict(params)
    for key, value in paths.items():
        confined[key] = confine_path(key, value, root)
    if file_parts:
        for part in file_parts:
            part["file"] = confine_path("A file part", part["file"], root)
        confined["parts"] = json.dumps(parts, ensure_ascii=False)
    return confined


def names_file(value):
    if isinstance(value, dict):
        return any(key in NATIVE_FILE_KEYS or names_file(item) for key, item in value.items())
    if isinstance(value, list):
        return any(names_file(item) for item in value)
    return False


# Exported attachments stay this long for the client to read, then a later export removes them.
EXPORT_LIFETIME = 24 * 60 * 60


def catalog():
    return json.loads((HERE / "imsg-tools.json").read_text())


def check_catalog(expected):
    """Fail when the app's bundled catalog differs from the one installed beside this helper."""
    if expected is None:
        return
    installed = hashlib.sha256((HERE / "imsg-tools.json").read_bytes()).hexdigest()
    if expected != installed:
        raise ValueError("The installed imsg helper doesn't match this iMCP build. "
                         "Run Scripts/install-imsg-connection.sh again.")


def prune_exports(root=None, now=None):
    """Remove this user's attachment export folders that are older than EXPORT_LIFETIME."""
    root = Path(root or tempfile.gettempdir())
    now = time.time() if now is None else now
    for folder in root.glob("imcp-attachment-*"):
        try:
            info = folder.lstat()
            if (stat.S_ISDIR(info.st_mode) and info.st_uid == os.getuid()
                    and now - info.st_mtime > EXPORT_LIFETIME):
                shutil.rmtree(folder)
        except OSError:
            continue


def cli_arguments(spec, params, fields):
    args = spec["route"].split()
    for key, value in params.items():
        if key == "seconds":
            continue
        option = "--" + key.replace("_", "-")
        kind = fields[key][0]
        if kind == "boolean":
            if value:
                args.append(option)
        else:
            for item in value if kind == "array" else [value]:
                # One token per value, including leading hyphens and embedded spaces.
                args.append(f"{option}={item}")
    return args + ["--json"]


def validate(spec, params, fields):
    if not isinstance(params, dict):
        raise ValueError("Unknown imsg parameter")
    # Name the fields: a tool's schema can't mark them required, since native_params may replace them.
    unknown = sorted(params.keys() - set(spec["fields"]))
    if unknown:
        raise ValueError("Unknown imsg parameter: " + ", ".join(unknown))
    missing = [key for key in spec.get("required", ()) if key not in params]
    if missing:
        raise ValueError("Missing required imsg parameter: " + ", ".join(missing))
    for key, val in params.items():
        kind = fields[key][0]
        valid = {"string": isinstance(val, str) and bool(val.strip()) and "\x00" not in val,
                 "integer": type(val) is int, "number": type(val) in (float, int),
                 "boolean": type(val) is bool,
                 "array": isinstance(val, list) and all(isinstance(v, str) and v and "\x00" not in v for v in val)}
        if not valid[kind]:
            raise ValueError(f"Invalid {key}")
    if "seconds" in params and not 1 <= params["seconds"] <= 30:
        raise ValueError("Use an observation window of 1 to 30 seconds")
    if "limit" in params and not 1 <= params["limit"] <= (500 if spec["route"] == "rpc:messages.after" else 100):
        raise ValueError("Invalid page size")
    # Checked here as well, so the person is never asked to approve a send that imsg would refuse.
    if "parts" in params:
        multipart_parts(params["parts"])
    if "send_at" in params:
        check_send_at(params["send_at"])


# sshd sends no signal to a command without a terminal when the client goes away, and imsg watch
# never reads its input, so over SSH it would run on after the observation window. The guard stops
# it after $1 seconds and otherwise exits with its status, so an early error still reaches the app.
WATCH_GUARD = ('t=$1; shift; "$@" & c=$!; (sleep "$t"; kill "$c") </dev/null >/dev/null 2>&1 & '
               'w=$!; wait "$c"; s=$?; kill "$w" 2>/dev/null; exit "$s"')


def invocation(rpc_argv, mode, args, deadline=None):
    if mode != "ssh":
        return rpc_argv[:-1] + args
    remote = ["/usr/local/bin/imsg", *args]
    if deadline:
        remote = ["/bin/sh", "-c", WATCH_GUARD, "sh", str(deadline), *remote]
    return rpc_argv[:-1] + [shlex.join(remote)]


def attachment(mode, target, path, command, capture):
    # Only this fixed reader runs remotely. The requested path travels on stdin.
    reader = (HERE / "imsg_attachment.py").read_text()
    argv = ["/usr/bin/python3", "-c", reader]
    if mode in ("lume", "imsg-vm"):
        argv = [str(Path.home() / ".local/bin/imsg-vm"), "ssh", shlex.join(argv)]
    elif mode == "ssh":
        argv = command(mode, target, "status")[:-1] + [shlex.join(argv)]
    elif mode != "local":
        raise ValueError("Unknown imsg mode")
    data = capture(argv, json.dumps(path).encode(), timeout=60, maximum=64*1024*1024)
    prune_exports()
    folder = Path(tempfile.mkdtemp(prefix="imcp-attachment-"))
    output = folder / Path(path).name
    try:
        with output.open("xb") as fp:
            fp.write(data)
    except BaseException:
        output.unlink(missing_ok=True)
        folder.rmdir()
        raise
    return {"result": {"path": str(output), "bytes": len(data)}}


def execute(name, params, mode, target, command, exchange, capture, folder=None, digest=None, check_only=False):
    check_catalog(digest)
    definitions = catalog()
    spec = definitions["tools"].get(name)
    if spec is None:
        raise ValueError("Unknown imsg operation")
    route = spec["route"]
    params = params.copy()
    native = params.pop("native_params", None)
    subscribing = spec.get("rpc") in ("watch.subscribe", "bridge.events.subscribe")
    seconds = params.pop("seconds", 5) if subscribing else None
    if subscribing and (type(seconds) is not int or not 1 <= seconds <= 30):
        raise ValueError("Use an observation window of 1 to 30 seconds")
    if native is not None:
        if not spec.get("rpc") or not isinstance(native, dict) or params:
            raise ValueError("Use native_params alone, with optional seconds for subscriptions")
        # A native method's own keys could name a file, so a tool that can send one
        # takes only its typed fields here, whatever native_params holds.
        if mode != "ssh" and set(spec["fields"]) & set(FILE_FIELDS):
            raise ValueError("With imsg and imsg-vm, this tool takes only its typed fields, "
                             "so the Messages folder setting can limit its files")
        if mode != "ssh" and names_file(native):
            raise ValueError("Pass files through the typed fields, which the Messages folder setting limits")
        params, route = native, "rpc:" + spec["rpc"]
    else:
        validate(spec, params, definitions["fields"])
        params = confine_files(params, mode, folder)
    if check_only:
        # The app shows these to the person for approval, then sends the request again.
        return {"result": params}
    if route == "attachment":
        return attachment(mode, target, params["path"], command, capture)
    # The wrapper authorizes each read again. Write commands use its standard imsg entry point.
    base = command(mode, target, "status" if spec["read"] else "send")
    if route == "completions":
        shell = params["shell"]
        if shell not in ("bash", "zsh", "fish"):
            raise ValueError("Use bash, zsh or fish")
        data = capture(invocation(base, mode, ["completions", shell]), b"")
        return {"result": {"shell": shell, "text": data.decode()}}
    if route.startswith("rpc:"):
        request = {"jsonrpc": "2.0", "id": 1, "method": route[4:], "params": params}
        if not subscribing:
            return exchange(base, request)
        raw = capture(base, json.dumps(request).encode() + b"\n", timeout=seconds, window=True, hold_input=True)
        events = []
        ack = None
        for line in raw.splitlines():
            record = json.loads(line)
            if record.get("id") == 1:
                if "error" in record:
                    return {"error": record["error"]}
                ack = record.get("result")
            elif "method" in record:
                events.append(record)
        if ack is None:
            raise ValueError("imsg did not acknowledge the subscription within the observation window")
        return {"result": {"events": events, "subscription": ack, "closed": True}}
    args = cli_arguments(spec, params, definitions["fields"])
    watching = route == "watch"
    output = capture(invocation(base, mode, args, seconds + 2 if watching else None), b"",
                     timeout=seconds if watching else 60, window=watching)
    if not watching and output.strip():
        try:
            return {"result": json.loads(output)}
        except json.JSONDecodeError:
            pass  # Some imsg commands emit multiple JSON lines.
    records = [json.loads(line) for line in output.splitlines() if line.strip()]
    return {"result": records[0] if len(records) == 1 and not watching else records}
