"""Drive the native download smoke test with deliberately failing loopback responses."""
import collections
import http.server
from pathlib import Path
import subprocess
import sys
import threading

requests = collections.Counter()
interrupted = threading.Event()
resume_server = threading.Event()


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        requests[self.path] += 1
        if self.path == "/interrupt":
            interrupted.set()
            resume_server.wait(10)
            return
        body = b"incomplete"
        status = 503 if self.path == "/error" else 200
        length = 57344 if self.path == "/drop" else len(body)
        self.send_response(status)
        self.send_header("Content-Length", str(length))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)


with http.server.HTTPServer(("127.0.0.1", 0), Handler) as server:
    worker = threading.Thread(target=server.serve_forever)
    worker.start()
    command = [*sys.argv[1:], f"http://127.0.0.1:{server.server_port}"]
    try:
        with subprocess.Popen([*command, "--interrupt"]) as child:
            try:
                assert interrupted.wait(10), "Downloader did not reach the loopback server"
            finally:
                if child.poll() is None:
                    child.kill()
                resume_server.set()
            assert child.wait() == -9
        work = Path(sys.argv[2]) / "error"
        assert (work / ".bridgeplay-components-download").is_dir()
        archive = work / "Bridgeplay-Installer.zip"
        old_archive = archive.read_bytes()
        subprocess.run(command, check=True, timeout=90)
        assert list(work.iterdir()) == [archive] and archive.read_bytes() == old_archive
        print("PASS SIGKILL during download and cleanup on retry")
    finally:
        server.shutdown()
        worker.join()

assert requests == {"/interrupt": 1, "/error": 3, "/short": 3, "/drop": 4}, requests
print(f"PASS HTTP request limits {dict(requests)}")
