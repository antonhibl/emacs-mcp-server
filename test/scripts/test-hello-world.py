#!/usr/bin/env python3
"""
Hello World Test for Emacs MCP Server

This script connects to the Emacs MCP Server via TCP (Windows/cross-platform)
or Unix domain sockets and sends a "Hello, world!" message to the *Messages* buffer.

Usage:
    python test-hello-world.py [--tcp [HOST:PORT]] [--host HOST] [--port PORT] [socket_path]
"""

import argparse
import glob
import json
import os
import socket
import stat
import sys
from typing import Optional, Tuple


def has_af_unix() -> bool:
    """Return True if Unix domain sockets are supported on this platform."""
    return hasattr(socket, "AF_UNIX")


def is_socket(path: str) -> bool:
    """Check if path is a valid socket file."""
    try:
        return os.path.exists(path) and stat.S_ISSOCK(os.stat(path).st_mode)
    except (OSError, AttributeError):
        return False


def discover_socket() -> str:
    """Fallback function to locate Unix socket files."""
    runtime_dir = os.getenv("XDG_RUNTIME_DIR", "/tmp")
    socket_dir = os.path.join(runtime_dir, "emacs-mcp-server")

    if os.path.isdir(socket_dir):
        search_pattern = os.path.join(socket_dir, "*.sock")
        sockets = glob.glob(search_pattern)

        if sockets:
            valid_sockets = [s for s in sockets if is_socket(s)]
            if valid_sockets:
                latest_socket = max(valid_sockets, key=os.path.getmtime)
                print(f"Found socket: {latest_socket}")
                return latest_socket

    print(f"No existing sockets found in {socket_dir}, using default")
    return os.path.join(socket_dir, "primary.sock")


def parse_host_port(value: str, default_host: str = "127.0.0.1", default_port: int = 9999) -> Tuple[str, int]:
    """Parse tcp://HOST:PORT, [HOST]:PORT, HOST:PORT, or HOST into (host, port)."""
    raw = value.strip()
    if raw.startswith("tcp://"):
        raw = raw[len("tcp://"):]
    if not raw:
        return default_host, default_port
    if raw.startswith("["):
        if "]:" in raw:
            host_part, port_part = raw[1:].rsplit("]:", 1)
            return host_part or default_host, int(port_part)
        if raw.endswith("]"):
            return raw[1:-1] or default_host, default_port
    if ":" in raw:
        host_part, port_part = raw.rsplit(":", 1)
        if port_part.isdigit():
            return host_part or default_host, int(port_part)
    return raw, default_port


def looks_like_host_port(value: str) -> bool:
    """Return True if value looks like tcp://HOST:PORT or HOST:PORT (not a Windows drive path)."""
    if not value:
        return False
    if value.startswith("tcp://"):
        return True
    if value.startswith("[") and "]:" in value:
        _, port_part = value.rsplit("]:", 1)
        return port_part.isdigit()
    if ":" not in value:
        return False
    if len(value) >= 2 and value[0].isalpha() and value[1] == ":":
        if len(value) == 2 or value[2] in ("/", "\\"):
            return False
    host_part, port_part = value.rsplit(":", 1)
    return bool(host_part) and port_part.isdigit()


def send_mcp_message(sock: socket.socket, message: dict) -> Optional[dict]:
    """Send a JSON-RPC message and receive the response."""
    try:
        json_msg = json.dumps(message) + "\n"
        sock.sendall(json_msg.encode("utf-8"))

        buffer = bytearray()
        while b"\n" not in buffer:
            chunk = sock.recv(4096)
            if not chunk:
                return None
            buffer.extend(chunk)

        line_bytes, _ = buffer.split(b"\n", 1)
        line = line_bytes.decode("utf-8").strip()
        if line:
            return json.loads(line)
    except Exception as e:
        print(f"Error in message exchange: {e}")

    return None


def main():
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")

    parser = argparse.ArgumentParser(description="Hello World Test for Emacs MCP Server")
    parser.add_argument(
        "target",
        nargs="?",
        default=None,
        help="Unix socket path, tcp://HOST:PORT, or HOST:PORT",
    )
    parser.add_argument(
        "--tcp",
        nargs="?",
        const="127.0.0.1:9999",
        default=None,
        metavar="HOST:PORT",
        help="Connect via TCP (default: 127.0.0.1:9999)",
    )
    parser.add_argument(
        "--host",
        default=None,
        help="TCP host (default: EMACS_MCP_HOST or 127.0.0.1)",
    )
    parser.add_argument(
        "--port",
        type=int,
        default=None,
        help="TCP port (default: EMACS_MCP_PORT or 9999)",
    )
    args = parser.parse_args()

    default_host = os.getenv("EMACS_MCP_HOST", "127.0.0.1")
    default_port = int(os.getenv("EMACS_MCP_PORT", "9999"))

    mode = "unix"
    socket_path: Optional[str] = None
    host = default_host
    port = default_port

    if args.tcp is not None:
        mode = "tcp"
        host, port = parse_host_port(args.tcp, default_host, default_port)
        if args.target and looks_like_host_port(args.target):
            host, port = parse_host_port(args.target, host, port)
        if args.host is not None:
            host = args.host
        if args.port is not None:
            port = args.port
    elif args.target is not None:
        if args.target.startswith("tcp://") or looks_like_host_port(args.target):
            mode = "tcp"
            host, port = parse_host_port(args.target, default_host, default_port)
            if args.host is not None:
                host = args.host
            if args.port is not None:
                port = args.port
        else:
            mode = "unix"
            socket_path = args.target
    elif args.host is not None or args.port is not None or not has_af_unix():
        mode = "tcp"
        if args.host is not None:
            host = args.host
        if args.port is not None:
            port = args.port
    else:
        mode = "unix"
        socket_path = discover_socket()

    print("Emacs MCP Hello World Test")
    if mode == "tcp":
        print(f"TCP target: {host}:{port}")
    else:
        print(f"Socket path: {socket_path}")
    print()

    if mode == "unix":
        if not has_af_unix():
            print("Error: Unix domain sockets are not supported on this platform.")
            print("Use --tcp 127.0.0.1:9999 and start Emacs with: M-x mcp-server-start-tcp")
            sys.exit(1)
        if not socket_path or not is_socket(socket_path):
            print(f"Error: Socket not found at {socket_path}")
            print("Make sure Emacs MCP Server is running with: M-x mcp-server-start-unix")
            sys.exit(1)
        print(f"Found socket at: {socket_path}")
        print()

    sock: Optional[socket.socket] = None
    try:
        if mode == "tcp":
            sock = socket.create_connection((host, port), timeout=10)
            sock.settimeout(10)
        else:
            sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            sock.settimeout(10)
            sock.connect(socket_path)

        print("Connected to Emacs MCP Server")

        print("Initializing MCP session...")
        init_message = {
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {
                "protocolVersion": "2024-11-05",
                "capabilities": {},
                "clientInfo": {
                    "name": "hello-world-test",
                    "version": "1.1.0",
                },
            },
        }

        response = send_mcp_message(sock, init_message)
        if not response or "result" not in response:
            print("Initialization failed")
            sys.exit(1)

        print("Initialization successful")

        initialized_message = {
            "jsonrpc": "2.0",
            "method": "notifications/initialized",
        }
        sock.sendall((json.dumps(initialized_message) + "\n").encode("utf-8"))
        print("Initialized notification sent")

        print("Sending Hello, world! message...")
        hello_message = {
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/call",
            "params": {
                "name": "eval-elisp",
                "arguments": {
                    "expression": '(message "Hello, world! This message was sent via MCP at %s" (current-time-string))'
                },
            },
        }

        response = send_mcp_message(sock, hello_message)
        if response and "result" in response:
            print("SUCCESS: Hello, world! message sent to Emacs *Messages* buffer!")
            print("Check your Emacs *Messages* buffer to see the greeting.")

            content = response["result"].get("content", [])
            for item in content:
                if item.get("type") == "text":
                    print(f"Elisp result: {item.get('text', '')}")
        else:
            error = response.get("error", {}) if response else {}
            print(f"Error sending message: {error.get('message', 'Unknown error')}")
            sys.exit(1)

    except ConnectionRefusedError:
        if mode == "tcp":
            print(f"Failed to connect to {host}:{port}")
            print("Make sure Emacs MCP Server is running with: M-x mcp-server-start-tcp")
        else:
            print(f"Failed to connect to {socket_path}")
            print("Make sure Emacs MCP Server is running with: M-x mcp-server-start-unix")
        sys.exit(1)
    except Exception as e:
        print(f"Unexpected error: {e}")
        sys.exit(1)
    finally:
        if sock is not None:
            try:
                sock.close()
                print("Disconnected from server")
            except OSError:
                pass


if __name__ == "__main__":
    main()
