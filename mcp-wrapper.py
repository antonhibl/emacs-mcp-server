#!/usr/bin/env python3
"""
Emacs MCP Server Wrapper

This script acts as a bridge between MCP clients and the Emacs MCP Server
running via TCP sockets (Windows/cross-platform) or Unix domain sockets.

Usage:
    python mcp-wrapper.py --tcp 127.0.0.1:9999
    python mcp-wrapper.py /path/to/emacs-mcp-server.sock [--timeout SECONDS]

Environment Variables:
    EMACS_MCP_HOST: Default TCP host (default: 127.0.0.1)
    EMACS_MCP_PORT: Default TCP port (default: 9999)
    EMACS_MCP_TIMEOUT: Connection timeout in seconds (default: 10)
    EMACS_MCP_DEBUG: Enable debug logging to stderr when set
"""

import argparse
import glob
import json
import os
import signal
import socket
import stat
import sys
import threading
import time
from typing import Optional, Tuple


VERSION = "emacs-mcp-wrapper 1.2.0"


def _has_af_unix() -> bool:
    """Return True if Unix domain sockets are supported on this platform."""
    return hasattr(socket, "AF_UNIX")


def _looks_like_host_port(value: str) -> bool:
    """Return True if value looks like HOST:PORT or [HOST]:PORT (not a Windows drive path)."""
    if not value:
        return False
    if value.startswith("tcp://"):
        return True
    if value.startswith("[") and "]:" in value:
        _, port_part = value.rsplit("]:", 1)
        return port_part.isdigit()
    if ":" not in value:
        return False
    # Exclude Windows drive paths like C:\... or C:/...
    if len(value) >= 2 and value[0].isalpha() and value[1] == ":":
        if len(value) == 2 or value[2] in ("/", "\\"):
            return False
    host_part, port_part = value.rsplit(":", 1)
    return bool(host_part) and port_part.isdigit()


def _parse_host_port(value: str, default_host: str, default_port: int) -> Tuple[str, int]:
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


class EmacsMCPWrapper:
    """Wrapper that connects MCP clients to Emacs MCP Server via TCP or Unix sockets."""

    def __init__(
        self,
        socket_path: Optional[str] = None,
        timeout: int = 10,
        mode: str = "unix",
        host: str = "127.0.0.1",
        port: int = 9999,
    ):
        self.socket_path = socket_path
        self.timeout = timeout
        self.mode = mode
        self.host = host
        self.port = port
        self.client_socket: Optional[socket.socket] = None
        self.running = True

    @property
    def target_description(self) -> str:
        """Human-readable description of the connection target."""
        if self.mode == "tcp":
            return f"tcp://{self.host}:{self.port}"
        return self.socket_path or "<unset>"

    def _validate_target(self) -> bool:
        """Validate connection target before connecting."""
        if self.mode == "tcp":
            if not self.host:
                self._error("TCP host is required")
                return False
            if not (1 <= self.port <= 65535):
                self._error(f"Invalid TCP port: {self.port}")
                return False
            return True

        if not _has_af_unix():
            self._error("Unix domain sockets are not supported on this platform.")
            self._error("Use TCP mode instead: --tcp 127.0.0.1:9999 (and M-x mcp-server-start-tcp in Emacs)")
            return False

        if not self.socket_path:
            self._error("Socket path is required")
            return False

        if not os.path.exists(self.socket_path):
            self._error(f"Socket not found: {self.socket_path}")
            self._error("Make sure Emacs is running with: M-x mcp-server-start-unix")
            return False

        if not self._is_socket(self.socket_path):
            self._error(f"Path is not a socket: {self.socket_path}")
            return False

        return True

    def _is_socket(self, path: str) -> bool:
        """Check if path is a valid socket file."""
        try:
            return os.path.exists(path) and stat.S_ISSOCK(os.stat(path).st_mode)
        except (OSError, AttributeError):
            return False

    def connect(self) -> bool:
        """Connect to the Emacs MCP Server."""
        try:
            if self.mode == "tcp":
                self.client_socket = socket.create_connection(
                    (self.host, self.port), timeout=self.timeout
                )
                self.client_socket.settimeout(None)
                return True

            if not _has_af_unix():
                self._error("Unix domain sockets are not supported on this platform.")
                self._error("Use --tcp 127.0.0.1:9999 and M-x mcp-server-start-tcp")
                return False

            self.client_socket = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            self.client_socket.settimeout(self.timeout)
            self.client_socket.connect(self.socket_path)
            self.client_socket.settimeout(None)
            return True
        except (ConnectionRefusedError, FileNotFoundError, socket.timeout, OSError) as e:
            self._error(f"Failed to connect to Emacs MCP Server at {self.target_description}: {e}")
            if self.mode == "tcp":
                self._error("Make sure Emacs is running with: M-x mcp-server-start-tcp")
            else:
                self._error("Make sure Emacs is running with: M-x mcp-server-start-unix")
            return False
        except Exception as e:
            self._error(f"Unexpected connection error: {e}")
            return False

    def run(self):
        """Run the wrapper, forwarding messages between stdin/stdout and socket."""
        if not self._validate_target():
            sys.exit(1)

        if not self.connect():
            sys.exit(1)

        self._debug(f"Connected to Emacs MCP Server at {self.target_description}")

        try:
            self.client_socket.setblocking(True)
        except Exception as e:
            self._error(f"Failed to configure socket: {e}")
            sys.exit(1)

        # Register only signals that exist on the current platform
        for sig_name in ("SIGINT", "SIGTERM", "SIGBREAK"):
            sig = getattr(signal, sig_name, None)
            if sig is not None:
                try:
                    signal.signal(sig, self._signal_handler)
                except (ValueError, OSError):
                    pass

        stdin_thread = threading.Thread(target=self._forward_stdin_to_socket, daemon=True)
        socket_thread = threading.Thread(target=self._forward_socket_to_stdout, daemon=True)

        stdin_thread.start()
        socket_thread.start()

        try:
            while self.running and (stdin_thread.is_alive() or socket_thread.is_alive()):
                time.sleep(0.1)
                if not stdin_thread.is_alive() and self.running:
                    self._debug("stdin thread died, shutting down")
                    break
                if not socket_thread.is_alive() and self.running:
                    self._debug("socket thread died, shutting down")
                    break
        except KeyboardInterrupt:
            self._debug("KeyboardInterrupt received")
        finally:
            self.shutdown()

    def _forward_stdin_to_socket(self):
        """Forward messages from stdin to the socket using binary UTF-8/LF."""
        stdin_bin = getattr(sys.stdin, "buffer", None)
        try:
            while self.running:
                try:
                    if stdin_bin is not None:
                        line = stdin_bin.readline()
                        if not line:
                            self._debug("EOF received on stdin")
                            break
                        if line.endswith(b"\r\n"):
                            line = line[:-2] + b"\n"
                    else:
                        text_line = sys.stdin.readline()
                        if not text_line:
                            self._debug("EOF received on stdin")
                            break
                        line = text_line.replace("\r\n", "\n").encode("utf-8")

                    if self.client_socket:
                        self.client_socket.sendall(line)
                except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError) as e:
                    if self.running:
                        self._error(f"Socket connection lost: {e}")
                    break
                except OSError as e:
                    if self.running:
                        self._error(f"Error forwarding stdin to socket: {e}")
                    break
                except Exception as e:
                    if self.running:
                        self._error(f"Error forwarding stdin to socket: {e}")
                    break
        except Exception as e:
            if self.running:
                self._error(f"Unexpected error in stdin forwarding: {e}")
        finally:
            self._debug("stdin forwarding thread exiting")
            self.running = False

    def _forward_socket_to_stdout(self):
        """Forward raw UTF-8 bytes from socket to stdout without multibyte split issues."""
        stdout_bin = getattr(sys.stdout, "buffer", None)
        try:
            while self.running:
                if not self.client_socket:
                    break

                try:
                    data = self.client_socket.recv(4096)
                    if not data:
                        self._debug("Socket closed by server")
                        break

                    if stdout_bin is not None:
                        stdout_bin.write(data)
                        stdout_bin.flush()
                    else:
                        sys.stdout.write(data.decode("utf-8", errors="replace"))
                        sys.stdout.flush()
                except (ConnectionResetError, BrokenPipeError, ConnectionAbortedError) as e:
                    if self.running:
                        self._error(f"Socket connection lost: {e}")
                    break
                except socket.timeout:
                    continue
                except OSError as e:
                    if self.running:
                        self._error(f"Error reading from socket: {e}")
                    break
                except Exception as e:
                    if self.running:
                        self._error(f"Error reading from socket: {e}")
                    break
        except Exception as e:
            if self.running:
                self._error(f"Unexpected error in socket forwarding: {e}")
        finally:
            self._debug("socket forwarding thread exiting")
            self.running = False

    def _signal_handler(self, signum, frame):
        """Handle shutdown signals."""
        self._debug(f"Received signal {signum}, shutting down...")
        self.shutdown()

    def shutdown(self):
        """Clean shutdown."""
        self._debug("Shutting down wrapper")
        self.running = False
        sock = self.client_socket
        self.client_socket = None
        if sock is not None:
            try:
                sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            try:
                sock.close()
            except OSError as e:
                self._debug(f"Error during socket close: {e}")

    def _recv_json_line(self, recv_buffer: bytearray, timeout: float = 10.0) -> dict:
        """Read a single newline-delimited JSON-RPC message from the connected socket."""
        if not self.client_socket:
            raise RuntimeError("Socket is not connected")
        self.client_socket.settimeout(timeout)
        try:
            while b"\n" not in recv_buffer:
                chunk = self.client_socket.recv(4096)
                if not chunk:
                    raise ConnectionError("Connection closed before receiving complete JSON response")
                recv_buffer.extend(chunk)
            line_bytes, rest = recv_buffer.split(b"\n", 1)
            recv_buffer[:] = rest
            line_text = line_bytes.decode("utf-8").strip()
            if not line_text:
                return self._recv_json_line(recv_buffer, timeout=timeout)
            return json.loads(line_text)
        finally:
            if self.client_socket:
                self.client_socket.settimeout(None)

    def test_connection(self) -> bool:
        """Test connection and verify MCP initialize + tools/list JSON-RPC round-trip."""
        print(f"Testing connection to: {self.target_description}")
        if not (self._validate_target() and self.connect()):
            print("✗ Connection failed!")
            return False

        print("✓ Connection successful!")
        recv_buffer = bytearray()
        try:
            init_msg = {
                "jsonrpc": "2.0",
                "id": 1,
                "method": "initialize",
                "params": {
                    "protocolVersion": "2024-11-05",
                    "capabilities": {},
                    "clientInfo": {
                        "name": "emacs-mcp-wrapper",
                        "version": "1.2.0",
                    },
                },
            }
            self.client_socket.sendall((json.dumps(init_msg) + "\n").encode("utf-8"))
            init_resp = self._recv_json_line(recv_buffer, timeout=float(self.timeout))
            if init_resp.get("jsonrpc") != "2.0" or "result" not in init_resp:
                print(f"✗ Invalid initialize response: {init_resp}")
                return False
            print("✓ MCP initialize successful!")

            initialized_note = {
                "jsonrpc": "2.0",
                "method": "notifications/initialized",
            }
            self.client_socket.sendall((json.dumps(initialized_note) + "\n").encode("utf-8"))

            tools_msg = {
                "jsonrpc": "2.0",
                "id": 2,
                "method": "tools/list",
            }
            self.client_socket.sendall((json.dumps(tools_msg) + "\n").encode("utf-8"))
            tools_resp = self._recv_json_line(recv_buffer, timeout=float(self.timeout))
            if tools_resp.get("jsonrpc") != "2.0" or "result" not in tools_resp:
                print(f"✗ Invalid tools/list response: {tools_resp}")
                return False

            tools = tools_resp["result"].get("tools", [])
            print(f"✓ Protocol test successful: {len(tools)} tools available")
            return True
        except Exception as e:
            print(f"✗ Protocol test failed: {e}")
            return False
        finally:
            self.shutdown()

    def _debug(self, message: str):
        """Debug logging to stderr."""
        if os.getenv("EMACS_MCP_DEBUG"):
            print(f"[EMACS-MCP-WRAPPER] {message}", file=sys.stderr)

    def _error(self, message: str):
        """Error logging to stderr."""
        print(f"[EMACS-MCP-WRAPPER ERROR] {message}", file=sys.stderr)


def _resolve_connection_args(args: argparse.Namespace, parser: argparse.ArgumentParser) -> Tuple[str, Optional[str], str, int]:
    """Resolve (mode, socket_path, host, port) from CLI args and environment."""
    env_host = os.getenv("EMACS_MCP_HOST")
    env_port_raw = os.getenv("EMACS_MCP_PORT")
    env_port: Optional[int] = None
    if env_port_raw:
        try:
            env_port = int(env_port_raw)
        except ValueError:
            parser.error(f"Invalid EMACS_MCP_PORT value: {env_port_raw}")

    default_host = env_host or "127.0.0.1"
    default_port = env_port if env_port is not None else 9999

    if args.tcp is not None:
        host, port = _parse_host_port(args.tcp, default_host, default_port)
        if args.target and _looks_like_host_port(args.target):
            host, port = _parse_host_port(args.target, host, port)
        if args.host is not None:
            host = args.host
        if args.port is not None:
            port = args.port
        return "tcp", None, host, port

    if args.target is not None:
        if args.target.startswith("tcp://") or _looks_like_host_port(args.target):
            host, port = _parse_host_port(args.target, default_host, default_port)
            if args.host is not None:
                host = args.host
            if args.port is not None:
                port = args.port
            return "tcp", None, host, port

        if not _has_af_unix():
            print(
                "[EMACS-MCP-WRAPPER ERROR] Unix domain sockets are not supported on this platform.\n"
                "Use --tcp 127.0.0.1:9999 and start Emacs with M-x mcp-server-start-tcp.",
                file=sys.stderr,
            )
            sys.exit(1)

        return "unix", args.target, default_host, default_port

    if (
        args.host is not None
        or args.port is not None
        or env_port is not None
        or env_host is not None
        or not _has_af_unix()
    ):
        host = args.host if args.host is not None else default_host
        port = args.port if args.port is not None else default_port
        return "tcp", None, host, port

    parser.error("target socket path is required on Unix (or pass --tcp [HOST:PORT])")
    return "unix", None, default_host, default_port


def _list_sockets(timeout: int):
    """List available Unix domain socket files or print guidance on Windows."""
    if not _has_af_unix():
        print("Unix domain sockets are not supported on this platform.")
        print("Use TCP mode instead: python mcp-wrapper.py --tcp 127.0.0.1:9999")
        print("In Emacs, start the server with: M-x mcp-server-start-tcp")
        return

    print("Available emacs-mcp-server sockets:")
    search_dirs = [
        os.path.expanduser("~/.emacs.d/.local/cache"),
        os.path.expanduser("~/Library/Caches/emacs-mcp-server"),
        os.path.expanduser("~/.emacs.d/emacs-mcp-server"),
        "/tmp",
    ]
    xdg_runtime = os.getenv("XDG_RUNTIME_DIR")
    if xdg_runtime:
        search_dirs.insert(0, os.path.join(xdg_runtime, "emacs-mcp-server"))

    wrapper = EmacsMCPWrapper(socket_path="dummy", timeout=timeout, mode="unix")
    seen = set()
    for search_dir in search_dirs:
        if os.path.exists(search_dir):
            pattern = os.path.join(search_dir, "*.sock")
            for sock in glob.glob(pattern):
                if sock not in seen and wrapper._is_socket(sock):
                    seen.add(sock)
                    print(f"  {sock}")


def main():
    """Main entry point."""
    if hasattr(sys.stderr, "reconfigure"):
        sys.stderr.reconfigure(encoding="utf-8", errors="replace")

    parser = argparse.ArgumentParser(description="Emacs MCP Server Wrapper")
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
    parser.add_argument(
        "--timeout",
        type=int,
        default=10,
        help="Connection timeout in seconds (default: 10)",
    )
    parser.add_argument(
        "--list-sockets",
        action="store_true",
        help="List available Unix socket files and exit",
    )
    parser.add_argument(
        "--test-connection",
        action="store_true",
        help="Test connection and MCP JSON-RPC protocol, then exit",
    )
    parser.add_argument("--version", action="version", version=VERSION)

    args = parser.parse_args()
    timeout = int(os.getenv("EMACS_MCP_TIMEOUT", str(args.timeout)))

    if args.list_sockets:
        if hasattr(sys.stdout, "reconfigure"):
            sys.stdout.reconfigure(encoding="utf-8", errors="replace")
        _list_sockets(timeout)
        return

    mode, socket_path, host, port = _resolve_connection_args(args, parser)
    wrapper = EmacsMCPWrapper(
        socket_path=socket_path,
        timeout=timeout,
        mode=mode,
        host=host,
        port=port,
    )

    if args.test_connection:
        if hasattr(sys.stdout, "reconfigure"):
            sys.stdout.reconfigure(encoding="utf-8", errors="replace")
        ok = wrapper.test_connection()
        sys.exit(0 if ok else 1)

    wrapper.run()


if __name__ == "__main__":
    main()
