#!/usr/bin/env python3
"""
PhoneSpeaker server - Windows 11

Captures whatever your PC is playing (WASAPI loopback) and streams it as raw
PCM to your phone two ways at once:

  1. UDP on port 43117  -> the native PhoneSpeaker iOS app (lowest latency)
  2. WebSocket on 8080  -> any browser on your LAN (no sideloading required)

Run:  python server.py
Then: open http://<this-pc-ip>:8080 on your iPhone, or connect the app.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
import socket
import struct
import sys
import threading
import time
from pathlib import Path

try:
    import numpy as np
except ImportError:
    sys.exit("numpy is missing.  Run:  pip install -r requirements.txt")

try:
    import pyaudiowpatch as pyaudio
except ImportError:
    sys.exit(
        "PyAudioWPatch is missing.  Run:  pip install -r requirements.txt\n"
        "(PyAudioWPatch is the Windows-only PyAudio fork that can record "
        "loopback audio.)"
    )

# ---------------------------------------------------------------- constants

MAGIC_AUDIO = b"PSPA"
MAGIC_CTRL = b"PSPC"
AUDIO_HEADER = struct.Struct("<4sBBBBII")  # magic, ver, fmt, ch, rsvd, rate, seq
PROTOCOL_VERSION = 1
FMT_S16LE = 0

CTRL_PORT = 43117
HTTP_PORT = 8080

PACKET_FRAMES = 240        # 5 ms at 48 kHz -> 960 byte payload, no IP fragmentation
READ_FRAMES = 480          # 10 ms capture chunk
CLIENT_TIMEOUT = 8.0       # drop a UDP client that stops sending keepalives

WEB_DIR = Path(__file__).resolve().parent / "web"


def log(*parts: object) -> None:
    print(time.strftime("[%H:%M:%S]"), *parts, flush=True)


def local_ip() -> str:
    """Best-guess LAN address of this machine."""
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("8.8.8.8", 80))
        return s.getsockname()[0]
    except OSError:
        return "127.0.0.1"
    finally:
        s.close()


# ------------------------------------------------------------ audio capture

class LoopbackCapture:
    """Reads the PC's output mix via WASAPI loopback as interleaved int16."""

    def __init__(self, device_index: int | None = None):
        self.pa = pyaudio.PyAudio()
        self.device = self._pick_device(device_index)
        self.device_channels = int(self.device["maxInputChannels"])
        self.rate = int(self.device["defaultSampleRate"])
        self.channels = min(self.device_channels, 2)
        self._native_float = False
        self.frames_captured = 0
        self.started = time.time()
        self.stream = self._open()

    def _pick_device(self, index: int | None) -> dict:
        if index is not None:
            return self.pa.get_device_info_by_index(index)

        try:
            wasapi = self.pa.get_host_api_info_by_type(pyaudio.paWASAPI)
        except OSError:
            raise SystemExit("WASAPI is unavailable. This server only runs on Windows.")

        default_out = self.pa.get_device_info_by_index(wasapi["defaultOutputDevice"])
        if default_out.get("isLoopbackDevice"):
            return default_out

        for loopback in self.pa.get_loopback_device_info_generator():
            if default_out["name"] in loopback["name"]:
                return loopback

        raise SystemExit(
            "Could not find a loopback device for your default speakers.\n"
            "Run with --list-devices and pass --device <index> manually."
        )

    def _open(self):
        common = dict(
            channels=self.device_channels,
            rate=self.rate,
            input=True,
            frames_per_buffer=READ_FRAMES,
            input_device_index=int(self.device["index"]),
        )
        try:
            return self.pa.open(format=pyaudio.paInt16, **common)
        except OSError:
            # Some drivers only hand out their native float32 mix format.
            self._native_float = True
            return self.pa.open(format=pyaudio.paFloat32, **common)

    @property
    def measured_rate(self) -> float:
        elapsed = time.time() - self.started
        return self.frames_captured / elapsed if elapsed > 0.5 else 0.0

    @property
    def backlog(self) -> int:
        try:
            return int(self.stream.get_read_available())
        except Exception:
            return -1

    def read(self) -> bytes:
        """One chunk of interleaved little-endian int16, at most 2 channels."""
        raw = self.stream.read(READ_FRAMES, exception_on_overflow=False)
        self.frames_captured += READ_FRAMES

        if self._native_float:
            samples = np.frombuffer(raw, dtype=np.float32)
            samples = np.clip(samples, -1.0, 1.0)
            samples = (samples * 32767.0).astype(np.int16)
        else:
            samples = np.frombuffer(raw, dtype=np.int16)

        if self.device_channels > 2:
            samples = samples.reshape(-1, self.device_channels)[:, :2]
            samples = np.ascontiguousarray(samples)

        return samples.tobytes()

    def close(self) -> None:
        try:
            self.stream.stop_stream()
            self.stream.close()
        finally:
            self.pa.terminate()


def record(capture: "LoopbackCapture", seconds: float) -> None:
    """Save what we capture straight to a WAV, bypassing the network entirely."""
    import wave

    target = Path(__file__).resolve().parent / "capture.wav"
    frames_needed = int(capture.rate * seconds)
    chunks = []

    print()
    log(f"Recording {seconds:.0f}s from: {capture.device['name']}")
    log("Play something now...")

    captured = 0
    while captured < frames_needed:
        chunks.append(capture.read())
        captured += READ_FRAMES

    with wave.open(str(target), "wb") as out:
        out.setnchannels(capture.channels)
        out.setsampwidth(2)
        out.setframerate(capture.rate)
        out.writeframes(b"".join(chunks))

    measured = capture.measured_rate
    drift = (measured / capture.rate - 1) * 100
    print()
    log(f"Wrote {target}")
    log(f"Captured {measured:,.0f} frames/s against a nominal {capture.rate:,} "
        f"({drift:+.2f}%)")
    if abs(drift) > 0.5:
        log("That gap is large enough to drain the phone's buffer on its own.")
    print()
    print("  Play capture.wav on the PC. If it pops, the problem is in capture,")
    print("  not the network or the phone.")
    print()


def list_devices() -> None:
    pa = pyaudio.PyAudio()
    print("\nLoopback devices (these record what your PC is playing):\n")
    for info in pa.get_loopback_device_info_generator():
        print(f"  [{info['index']:>3}] {info['name']}  "
              f"{int(info['defaultSampleRate'])} Hz, {info['maxInputChannels']} ch")
    pa.terminate()
    print()


# ------------------------------------------------------------- UDP fan-out

class UDPStreamer:
    """Handles discovery, subscriptions and audio delivery for the iOS app."""

    def __init__(self, rate: int, channels: int):
        self.rate = rate
        self.channels = channels
        self.seq = 0
        self.clients: dict[tuple[str, int], float] = {}
        self.lock = threading.Lock()

        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        self.sock.bind(("", CTRL_PORT))

        threading.Thread(target=self._control_loop, daemon=True).start()
        threading.Thread(target=self._reap_loop, daemon=True).start()

    def _info_blob(self) -> bytes:
        return json.dumps({
            "name": socket.gethostname(),
            "version": PROTOCOL_VERSION,
            "format": "s16le",
            "rate": self.rate,
            "channels": self.channels,
        }).encode()

    def _control_loop(self) -> None:
        while True:
            try:
                data, addr = self.sock.recvfrom(2048)
            except OSError:
                return
            if len(data) < 8 or data[:4] != MAGIC_CTRL:
                continue

            kind = data[4:8]
            if kind == b"DISC":
                self.sock.sendto(MAGIC_CTRL + b"INFO" + self._info_blob(), addr)
            elif kind == b"SUBS":
                with self.lock:
                    is_new = addr not in self.clients
                    self.clients[addr] = time.time()
                if is_new:
                    log(f"Phone connected: {addr[0]}")
                self.sock.sendto(MAGIC_CTRL + b"ACKS" + self._info_blob(), addr)
            elif kind == b"BYE ":
                with self.lock:
                    existed = self.clients.pop(addr, None) is not None
                if existed:
                    log(f"Phone disconnected: {addr[0]}")

    def _reap_loop(self) -> None:
        while True:
            time.sleep(2.0)
            cutoff = time.time() - CLIENT_TIMEOUT
            with self.lock:
                stale = [a for a, seen in self.clients.items() if seen < cutoff]
                for addr in stale:
                    del self.clients[addr]
            for addr in stale:
                log(f"Phone timed out: {addr[0]}")

    @property
    def client_count(self) -> int:
        with self.lock:
            return len(self.clients)

    def send(self, pcm: bytes) -> None:
        with self.lock:
            targets = list(self.clients)
        if not targets:
            return

        frame_bytes = 2 * self.channels
        step = PACKET_FRAMES * frame_bytes
        for offset in range(0, len(pcm), step):
            chunk = pcm[offset:offset + step]
            header = AUDIO_HEADER.pack(
                MAGIC_AUDIO, PROTOCOL_VERSION, FMT_S16LE,
                self.channels, 0, self.rate, self.seq,
            )
            self.seq = (self.seq + 1) & 0xFFFFFFFF
            packet = header + chunk
            for addr in targets:
                try:
                    self.sock.sendto(packet, addr)
                except OSError:
                    pass


# ------------------------------------------------- minimal HTTP + WebSocket

WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


def ws_encode(payload: bytes, opcode: int = 0x2) -> bytes:
    header = bytearray([0x80 | opcode])
    n = len(payload)
    if n < 126:
        header.append(n)
    elif n < 65536:
        header.append(126)
        header += struct.pack(">H", n)
    else:
        header.append(127)
        header += struct.pack(">Q", n)
    return bytes(header) + payload


class WebClient:
    """One browser listener. Audio is queued and written by its own thread."""

    def __init__(self, conn: socket.socket, addr, rate: int, channels: int):
        self.conn = conn
        self.addr = addr
        self.alive = True
        self.pending: list[bytes] = []
        self.cond = threading.Condition()
        self.max_pending = 200  # ~2 s of audio before we start dropping

        conn.sendall(ws_encode(
            json.dumps({"rate": rate, "channels": channels}).encode(), opcode=0x1
        ))
        threading.Thread(target=self._write_loop, daemon=True).start()
        threading.Thread(target=self._read_loop, daemon=True).start()

    def push(self, pcm: bytes) -> None:
        with self.cond:
            if not self.alive:
                return
            if len(self.pending) >= self.max_pending:
                self.pending.clear()  # listener fell behind; resync rather than lag
            self.pending.append(pcm)
            self.cond.notify()

    def _write_loop(self) -> None:
        while True:
            with self.cond:
                while self.alive and not self.pending:
                    self.cond.wait()
                if not self.alive:
                    break
                batch, self.pending = self.pending, []
            try:
                self.conn.sendall(b"".join(ws_encode(p) for p in batch))
            except OSError:
                self.close()
                break

    def _read_loop(self) -> None:
        # We never expect data from the browser; this exists to notice hangups.
        try:
            while self.alive:
                if not self.conn.recv(1024):
                    break
        except OSError:
            pass
        self.close()

    def close(self) -> None:
        with self.cond:
            if not self.alive:
                return
            self.alive = False
            self.cond.notify_all()
        try:
            self.conn.close()
        except OSError:
            pass


class WebServer:
    def __init__(self, rate: int, channels: int, port: int = HTTP_PORT):
        self.rate = rate
        self.channels = channels
        self.clients: set[WebClient] = set()
        self.lock = threading.Lock()

        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("", port))
        self.sock.listen(16)
        threading.Thread(target=self._accept_loop, daemon=True).start()

    @property
    def client_count(self) -> int:
        with self.lock:
            self.clients = {c for c in self.clients if c.alive}
            return len(self.clients)

    def send(self, pcm: bytes) -> None:
        with self.lock:
            targets = list(self.clients)
        for client in targets:
            client.push(pcm)

    def _accept_loop(self) -> None:
        while True:
            try:
                conn, addr = self.sock.accept()
            except OSError:
                return
            threading.Thread(target=self._handle, args=(conn, addr), daemon=True).start()

    def _handle(self, conn: socket.socket, addr) -> None:
        try:
            conn.settimeout(10)
            raw = b""
            while b"\r\n\r\n" not in raw:
                part = conn.recv(4096)
                if not part:
                    conn.close()
                    return
                raw += part
                if len(raw) > 65536:
                    conn.close()
                    return
            conn.settimeout(None)

            head = raw.split(b"\r\n\r\n", 1)[0].decode("latin-1")
            lines = head.split("\r\n")
            method, path, _ = (lines[0].split(" ") + ["", "", ""])[:3]
            headers = {}
            for line in lines[1:]:
                if ":" in line:
                    k, v = line.split(":", 1)
                    headers[k.strip().lower()] = v.strip()

            if headers.get("upgrade", "").lower() == "websocket":
                self._upgrade(conn, addr, headers)
            else:
                self._serve_file(conn, method, path)
        except OSError:
            try:
                conn.close()
            except OSError:
                pass

    def _upgrade(self, conn: socket.socket, addr, headers: dict) -> None:
        key = headers.get("sec-websocket-key", "")
        accept = base64.b64encode(
            hashlib.sha1((key + WS_GUID).encode()).digest()
        ).decode()
        conn.sendall(
            b"HTTP/1.1 101 Switching Protocols\r\n"
            b"Upgrade: websocket\r\n"
            b"Connection: Upgrade\r\n"
            b"Sec-WebSocket-Accept: " + accept.encode() + b"\r\n\r\n"
        )
        client = WebClient(conn, addr, self.rate, self.channels)
        with self.lock:
            self.clients = {c for c in self.clients if c.alive}
            self.clients.add(client)
        log(f"Browser connected: {addr[0]}")

    def _serve_file(self, conn: socket.socket, method: str, path: str) -> None:
        name = "index.html" if path in ("/", "") else os.path.basename(path)
        target = WEB_DIR / name
        types = {".html": "text/html", ".js": "text/javascript", ".css": "text/css"}

        if method not in ("GET", "HEAD") or not target.is_file():
            body = b"Not found"
            conn.sendall(
                b"HTTP/1.1 404 Not Found\r\nContent-Length: "
                + str(len(body)).encode() + b"\r\nConnection: close\r\n\r\n" + body
            )
        else:
            body = target.read_bytes()
            ctype = types.get(target.suffix, "application/octet-stream")
            conn.sendall(
                b"HTTP/1.1 200 OK\r\nContent-Type: " + ctype.encode()
                + b"; charset=utf-8\r\nContent-Length: " + str(len(body)).encode()
                + b"\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
                + (b"" if method == "HEAD" else body)
            )
        conn.close()


# ------------------------------------------------------------------- main

def main() -> None:
    parser = argparse.ArgumentParser(description="Stream your PC's audio to your phone.")
    parser.add_argument("--list-devices", action="store_true",
                        help="show loopback devices and exit")
    parser.add_argument("--device", type=int, default=None,
                        help="capture from a specific device index")
    parser.add_argument("--http-port", type=int, default=HTTP_PORT,
                        help=f"port for the browser player (default {HTTP_PORT})")
    parser.add_argument("--record", type=float, metavar="SECONDS",
                        help="save capture.wav instead of streaming, to test the "
                             "capture path on its own")
    args = parser.parse_args()

    if args.list_devices:
        list_devices()
        return

    capture = LoopbackCapture(args.device)

    if args.record:
        try:
            record(capture, args.record)
        finally:
            capture.close()
        return

    udp = UDPStreamer(capture.rate, capture.channels)
    web = WebServer(capture.rate, capture.channels, args.http_port)

    ip = local_ip()
    print()
    log(f"Capturing: {capture.device['name']}")
    log(f"Format:    {capture.rate} Hz, {capture.channels} ch, 16-bit")
    print()
    print(f"  Browser player   http://{ip}:{args.http_port}")
    print(f"  iOS app          connect to {ip}  (port {CTRL_PORT})")
    print()
    print("  Press Ctrl+C to stop.")
    print()

    last_report = 0.0
    last_health = time.time()
    last_counts = (-1, -1)
    try:
        while True:
            pcm = capture.read()
            udp.send(pcm)
            web.send(pcm)

            now = time.time()
            if now - last_report > 1.0:
                last_report = now
                counts = (udp.client_count, web.client_count)
                if counts != last_counts:
                    last_counts = counts
                    log(f"Listening: {counts[0]} app, {counts[1]} browser")

            if now - last_health > 5.0:
                last_health = now
                measured = capture.measured_rate
                if measured:
                    drift = (measured / capture.rate - 1) * 100
                    flag = "  <-- starving the phone" if drift < -0.5 else ""
                    log(f"Capture {measured:,.0f} f/s vs {capture.rate:,} nominal "
                        f"({drift:+.2f}%), backlog {capture.backlog}{flag}")
    except KeyboardInterrupt:
        print()
        log("Stopped.")
    finally:
        capture.close()


if __name__ == "__main__":
    main()
