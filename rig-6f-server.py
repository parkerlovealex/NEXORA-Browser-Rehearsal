#!/usr/bin/env python3
"""Stage 6F.2 controllable update server (rehearsal only, loopback).

Serves a Tauri updater manifest + package on 127.0.0.1 so the
installed rehearsal build (endpoint overlaid to this server,
rehearsal signing key) can be driven through interrupted / mutated /
oversized download scenarios that the genuine GitHub endpoint cannot
induce on demand. The package bytes are the genuine rehearsal R2
setup exe; mutations are applied per-request according to the mode
in the control file, which the rig rewrites between scenarios.

Modes (control JSON: {"mode": ..., "manifest_delay_s": n,
"drip_chunk": bytes, "drip_delay_s": s}):
  none               manifest version 2.3.0 (no update offered)
  good               genuine R2 package, correct Content-Length
  badsig             genuine package, corrupted signature in manifest
  mutate             one package byte flipped, genuine signature
  truncated-package  half the package, Content-Length = half (a
                     complete HTTP response carrying a short package)
  truncated-transfer Content-Length = full, half sent, socket reset
                     (incorrect/unsatisfied Content-Length)
  cl-low             Content-Length = 1 MiB, full body written
                     (declared length lies low)
  drip               genuine package, slow chunks (rig kills the
                     server, or closes the app, mid-transfer)
  oversized          manifest version 2.3.2, Content-Length 600 MiB,
                     zero bytes dripped until the client aborts
  good232            genuine signed 2.3.2 package (R3 rehearsal
                     build) + its genuine signature: the valid
                     replacement for the C3 supersede scenario

Every request is appended to the log file as one JSON object with
timestamps, mode, bytes sent and the peak concurrent manifest
request count, so concurrency claims rest on server-side evidence.
"""
import argparse
import json
import socket
import struct
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ARGS = None
LOCK = threading.Lock()
STATE = {"manifest_inflight": 0, "manifest_peak": 0, "package_requests": 0,
         "manifest_requests": 0, "package_bytes_sent": 0}


def log(event):
    event = {"ts": round(time.time(), 3), **event}
    with LOCK:
        with open(ARGS.log, "a", encoding="utf-8") as fh:
            fh.write(json.dumps(event) + "\n")
    print(json.dumps(event), flush=True)


def control():
    try:
        return json.loads(Path(ARGS.control).read_text(encoding="utf-8"))
    except Exception:
        return {"mode": "none"}


def manifest(mode, signature):
    version = {"none": "2.3.0", "oversized": "2.3.2",
               "good232": "2.3.2"}.get(mode, "2.3.1")
    sig = ARGS.signature232 if mode == "good232" else signature
    if mode == "badsig":
        # Corrupt the signature while keeping it valid base64 text:
        # flip one character well inside the payload.
        i = len(sig) // 2
        sig = sig[:i] + ("A" if sig[i] != "A" else "B") + sig[i + 1:]
    entry = {"signature": sig,
             "url": f"http://127.0.0.1:{ARGS.port}/package.exe"}
    return json.dumps({
        "version": version,
        "notes": "Stage 6F.2 rehearsal (local server)",
        "pub_date": "2026-12-18T00:00:00Z",
        "platforms": {"windows-x86_64-nsis": entry,
                      "windows-x86_64": entry},
    }).encode()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):  # keep stdout for our JSON log only
        pass

    def do_GET(self):
        ctl = control()
        mode = ctl.get("mode", "none")
        if self.path.startswith("/latest.json"):
            self.serve_manifest(ctl, mode)
        elif self.path.startswith("/package.exe"):
            self.serve_package(ctl, mode)
        elif self.path.startswith("/health"):
            body = json.dumps({**STATE, "mode": mode}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close")
            self.close_connection = True
            self.end_headers()
            self.wfile.write(body)
        else:
            self.send_response(404)
            self.send_header("Content-Length", "0")
            self.end_headers()

    def serve_manifest(self, ctl, mode):
        with LOCK:
            STATE["manifest_inflight"] += 1
            STATE["manifest_requests"] += 1
            STATE["manifest_peak"] = max(STATE["manifest_peak"],
                                         STATE["manifest_inflight"])
            inflight = STATE["manifest_inflight"]
        log({"event": "manifest-start", "mode": mode, "inflight": inflight})
        try:
            delay = float(ctl.get("manifest_delay_s", 0))
            if delay > 0:
                time.sleep(delay)
            body = manifest(mode, ARGS.signature)
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close")
            self.close_connection = True
            self.end_headers()
            self.wfile.write(body)
            log({"event": "manifest-done", "mode": mode, "bytes": len(body)})
        except (BrokenPipeError, ConnectionResetError) as exc:
            log({"event": "manifest-client-gone", "mode": mode,
                 "error": type(exc).__name__})
        finally:
            with LOCK:
                STATE["manifest_inflight"] -= 1

    def serve_package(self, ctl, mode):
        data = ARGS.package232_bytes if mode == "good232" else ARGS.package_bytes
        with LOCK:
            STATE["package_requests"] += 1
            req = STATE["package_requests"]
        log({"event": "package-start", "mode": mode, "request": req,
             "package_size": len(data)})
        sent = 0
        try:
            if mode == "oversized":
                total = 600 * 1024 * 1024
                self.send_response(200)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Content-Length", str(total))
                self.send_header("Connection", "close")
                self.close_connection = True
                self.end_headers()
                chunk = b"\0" * 262144
                while sent < total:
                    self.wfile.write(chunk)
                    self.wfile.flush()
                    sent += len(chunk)
                    with LOCK:
                        STATE["package_bytes_sent"] += len(chunk)
                    time.sleep(0.1)
            elif mode == "truncated-transfer":
                half = len(data) // 2
                self.send_response(200)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Content-Length", str(len(data)))
                self.send_header("Connection", "close")
                self.close_connection = True
                self.end_headers()
                self.wfile.write(data[:half])
                self.wfile.flush()
                sent = half
                # Abrupt reset: SO_LINGER with timeout 0 makes close()
                # send RST instead of FIN, like a severed connection.
                self.connection.setsockopt(
                    socket.SOL_SOCKET, socket.SO_LINGER,
                    struct.pack("ii", 1, 0))
                # shutdown (not close): rfile/wfile hold references to
                # the socket object, so close() alone would not put
                # the RST on the wire until the handler finishes.
                self.connection.shutdown(socket.SHUT_RDWR)
                log({"event": "package-reset", "mode": mode, "bytes": sent})
                return
            elif mode == "truncated-package":
                half = len(data) // 2
                self.send_response(200)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Content-Length", str(half))
                self.send_header("Connection", "close")
                self.close_connection = True
                self.end_headers()
                self.wfile.write(data[:half])
                sent = half
            elif mode == "cl-low":
                self.send_response(200)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Content-Length", str(1024 * 1024))
                self.send_header("Connection", "close")
                self.close_connection = True
                self.end_headers()
                try:
                    self.wfile.write(data)
                    sent = len(data)
                except (BrokenPipeError, ConnectionResetError):
                    sent = 1024 * 1024
            elif mode == "drip":
                chunk_size = int(ctl.get("drip_chunk", 262144))
                delay = float(ctl.get("drip_delay_s", 0.25))
                self.send_response(200)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Content-Length", str(len(data)))
                self.send_header("Connection", "close")
                self.close_connection = True
                self.end_headers()
                for off in range(0, len(data), chunk_size):
                    part = data[off:off + chunk_size]
                    self.wfile.write(part)
                    self.wfile.flush()
                    sent += len(part)
                    with LOCK:
                        STATE["package_bytes_sent"] += len(part)
                    time.sleep(delay)
            else:  # good, badsig, mutate, none
                body = data
                if mode == "mutate":
                    mutated = bytearray(data)
                    mutated[1024 * 1024] ^= 0xFF
                    body = bytes(mutated)
                self.send_response(200)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Connection", "close")
                self.close_connection = True
                self.end_headers()
                self.wfile.write(body)
                sent = len(body)
            log({"event": "package-done", "mode": mode, "bytes": sent})
        except (BrokenPipeError, ConnectionResetError) as exc:
            log({"event": "package-client-gone", "mode": mode,
                 "bytes": sent, "error": type(exc).__name__})


def main():
    global ARGS
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=8799)
    ap.add_argument("--package", required=True)
    ap.add_argument("--latest-json", required=True,
                    help="genuine R2 latest.json (signature source)")
    ap.add_argument("--package232", required=True,
                    help="genuine signed 2.3.2 (R3) setup exe")
    ap.add_argument("--sig232", required=True,
                    help="R3 updater signature file (.sig)")
    ap.add_argument("--control", required=True)
    ap.add_argument("--log", required=True)
    ARGS = ap.parse_args()
    ARGS.package_bytes = Path(ARGS.package).read_bytes()
    doc = json.loads(Path(ARGS.latest_json).read_text(encoding="utf-8"))
    ARGS.signature = doc["platforms"]["windows-x86_64-nsis"]["signature"]
    ARGS.package232_bytes = Path(ARGS.package232).read_bytes()
    ARGS.signature232 = Path(ARGS.sig232).read_text(encoding="utf-8").strip()
    Path(ARGS.log).touch(exist_ok=True)  # append across rig restarts
    server = ThreadingHTTPServer(("127.0.0.1", ARGS.port), Handler)
    server.daemon_threads = True
    log({"event": "server-start", "port": ARGS.port,
         "package_size": len(ARGS.package_bytes)})
    server.serve_forever()


if __name__ == "__main__":
    main()
