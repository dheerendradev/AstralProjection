# Starts the local upstream fixtures for the Seatbelt spike: a TLS server, a plain TCP listener and a UDP listener on loopback.
# The Swift driver reads one JSON line of ports from stdout and stops the fixtures by closing stdin.
import json
import socket
import ssl
import subprocess
import sys
import threading
from pathlib import Path


def make_certificate(directory: Path) -> tuple[Path, Path]:
    cert, key = directory / "fixture.pem", directory / "fixture.key"
    subprocess.run(
        [
            "openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes",
            "-keyout", str(key), "-out", str(cert), "-days", "1", "-subj", "/CN=127.0.0.1",
            "-addext", "subjectAltName=IP:127.0.0.1",
        ],
        check=True,
        capture_output=True,
    )
    return cert, key


def serve_tls(listener: socket.socket, context: ssl.SSLContext) -> None:
    while True:
        try:
            raw, _ = listener.accept()
            with context.wrap_socket(raw, server_side=True) as tls:
                tls.recv(4096)
                tls.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 10\r\nConnection: close\r\n\r\nfixture-ok")
        except OSError:
            continue


def serve_tcp(listener: socket.socket) -> None:
    while True:
        try:
            conn, _ = listener.accept()
            conn.close()
        except OSError:
            return


def serve_udp(sock: socket.socket) -> None:
    while True:
        try:
            data, peer = sock.recvfrom(512)
            sock.sendto(data[:2] + b"\x81\x80" + data[4:], peer)
        except OSError:
            return


def bound(kind: int) -> socket.socket:
    sock = socket.socket(socket.AF_INET, kind)
    sock.bind(("127.0.0.1", 0))
    if kind == socket.SOCK_STREAM:
        sock.listen(8)
    return sock


def main() -> None:
    directory = Path(sys.argv[1])
    cert, key = make_certificate(directory)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(cert, key)
    tls, tcp, udp = bound(socket.SOCK_STREAM), bound(socket.SOCK_STREAM), bound(socket.SOCK_DGRAM)
    threading.Thread(target=serve_tls, args=(tls, context), daemon=True).start()
    threading.Thread(target=serve_tcp, args=(tcp,), daemon=True).start()
    threading.Thread(target=serve_udp, args=(udp,), daemon=True).start()
    ports = {"tls": tls.getsockname()[1], "tcp": tcp.getsockname()[1], "udp": udp.getsockname()[1], "cert": str(cert)}
    print(json.dumps(ports), flush=True)
    sys.stdin.read()


main()
