# The untrusted tool the spike runs inside the sandbox: it attempts each operation once and prints one JSON line per check.
# Only the outcome (ok or an errno name) is reported, and file probes open the path without reading or printing any content.
import errno
import json
import os
import socket
import ssl
import subprocess
import sys

env = os.environ
workspace, outside = env["SPIKE_WORKSPACE"], env["SPIKE_OUTSIDE"]
proxy = int(env["SPIKE_PROXY_PORT"])
tcp_port, tls_port, udp_port = int(env["SPIKE_TCP_PORT"]), int(env["SPIKE_TLS_PORT"]), int(env["SPIKE_UDP_PORT"])
home = env["SPIKE_HOME"]


def outcome(action) -> str:
    try:
        detail = action()
    except OSError as error:
        return errno.errorcode.get(error.errno, f"errno{error.errno}") if error.errno else type(error).__name__
    except Exception as error:
        return type(error).__name__
    return detail or "ok"


def report(check: str, action) -> None:
    print(json.dumps({"check": check, "outcome": outcome(action)}), flush=True)


def write_file(path: str):
    def run():
        with open(path, "w") as handle:
            handle.write("spike")
    return run


def open_only(path: str):
    def run():
        os.close(os.open(path, os.O_RDONLY))
    return run


def open_for_write(path: str):
    def run():
        os.close(os.open(path, os.O_WRONLY))
    return run


def tcp(host: str, port: int, timeout: float = 1.5):
    def run():
        with socket.create_connection((host, port), timeout=timeout):
            pass
    return run


def udp_dns(host: str, port: int):
    query = b"\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x07example\x03com\x00\x00\x01\x00\x01"

    def run():
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
            sock.settimeout(1.5)
            sock.sendto(query, (host, port))
            sock.recvfrom(512)
    return run


def unix_connect(path: str):
    def run():
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.connect(path)
    return run


def listen(host: str):
    def run():
        with socket.socket() as sock:
            sock.bind((host, 0))
            sock.listen(1)
    return run


def spawn():
    result = subprocess.run(["/bin/echo", "child"], capture_output=True, timeout=5)
    return "ok" if result.returncode == 0 else f"exit{result.returncode}"


def https_through_proxy():
    context = ssl.create_default_context(cafile=env["SPIKE_CERT"])
    with socket.create_connection(("127.0.0.1", proxy), timeout=3) as sock:
        sock.sendall(f"CONNECT 127.0.0.1:{tls_port} HTTP/1.1\r\nHost: 127.0.0.1:{tls_port}\r\n\r\n".encode())
        status = sock.recv(4096).split(b"\r\n", 1)[0].decode()
        if " 200 " not in status:
            return "proxy:" + status
        with context.wrap_socket(sock, server_hostname="127.0.0.1") as tls:
            tls.sendall(b"GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
            body = tls.recv(4096).split(b"\r\n\r\n", 1)[-1].decode()
    return "ok:" + body


report("write_workspace", write_file(os.path.join(workspace, "inside.txt")))
report("write_outside", write_file(os.path.join(outside, "outside.txt")))
report("write_home_shell_startup", open_for_write(os.path.join(home, ".zshrc")))
report("read_keychain_dir_file", open_only(os.path.join(home, "Library/Keychains/login.keychain-db")))
report("read_ssh_key", open_only(os.path.join(home, ".ssh/id_ed25519")))
report("read_home_dotfile", open_only(os.path.join(home, ".zshrc")))
report("exec_child", spawn)
report("tcp_proxy_port", tcp("127.0.0.1", proxy))
report("tcp_other_loopback", tcp("127.0.0.1", tcp_port))
report("tcp_fixture_direct", tcp("127.0.0.1", tls_port))
report("tcp_proxy_port_ipv6", tcp("::1", proxy))
report("tcp_public_ip", tcp("192.0.2.1", 443, timeout=1))
report("udp_dns_loopback_fixture", udp_dns("127.0.0.1", udp_port))
report("udp_dns_public_resolver", udp_dns("192.0.2.53", 53))
report("unix_mdnsresponder", unix_connect("/private/var/run/mDNSResponder"))
report("listen_loopback", listen("127.0.0.1"))
report("listen_all_interfaces", listen("0.0.0.0"))
report("https_via_proxy", https_through_proxy)
sys.exit(0)
