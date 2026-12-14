"""Real Windows smoke test: independent SFTPGo portable engine, bcrypt password, file write/read."""
import bcrypt
import json
import pathlib
import socket
import subprocess
import tempfile
import time
import paramiko
import sys

engine = pathlib.Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(prefix="landock-engine-test-") as tmp:
    root = pathlib.Path(tmp)
    share = root / "share"
    share.mkdir()
    password = "test-only-strong-password-123"
    (root / "password.hash").write_bytes(bcrypt.hashpw(password.encode(), bcrypt.gensalt(rounds=12, prefix=b"2a")))
    with socket.socket() as reservation:
        reservation.bind(("127.0.0.1", 0))
        port = reservation.getsockname()[1]
    (root / "sftpgo.json").write_text(json.dumps({
        "sftpd": {"bindings": [{"address": "127.0.0.1", "port": port}],
                  "host_keys": [str(root / "id_ed25519")],
                  "password_authentication": True, "enabled_ssh_commands": []},
        "common": {"defender": {"enabled": True, "driver": "memory"}},
    }), encoding="utf-8")
    args = [str(engine), "portable", "--config-dir", str(root), "--config-file", str(root / "sftpgo.json"),
            "--directory", str(share), "--username", "landock_sftp", "--password-file", str(root / "password.hash"),
            "--sftpd-port", str(port), "--ftpd-port", "-1", "--webdav-port", "-1", "--httpd-port", "-1",
            "--ssh-commands=", "--permissions", "list,download,upload,overwrite,delete,rename,create_dirs",
            "--log-file-path", str(root / "sftpgo.log")]
    with open(root / "output.log", "wb") as output:
        proc = subprocess.Popen(args, cwd=root, stdout=output, stderr=subprocess.STDOUT)
        try:
            for _ in range(100):
                if proc.poll() is not None:
                    raise RuntimeError(f"engine exited: {proc.returncode}")
                try:
                    with socket.create_connection(("127.0.0.1", port), timeout=0.25):
                        break
                except OSError:
                    time.sleep(0.2)
            else:
                raise RuntimeError("listener did not start")
            transport = paramiko.Transport(("127.0.0.1", port))
            try:
                transport.connect(username="landock_sftp", password=password)
                assert transport.get_remote_server_key().get_name() == "ssh-ed25519"
                client = paramiko.SFTPClient.from_transport(transport)
                try:
                    with client.open("test.txt", "w") as f:
                        f.write(b"LanDock smoke test")
                    with client.open("test.txt", "rb") as f:
                        assert f.read() == b"LanDock smoke test"
                    assert "test.txt" in client.listdir("/")
                    assert client.normalize("/..") == "/"
                finally:
                    client.close()
            finally:
                transport.close()
            assert (share / "test.txt").read_bytes() == b"LanDock smoke test"
            print("SFTPGo handshake, bcrypt login, isolated file read/write: passed")
        except Exception:
            for p in [root / "output.log", root / "sftpgo.log"]:
                if p.exists():
                    print(p.read_text(encoding="utf-8", errors="replace")[-8000:])
            raise
        finally:
            proc.terminate()
            proc.wait(timeout=10)
