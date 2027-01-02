"""HTTP/1.1 static file server with RFC 7233 byte-range support for HTML5 video seeking."""

from http import HTTPStatus
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
import re
import shutil

_RANGE_RE = re.compile(r"^bytes=(\d*)-(\d*)$")


class RangeRequestHandler(SimpleHTTPRequestHandler):
    """HTTP/1.1 static file handler with RFC 7233 byte-range support so HTML5 <video> scrubbing works cleanly."""
    protocol_version = "HTTP/1.1"

    def send_head(self):
        path = self.translate_path(self.path)
        if os.path.isdir(path) or not os.path.isfile(path):
            return super().send_head()

        ctype = self.guess_type(path)
        try:
            f = open(path, "rb")
        except OSError:
            self.send_error(HTTPStatus.NOT_FOUND, "File not found")
            return None

        try:
            fs = os.fstat(f.fileno())
            size = fs.st_size
            range_hdr = self.headers.get("Range")
            self._byte_range = None

            if range_hdr:
                m = _RANGE_RE.match(range_hdr.strip())
                if not m or (m.group(1) == "" and m.group(2) == ""):
                    f.close()
                    self.send_response(HTTPStatus.REQUESTED_RANGE_NOT_SATISFIABLE)
                    self.send_header("Content-Range", f"bytes */{size}")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return None
                if m.group(1) == "":
                    suffix = int(m.group(2))
                    start = max(0, size - suffix)
                    end = size - 1
                else:
                    start = int(m.group(1))
                    end = int(m.group(2)) if m.group(2) else size - 1
                if size == 0 or start >= size or start > end:
                    f.close()
                    self.send_response(HTTPStatus.REQUESTED_RANGE_NOT_SATISFIABLE)
                    self.send_header("Content-Range", f"bytes */{size}")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return None
                end = min(end, size - 1)
                length = end - start + 1
                f.seek(start)
                self._byte_range = (start, length)
                self.send_response(HTTPStatus.PARTIAL_CONTENT)
                self.send_header("Content-type", ctype)
                self.send_header("Accept-Ranges", "bytes")
                self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
                self.send_header("Content-Length", str(length))
                self.send_header("Last-Modified", self.date_time_string(fs.st_mtime))
                self.end_headers()
                return f

            self.send_response(HTTPStatus.OK)
            self.send_header("Content-type", ctype)
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("Content-Length", str(size))
            self.send_header("Last-Modified", self.date_time_string(fs.st_mtime))
            self.end_headers()
            return f
        except Exception:
            f.close()
            raise

    def copyfile(self, source, outputfile):
        byte_range = getattr(self, "_byte_range", None)
        try:
            if byte_range is None:
                shutil.copyfileobj(source, outputfile)
                return
            remaining = byte_range[1]
            while remaining > 0:
                chunk = source.read(min(65536, remaining))
                if not chunk:
                    break
                outputfile.write(chunk)
                remaining -= len(chunk)
        except (BrokenPipeError, ConnectionResetError):
            pass


def make_gallery_server(directory: Path, host: str = "127.0.0.1", port: int = 4322) -> ThreadingHTTPServer:
    root = str(directory.resolve())

    class _BoundHandler(RangeRequestHandler):
        def __init__(self, *args, **kwargs):
            super().__init__(*args, directory=root, **kwargs)

    return ThreadingHTTPServer((host, port), _BoundHandler)



def cmd_serve(args) -> int:
    directory = args.directory.resolve()
    server = make_gallery_server(directory, host=args.bind, port=args.port)
    actual_port = server.server_address[1]
    print(f"Serving {directory} at http://{args.bind}:{actual_port}/ (HTTP/1.1 with Range support)", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0

