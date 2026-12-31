#!/usr/bin/env python3
"""Stands in for an Android phone with wireless ADB, to test the app without one.

It speaks the ADB protocol, pretends to run scrcpy-server and the direct link
helper, and streams test.h264 with a tone. Every touch it receives is reported
back as clipboard text, so that a test can check it.

  fake_phone.py [port] [--ask] [--no-direct] [--sdk N]

--ask acts like a phone that has not allowed this controller before. It checks
the controller's key, then allows it.
"""
import argparse, base64, math, os, re, secrets, socket, struct, threading, time

HERE = os.path.dirname(os.path.abspath(__file__))
SHA1_PREFIX = bytes.fromhex("3021300906052b0e03021a05000414")


def log(*words):
    print("%.3f" % time.monotonic(), *words, flush=True)


def exact(sock, count):
    data = b""
    while len(data) < count:
        part = sock.recv(count - len(data))
        if not part:
            raise EOFError
        data += part
    return data


def access_units(path):
    """The parameter sets, then a list of (picture, is_key_frame)."""
    units = [u for u in re.split(b"\x00\x00\x00\x01|\x00\x00\x01", open(path, "rb").read()) if u]
    config = b"".join(b"\0\0\0\1" + u for u in units if u[0] & 31 in (7, 8))
    return config, [(b"\0\0\0\1" + u, u[0] & 31 == 5) for u in units if u[0] & 31 in (1, 5)]


CONFIG, FRAMES = access_units(os.path.join(HERE, "test.h264"))
assert CONFIG and FRAMES[0][1], "test.h264 must start with parameter sets and a key frame"


class Scrcpy:
    """The part of scrcpy-server v5.2 that the app sees."""

    def __init__(self, args):
        self.sockets = [kind for kind in ("video", "audio", "control") if kind + "=true" in args]
        self.first = "send_dummy_byte=true" in args
        self.meta = "send_device_meta=true" in args

    def serve(self, channel):
        kind = self.sockets.pop(0)
        log("scrcpy socket:", kind)
        hello = b""
        if self.first:
            self.first = False
            hello = b"\0"
            if self.meta:
                hello += b"Fake phone".ljust(64, b"\0")
        getattr(self, kind)(channel, hello)

    def video(self, channel, hello):
        channel.sendall(hello + b"h264" + struct.pack(">III", 0x80000000, 720, 1560))
        channel.sendall(struct.pack(">QI", 1 << 62, len(CONFIG)) + CONFIG)
        start = time.monotonic()
        number = 0
        while True:
            data, key = FRAMES[number % len(FRAMES)]
            pts = number * 1_000_000 // 60
            channel.sendall(struct.pack(">QI", pts | (1 << 61 if key else 0), len(data)) + data)
            number += 1
            time.sleep(max(0, start + number / 60 - time.monotonic()))

    def audio(self, channel, hello):
        channel.sendall(hello + b"\0raw")
        start = time.monotonic()
        number = 0
        while True:
            pcm = b"".join(
                struct.pack("<hh", *[int(3000 * math.sin(2 * math.pi * 440 * (number * 960 + i) / 48000))] * 2)
                for i in range(960)
            )
            channel.sendall(struct.pack(">QI", number * 20_000, len(pcm)) + pcm)
            number += 1
            time.sleep(max(0, start + number / 50 - time.monotonic()))

    def control(self, channel, hello):
        def say(text):
            data = text.encode()
            channel.sendall(b"\0" + struct.pack(">I", len(data)) + data)

        while True:
            kind = exact(channel, 1)[0]
            if kind == 0:
                action, key = struct.unpack(">BI8x", exact(channel, 13))
                log("key", key, "up" if action else "down")
            elif kind == 1:
                log("text", exact(channel, struct.unpack(">I", exact(channel, 4))[0]).decode())
            elif kind == 2:
                action, pointer, x, y, w, h, pressure = struct.unpack(">BQIIHHH8x", exact(channel, 31))
                log("touch", action, pointer, x, y, w, h, pressure)
                say(f"touch {action} {pointer} {x} {y} {w} {h}")
            elif kind == 9:
                sequence, paste, length = struct.unpack(">Q?I", exact(channel, 13))
                log("clipboard", paste, exact(channel, length).decode())
                channel.sendall(b"\1" + struct.pack(">Q", sequence))
            elif kind == 10:
                log("display power", exact(channel, 1)[0])
            elif kind in (4,):
                exact(channel, 1)
            else:
                log("command", kind)


class Phone:
    def __init__(self, options):
        self.options = options
        self.servers = {}

    def direct(self, stream, path):
        listener = socket.create_server(("", 0))
        token = secrets.token_bytes(32)
        stream.sendall(f"DIRECT {listener.getsockname()[1]} {token.hex()}\n".encode())

        def serve(client):
            try:
                client.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                if exact(client, 32) != token:
                    return log("direct: WRONG TOKEN")
                name = exact(client, exact(client, 1)[0]).decode()
                if name == "":
                    return client.sendall(b"\1")
                server = self.servers.get(name)
                if not server or not server.sockets:
                    return client.sendall(b"\0")
                client.sendall(b"\1")
                server.serve(client)
            except (EOFError, OSError):
                pass
            finally:
                client.close()

        def accept():
            while True:
                try:
                    client = listener.accept()[0]
                except OSError:
                    return
                threading.Thread(target=serve, args=(client,), daemon=True).start()

        threading.Thread(target=accept, daemon=True).start()
        try:
            stream.wait_closed()
        finally:
            listener.close()

    def service(self, name, stream):
        """Runs one ADB service. Returning closes the stream."""
        if name == "sync:":
            return self.sync(stream)
        if name.startswith("localabstract:"):
            return self.servers[name.split(":", 1)[1]].serve(stream)
        command = name.split(":", 1)[1]
        log("shell:", command[:110])
        if "getprop ro.build.version.sdk" in command:
            stream.sendall(b"%d\n" % self.options.sdk)
        elif "list_encoders" in command:
            stream.sendall(b"    --video-codec=h264 --video-encoder=c2.qti.avc.encoder (hw)\n")
        elif "app_process / Direct" in command:
            if not self.options.no_direct:
                self.direct(stream, command)
        elif "com.genymobile.scrcpy.Server" in command:
            time.sleep(0.3)  # starting takes a moment on a real phone
            scid = re.search(r"scid=([0-9a-f]{8})", command)[1]
            self.servers["scrcpy_" + scid] = Scrcpy(command.replace("'", " ").split())
            try:
                stream.wait_closed()
            finally:
                self.servers.pop("scrcpy_" + scid, None)
                log("scrcpy stopped")

    def sync(self, stream):
        while True:
            try:
                kind, length = struct.unpack("<4sI", exact(stream, 8))
            except EOFError:
                return
            if kind == b"SEND":
                path, size = exact(stream, length).decode(), 0
            elif kind == b"DATA":
                size += len(exact(stream, length))
            elif kind == b"DONE":
                log("pushed", path, size, "bytes")
                stream.sendall(b"OKAY\0\0\0\0")
            else:
                return


class Stream:
    """One side of an ADB stream, with the methods of a socket."""

    def __init__(self, link, local, remote):
        self.link, self.local, self.remote = link, local, remote
        self.data = b""
        self.closed = False
        self.acked = False
        self.state = threading.Condition()

    def on(self, **change):
        with self.state:
            self.data += change.pop("data", b"")
            self.__dict__.update(change)
            self.state.notify_all()

    def recv(self, count):
        with self.state:
            self.state.wait_for(lambda: self.data or self.closed)
            part, self.data = self.data[:count], self.data[count:]
            return part

    def sendall(self, data):
        for start in range(0, len(data), self.link.max_payload):
            self.acked = False
            self.link.send(b"WRTE", self.local, self.remote, data[start:start + self.link.max_payload])
            with self.state:
                self.state.wait_for(lambda: self.acked or self.closed)
                if self.closed:
                    raise EOFError

    def wait_closed(self):
        with self.state:
            self.state.wait_for(lambda: self.closed)


class Link:
    """One ADB connection from a controller."""

    def __init__(self, phone, sock):
        self.phone, self.sock = phone, sock
        self.lock = threading.Lock()
        self.streams = {}
        self.max_payload = 4096

    def send(self, command, arg0, arg1, payload=b""):
        code = struct.unpack("<I", command)[0]
        head = struct.pack("<6I", code, arg0, arg1, len(payload), sum(payload), code ^ 0xFFFFFFFF)
        with self.lock:
            self.sock.sendall(head + payload)

    def read(self):
        command, arg0, arg1, length, _, magic = struct.unpack("<4s5I", exact(self.sock, 24))
        assert struct.unpack("<I", command)[0] ^ magic == 0xFFFFFFFF, "bad magic"
        return command, arg0, arg1, exact(self.sock, length)

    def authenticate(self):
        token = secrets.token_bytes(20)
        self.send(b"AUTH", 1, 0, token)
        command, kind, _, signature = self.read()
        assert (command, kind, len(signature)) == (b"AUTH", 2, 256), "expected a signature"
        if not self.phone.options.ask:
            return
        self.send(b"AUTH", 1, 0, secrets.token_bytes(20))
        command, kind, _, text = self.read()
        assert (command, kind, text[-1]) == (b"AUTH", 3, 0), "expected a public key"
        encoded, name = text[:-1].split(b" ", 1)
        key = base64.b64decode(encoded, validate=True)
        assert len(key) == 524, "wrong key size"
        words, inverse = struct.unpack("<II", key[:8])
        n = int.from_bytes(key[8:264], "little")
        square = int.from_bytes(key[264:520], "little")
        e = struct.unpack("<I", key[520:])[0]
        assert words == 64 and n.bit_length() == 2048 and e == 65537, "wrong key fields"
        assert (inverse * n + 1) % 2**32 == 0, "wrong n0inv"
        assert square == pow(2, 4096, n), "wrong rr"
        digest = SHA1_PREFIX + token
        padded = b"\0\1" + b"\xff" * (253 - len(digest)) + b"\0" + digest
        assert pow(int.from_bytes(signature, "big"), e, n) == int.from_bytes(padded, "big"), "wrong signature"
        log("KEY AND SIGNATURE CORRECT", name.decode())
        time.sleep(1)  # the user reads the question

    def run(self):
        try:
            command, _, max_payload, _ = self.read()
            assert command == b"CNXN"
            self.max_payload = min(max_payload, 256 * 1024)
            self.authenticate()
            self.send(b"CNXN", 0x01000001, 256 * 1024, b"device::ro.product.name=fake;ro.product.model=Fake phone;")
            log("controller connected")
            while True:
                self.handle(*self.read())
        except (EOFError, OSError):
            pass
        except AssertionError as error:
            log("FAILED:", error)
        finally:
            for stream in list(self.streams.values()):
                stream.on(closed=True)
            self.sock.close()
            log("controller gone")

    def handle(self, command, arg0, arg1, payload):
        if command == b"OPEN":
            name = payload.rstrip(b"\0").decode()
            stream = Stream(self, arg0 + 1000, arg0)
            known = name.split(":", 1)[-1] in self.phone.servers
            if name.startswith("localabstract:") and not known:
                return self.send(b"CLSE", 0, arg0)
            self.streams[stream.local] = stream
            self.send(b"OKAY", stream.local, arg0)
            threading.Thread(target=self.serve, args=(name, stream), daemon=True).start()
            return
        stream = self.streams.get(arg1)
        if not stream:
            return
        if command == b"WRTE":
            stream.on(data=payload)
            self.send(b"OKAY", stream.local, stream.remote)
        elif command == b"OKAY":
            stream.on(acked=True)
        elif command == b"CLSE":
            self.streams.pop(arg1, None)
            stream.on(closed=True)

    def serve(self, name, stream):
        try:
            self.phone.service(name, stream)
        except (EOFError, OSError):
            pass
        if self.streams.pop(stream.local, None):
            try:
                self.send(b"CLSE", stream.local, stream.remote)
            except OSError:
                pass


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("port", type=int, nargs="?", default=5555)
    parser.add_argument("--ask", action="store_true")
    parser.add_argument("--no-direct", action="store_true")
    parser.add_argument("--sdk", type=int, default=33)
    phone = Phone(parser.parse_args())
    listener = socket.create_server(("", phone.options.port))
    log("waiting on port", phone.options.port)
    while True:
        sock = listener.accept()[0]
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        threading.Thread(target=Link(phone, sock).run, daemon=True).start()


if __name__ == "__main__":
    main()
