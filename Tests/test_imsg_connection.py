import importlib.machinery
import importlib.util
import hashlib
import json
import os
from unittest import mock
from pathlib import Path
import re
import shlex
import subprocess
import sys
import unittest
import tempfile
import time

script = Path(__file__).resolve().parents[1] / "Scripts/imsg/imcp-imsg"
loader = importlib.machinery.SourceFileLoader("imcp_imsg", str(script))
spec = importlib.util.spec_from_loader(loader.name, loader)
imsg = importlib.util.module_from_spec(spec)
loader.exec_module(imsg)
CATALOG = script.parents[2] / "App/Services/imsg-tools.json"


class ImsgConnectionTests(unittest.TestCase):
    def test_wrapper_routing(self):
        for method in imsg.METHODS:
            for mode in ("imsg-vm", "lume"):
                argv = imsg.command(mode, "", method)
                self.assertEqual(Path(argv[0]).name, "imsg-vm")
                self.assertEqual(argv[1:], ["imsg" if method == "send" else "imsg-ro", "rpc"])

    def test_local_executable_is_used_for_reads_and_writes(self):
        with tempfile.TemporaryDirectory(prefix="local imsg ") as directory:
            binary = Path(directory) / "imsg"
            binary.touch(mode=0o700)
            for method in imsg.METHODS:
                self.assertEqual(imsg.command("local", str(binary), method), [str(binary), "rpc"])
            for path in ["relative/imsg", str(binary) + " missing"]:
                with self.assertRaises(ValueError):
                    imsg.command("local", path, "status")

    def test_ssh_uses_a_fixed_remote_command(self):
        self.assertEqual(imsg.command("ssh", "messages-vm", "send")[-3:],
                         ["--", "messages-vm", "/usr/local/bin/imsg rpc"])
        for host in ("-F", "invalid alias", "vm\n", ""):
            with self.assertRaises(ValueError):
                imsg.command("ssh", host, "status")

    def test_params_cannot_trigger_other_actions(self):
        for method, params in [
            ("read", {}), ("send", {"to": "a", "file": []}),
            ("send", {"chat_id": 2, "to": "a", "text": "test"}),
            ("send", {"to": "x", "text": {"path": "/tmp/test"}}),
            ("messages.history", {}), ("chats.list", {"limit": True}),
            ("messages.search", {"limit": 101, "query": "a"}),
        ]:
            with self.assertRaises(ValueError):
                imsg.validate({"method": method, "params": params})

    def test_catalog_binds_native_methods_and_preserves_cli_values(self):
        ops = imsg.imsg_operations
        catalog = json.loads((script.parents[2] / "App/Services/imsg-tools.json").read_text())
        with mock.patch.object(ops, "catalog", return_value=catalog):
            with self.assertRaises(ValueError):
                ops.execute("account", {"native_params": {"method":"send"}}, "ssh", "vm", imsg.command, None, None)
            rpc = mock.Mock()
            ops.execute("after", {"native_params":{"since_rowid":10}}, "imsg-vm", "", imsg.command, rpc, None)
            argv, request = rpc.call_args.args
            self.assertEqual(argv[-2:], ["imsg-ro", "rpc"])
            self.assertEqual(request["method"], "messages.after")
            capture = mock.Mock(return_value=b'{"ok":true}')
            ops.execute("poll_send", {"chat":"test", "option":["-a","b"], "question":"a b"}, "local",
                        "/test", lambda *_: ["/test/imsg","rpc"], None, capture)
            self.assertIn("--question=a b", capture.call_args.args[0])
            self.assertIn("--option=-a", capture.call_args.args[0])

    def test_files_must_be_inside_the_chosen_folder(self):
        ops = imsg.imsg_operations
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp) / "outbox"
            folder.mkdir()
            inside = folder / "photo.jpg"
            inside.write_bytes(b"x")
            secret = Path(tmp) / "id_ed25519"
            secret.write_bytes(b"key")
            (folder / "link").symlink_to(secret)
            (folder / "loop").symlink_to(folder / "loop")
            resolved = str(inside.resolve())
            for mode in ("local", "imsg-vm"):
                self.assertEqual(ops.confine_files({"file": str(inside)}, mode, str(folder))["file"], resolved)
                for path in [str(secret), str(folder / "link"), str(folder / ".." / "id_ed25519"),
                             "outbox/photo.jpg", str(folder), str(folder / "missing"), str(folder / "loop")]:
                    with self.assertRaises((ValueError, OSError), msg=path):
                        ops.confine_files({"file": path}, mode, str(folder))
                with self.assertRaisesRegex(ValueError, "Choose a folder"):
                    ops.confine_files({"photo": str(inside)}, mode, None)
            # Over SSH the path names a file on the remote Mac.
            self.assertEqual(ops.confine_files({"file": "/remote/a"}, "ssh", None), {"file": "/remote/a"})
            self.assertEqual(ops.confine_files({"text": "hi"}, "local", None), {"text": "hi"})

            catalog = json.loads((script.parents[2] / "App/Services/imsg-tools.json").read_text())
            capture = mock.Mock(return_value=b'{"ok":true}')
            with mock.patch.object(ops, "catalog", return_value=catalog):
                for name, params in [("send_attachment", {"chat": "c", "file": str(secret)}),
                                     ("send_attachment", {"native_params": {"chat": "c"}}),
                                     ("send_tracked", {"native_params": {"to": "a", "file": str(secret)}}),
                                     ("send_tracked", {"native_params": {"to": "a", "x": [{"path": "/a"}]}})]:
                    with self.assertRaises((ValueError, OSError), msg=name):
                        ops.execute(name, params, "local", "/test", lambda *_: ["/test/imsg", "rpc"],
                                    mock.Mock(), capture, str(folder))
                capture.assert_not_called()
                ops.execute("send_attachment", {"chat": "c", "file": str(inside)}, "local", "/test",
                            lambda *_: ["/test/imsg", "rpc"], None, capture, str(folder))
                self.assertIn("--file=" + resolved, capture.call_args.args[0])

    def test_catalog_digest_and_stale_exports(self):
        ops = imsg.imsg_operations
        bundled = script.parents[2] / "App/Services/imsg-tools.json"
        # The helper reads imsg-tools.json beside itself; point it at the bundled copy.
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(ops, "HERE", Path(tmp)):
            (Path(tmp) / "imsg-tools.json").write_bytes(bundled.read_bytes())
            ops.check_catalog(None)
            ops.check_catalog(hashlib.sha256(bundled.read_bytes()).hexdigest())
            with self.assertRaisesRegex(ValueError, "install-imsg-connection"):
                ops.check_catalog("0" * 64)
            with self.assertRaisesRegex(ValueError, "install-imsg-connection"):
                ops.execute("account", {}, "local", "", imsg.command, None, None, None, "0" * 64)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            old, new, other = (root / "imcp-attachment-old"), (root / "imcp-attachment-new"), (root / "keep-me")
            for folder in (old, new, other):
                folder.mkdir()
                (folder / "a.jpg").write_bytes(b"x")
            (root / "imcp-attachment-link").symlink_to(other)
            stale = time.time() - ops.EXPORT_LIFETIME - 60
            for path in (old, other):
                os.utime(path, (stale, stale))
            ops.prune_exports(root)
            self.assertFalse(old.exists())
            self.assertTrue(new.exists() and other.exists() and (other / "a.jpg").exists())
            self.assertTrue((root / "imcp-attachment-link").is_symlink())

    def test_attachment_export_checks_directory_and_symlinks(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            folder = home / "Library/Messages/Attachments"
            folder.mkdir(parents=True)
            sample = folder / "image.png"
            sample.write_bytes(b"sample")
            (folder / "alias").symlink_to(sample)
            for path, ok in [(sample, True), (folder/"alias", False), (folder/".."/"Attachments"/"image.png", False)]:
                child = subprocess.run([sys.executable, str(script.with_name("imsg_attachment.py"))],
                                       input=json.dumps(str(path)).encode(), capture_output=True,
                                       env={**os.environ,"HOME":tmp})
                self.assertEqual(child.returncode == 0, ok)
                if ok:
                    self.assertEqual(child.stdout, b"sample")

    def test_send_round_trip_uses_only_a_fake_child(self):
        params = {"to": "test@example.invalid", "text": 'a\n"b" ' * 1800}
        request = imsg.validate({"method": "send", "params": params})
        child = ("import sys,json; r=json.load(sys.stdin); "
                 "print(json.dumps(dict(jsonrpc='2.0',id=r['id'],result=r['params'])))")
        self.assertEqual(imsg.exchange([sys.executable, "-c", child], request), {"result": params})

    def test_rpc_error_keeps_retry_information(self):
        error = {"message": "uncertain", "data": {"retry_safe": False}}
        response = json.dumps({"jsonrpc": "2.0", "id": 1, "error": error})
        self.assertEqual(imsg.exchange(["/bin/echo", response], {}), {"error": error})

    def test_timeout_stops_a_child_that_never_reads(self):
        with self.assertRaises((TimeoutError, subprocess.TimeoutExpired)):
            imsg.exchange(["/bin/sleep", "20"], {"input": "x" * 60000}, timeout=0.15)

    def test_wrong_id_and_oversized_response_fail(self):
        with self.assertRaisesRegex(ValueError, "Unexpected"):
            imsg.exchange(["/bin/echo", '{"jsonrpc":"2.0","id":true,"result":{}}'], {})
        with self.assertRaisesRegex(ValueError, "exceeded"):
            imsg.exchange([sys.executable, "-c", "print('x'*9000000)"], {})

    def test_every_change_tool_is_confirmed_starts_off_or_is_a_signal(self):
        tools = json.loads(CATALOG.read_text())["tools"]
        # Tools that change only the user's own state, or send a signal that carries
        # nothing the client wrote, so they need no confirmation window.
        unconfirmed = {"chat_mark", "icloud_sync", "notify_anyways", "read", "typing"}
        self.assertLessEqual(unconfirmed, tools.keys())
        for name, spec in tools.items():
            outbound, removes = spec.get("outbound"), spec.get("removes", False)
            if spec["read"]:
                self.assertFalse(outbound or removes or name in unconfirmed, name)
                continue
            # A new change tool has to be placed in exactly one group before it ships.
            self.assertEqual([bool(outbound), removes is True, name in unconfirmed].count(True), 1, name)
            if outbound:
                self.assertTrue(isinstance(outbound, str) and 0 < len(outbound) <= 40, name)
            if re.search(r"delete|unsend|leave|remove|clear", name):
                self.assertIs(removes, True, name)

    def test_catalog_lists_the_helper_it_was_built_with(self):
        manifest = json.loads(CATALOG.read_text())["helper"]
        actual = {name: hashlib.sha256((script.parent / name).read_bytes()).hexdigest() for name in manifest}
        self.assertEqual(manifest, actual, 'Update "helper" in App/Services/imsg-tools.json')
        installer = (script.parents[1] / "install-imsg-connection.sh").read_text()
        self.assertEqual(set(re.findall(r'"\$dir/([^"]+)"', installer)), set(manifest) | {"imsg-tools.json"})

    def test_check_only_returns_what_imsg_would_get_without_running_it(self):
        ops = imsg.imsg_operations
        catalog = json.loads(CATALOG.read_text())
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp) / "outbox"
            folder.mkdir()
            (folder / "photo.jpg").write_bytes(b"x")
            command, exchange, capture = mock.Mock(), mock.Mock(), mock.Mock()
            with mock.patch.object(ops, "catalog", return_value=catalog):
                reply = ops.execute("send_attachment", {"chat": "c", "file": str(folder / ".." / "outbox" / "photo.jpg")},
                                    "local", "", command, exchange, capture, str(folder), None, True)
            self.assertEqual(reply, {"result": {"chat": "c", "file": str((folder / "photo.jpg").resolve())}})
            for fake in (command, exchange, capture):
                fake.assert_not_called()
        for line, expected in [({"method": "check:send", "params": {"to": "a", "text": "hi"}},
                                {"result": {"to": "a", "text": "hi"}}),
                               ({"method": "check:send", "params": {"text": "hi"}}, "error"),
                               ({"method": "check:read", "params": {}}, "error")]:
            child = subprocess.run([sys.executable, str(script), "local", "/nonexistent/imsg"],
                                   input=json.dumps(line).encode(), capture_output=True, timeout=30)
            reply = json.loads(child.stdout)
            self.assertEqual(reply if expected != "error" else next(iter(reply)), expected, line)

    def test_validation_names_the_fields(self):
        ops = imsg.imsg_operations
        catalog = json.loads(CATALOG.read_text())
        with mock.patch.object(ops, "catalog", return_value=catalog):
            with self.assertRaisesRegex(ValueError, "^Missing required imsg parameter: chat$"):
                ops.execute("tapback", {"message": "g", "kind": "love"}, "local", "", imsg.command, None, None)
            with self.assertRaisesRegex(ValueError, "^Unknown imsg parameter: colour, size$"):
                ops.execute("tapback", {"chat": "c", "message": "g", "kind": "love", "size": 1, "colour": "red"},
                            "local", "", imsg.command, None, None)

    def test_native_params_for_tools_that_send_files_only_over_ssh(self):
        ops = imsg.imsg_operations
        catalog = json.loads(CATALOG.read_text())
        native = {"native_params": {"chat_guid": "c", "text": "hi"}}
        exchange = mock.Mock(return_value={"result": {}})
        with mock.patch.object(ops, "catalog", return_value=catalog):
            for mode in ("local", "imsg-vm"):
                with self.assertRaisesRegex(ValueError, "only its typed fields"):
                    ops.execute("send_rich", native, mode, "", imsg.command, exchange, None)
            exchange.assert_not_called()
            ops.execute("send_rich", native, "ssh", "vm", imsg.command, exchange, None)
            self.assertEqual(exchange.call_args.args[1]["params"], native["native_params"])

    def test_multipart_file_parts_must_be_inside_the_chosen_folder(self):
        ops = imsg.imsg_operations
        catalog = json.loads(CATALOG.read_text())
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp) / "outbox"
            folder.mkdir()
            (folder / "photo.jpg").write_bytes(b"x")
            secret = Path(tmp) / "id_ed25519"
            secret.write_bytes(b"key")
            (folder / "link").symlink_to(secret)
            resolved = str((folder / "photo.jpg").resolve())
            run = lambda params, mode="local", check=True, capture=None: ops.execute(
                "send_multipart", params, mode, "/test", lambda *_: ["/test/imsg", "rpc"], None,
                capture or mock.Mock(), str(folder), None, check)
            parts = json.dumps([{"text": "Här"}, {"file": str(folder / ".." / "outbox" / "photo.jpg")}])
            with mock.patch.object(ops, "catalog", return_value=catalog):
                checked = run({"chat": "c", "parts": parts})["result"]
                self.assertEqual(json.loads(checked["parts"]), [{"text": "Här"}, {"file": resolved}])
                capture = mock.Mock(return_value=b'{"ok":true}')
                run({"chat": "c", "parts": parts}, check=False, capture=capture)
                argv = capture.call_args.args[0]
                self.assertEqual(argv[:2], ["/test/imsg", "send-multipart"])
                self.assertEqual(json.loads(next(a for a in argv if a.startswith("--parts="))[8:])[1],
                                 {"file": resolved})
                for bad in [[{"file": str(secret)}], [{"file": str(folder / "link")}], [{"file": "outbox/photo.jpg"}],
                            [{"text": "a", "file": resolved}], [{"file": resolved, "text_formatting": []}],
                            [{"text": "@Ann", "mentions": [{"start": 0, "length": 4, "handle": "+15550100"}]}],
                            [{"text": ""}], [{"text": "a"}] * 21, [], {"text": "a"}, ["a"]]:
                    with self.assertRaises((ValueError, OSError), msg=bad):
                        run({"chat": "c", "parts": json.dumps(bad)})
                with self.assertRaises(ValueError):
                    run({"chat": "c", "parts": "not json"})
                # Over SSH the path names a file on the remote Mac, but the parts are still checked.
                remote = json.dumps([{"file": "/remote/a.jpg"}])
                self.assertEqual(run({"chat": "c", "parts": remote}, "ssh")["result"]["parts"], remote)
                with self.assertRaises(ValueError):
                    run({"chat": "c", "parts": json.dumps([{"text": "a", "mentions": []}])}, "ssh")

    def test_send_later_checks_the_time_before_asking(self):
        ops = imsg.imsg_operations
        now = 1_800_000_000  # 2027-01-15T08:00:00Z
        ops.check_send_at("2027-01-15T10:00:00+01:00", now)
        ops.check_send_at("2027-01-29T08:00:00Z", now)
        ops.check_send_at("2027-01-15T08:30:00.250Z", now)
        for value in ["2027-01-15T08:00:00Z", "2027-01-29T08:00:01Z", "2027-01-16T09:00:00",
                      "2027-01-16 09:00:00+01:00", "2027-13-16T09:00:00Z", "tomorrow", "2027-01-16T09:00:00+0100"]:
            with self.assertRaises(ValueError, msg=value):
                ops.check_send_at(value, now)
        catalog = json.loads(CATALOG.read_text())
        self.assertNotIn("rpc", catalog["tools"]["send_later"])
        capture = mock.Mock(return_value=b'{"ok":true}')
        soon = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() + 3600))
        with mock.patch.object(ops, "catalog", return_value=catalog):
            ops.execute("send_later", {"chat": "c", "text": "God morgon", "send_at": soon}, "imsg-vm", "",
                        imsg.command, None, capture)
            self.assertEqual(capture.call_args.args[0][1:], ["imsg", "send-rich", "--chat=c", "--text=God morgon",
                                                             "--send-at=" + soon, "--json"])
            for params in [{"chat": "c", "text": "a", "send_at": "2020-01-01T00:00:00Z"},
                           {"chat": "c", "text": "a", "send_at": soon, "file": "/a"},
                           {"native_params": {"chat_guid": "c", "text": "a"}}]:
                with self.assertRaises(ValueError, msg=params):
                    ops.execute("send_later", params, "ssh", "vm", imsg.command, None, capture)
        self.assertEqual(capture.call_count, 1)

    def test_app_balloon_icloud_and_edit_history_reach_imsg(self):
        ops = imsg.imsg_operations
        catalog = json.loads(CATALOG.read_text())
        capture = mock.Mock(return_value=b'{"ok":true}')
        exchange = mock.Mock(return_value={"result": {}})
        balloon = {"chat_id": 42, "balloon_id": "com.apple.messages.MSMessageExtensionBalloonPlugin:ABCDE12345:com.example",
                   "app_name": "Example", "summary": "Approve?", "session": "5D6F0E1C-3B0A-4C2B-9E7D-0A1B2C3D4E5F",
                   "replace": "guid-1", "url": "data:,x"}
        with mock.patch.object(ops, "catalog", return_value=catalog):
            self.assertEqual(ops.execute("send_balloon", balloon, "imsg-vm", "", imsg.command, None, capture, None,
                                         None, True), {"result": balloon})
            capture.assert_not_called()
            ops.execute("send_balloon", balloon, "imsg-vm", "", imsg.command, None, capture)
            self.assertEqual(capture.call_args.args[0][1:4], ["imsg", "send-balloon", "--chat-id=42"])
            self.assertIn("--app-name=Example", capture.call_args.args[0])
            self.assertIn("--replace=guid-1", capture.call_args.args[0])
            with self.assertRaisesRegex(ValueError, "^Unknown imsg parameter: url_file$"):
                ops.execute("send_balloon", {**balloon, "url_file": "/a"}, "ssh", "vm", imsg.command, None, capture)
            # Reading the sync state uses the read-only wrapper; starting a sync uses the one that changes.
            ops.execute("icloud_status", {}, "imsg-vm", "", imsg.command, None, capture)
            self.assertEqual(capture.call_args.args[0][1:], ["imsg-ro", "icloud", "status", "--json"])
            ops.execute("icloud_sync", {}, "imsg-vm", "", imsg.command, None, capture)
            self.assertEqual(capture.call_args.args[0][1:], ["imsg", "icloud", "sync", "--json"])
            ops.execute("history_options", {"chat_id": 4, "edit_history": True}, "imsg-vm", "", imsg.command, None,
                        capture)
            self.assertEqual(capture.call_args.args[0][1:], ["imsg-ro", "history", "--chat-id=4", "--edit-history",
                                                             "--json"])
            ops.execute("after", {"since_rowid": 9, "include_edit_history": True}, "imsg-vm", "", imsg.command,
                        exchange, None)
            self.assertEqual(exchange.call_args.args[1]["params"], {"since_rowid": 9, "include_edit_history": True})
        tools = catalog["tools"]
        self.assertIn("edit_history", tools["watch"]["fields"])
        self.assertEqual(tools["send_balloon"]["outbound"], "Send App Balloon")
        self.assertEqual(tools["send_later"]["outbound"], "Schedule Message")

    def test_watch_over_ssh_stops_itself_after_the_window(self):
        ops = imsg.imsg_operations
        catalog = json.loads(CATALOG.read_text())
        capture = mock.Mock(return_value=b"")
        with mock.patch.object(ops, "catalog", return_value=catalog):
            ops.execute("watch", {"chat_id": 4, "seconds": 3}, "ssh", "vm", imsg.command, None, capture)
        remote = shlex.split(capture.call_args.args[0][-1])
        self.assertEqual(remote[:5], ["/bin/sh", "-c", ops.WATCH_GUARD, "sh", "5"])
        self.assertEqual(remote[5:], ["/usr/local/bin/imsg", "watch", "--chat-id=4", "--json"])
        self.assertEqual(ops.invocation(["/test/imsg", "rpc"], "local", ["watch"], 5), ["/test/imsg", "watch"])
        # The guard stops a command that never ends on its own...
        start = time.monotonic()
        child = subprocess.run(["/bin/sh", "-c", ops.WATCH_GUARD, "sh", "1", "/bin/sleep", "30"],
                               capture_output=True, timeout=10)
        self.assertLess(time.monotonic() - start, 5)
        self.assertNotEqual(child.returncode, 0)
        # ...and passes an early failure on at once, with its status and message.
        start = time.monotonic()
        child = subprocess.run(["/bin/sh", "-c", ops.WATCH_GUARD, "sh", "20", "/bin/sh", "-c", "echo bad >&2; exit 3"],
                               capture_output=True, timeout=10)
        self.assertLess(time.monotonic() - start, 5)
        self.assertEqual((child.returncode, child.stderr.strip()), (3, b"bad"))


if __name__ == "__main__":
    unittest.main()
