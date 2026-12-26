"""Transport endpoint launched by a local CLI. No registry or project access."""

import json
import os
import select
import socket
import sys


def main(args):
    if not args:
        return 2
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as peer:
            peer.connect(args[0])
            if len(args) > 1:
                return _single(peer, args[1:])
            source = sys.stdin.fileno()
            while True:
                ready, _, _ = select.select([peer, source], [], [])
                if peer in ready:
                    data = peer.recv(65536)
                    if not data:
                        return 0
                    sys.stdout.buffer.write(data)
                    sys.stdout.buffer.flush()
                if source in ready:
                    data = os.read(source, 65536)
                    if not data:
                        peer.shutdown(socket.SHUT_WR)
                        while data := peer.recv(65536):
                            sys.stdout.buffer.write(data)
                            sys.stdout.buffer.flush()
                        return 0
                    peer.sendall(data)
    except (OSError, ValueError, KeyError):
        print("请核对工具参数及本轮连接状态。", file=sys.stderr)
        return 1


def _single(peer, args):
    if args == ["list"]:
        method, params = "tools/list", {}
    elif len(args) in (2, 3) and args[0] == "call":
        method = "tools/call"
        params = {
            "name": args[1],
            "arguments": json.loads(args[2]) if len(args) == 3 else {},
        }
    else:
        return 2
    request = {"jsonrpc": "2.0", "id": 1, "method": method, "params": params}
    peer.sendall((json.dumps(request) + "\n").encode())
    with peer.makefile("rb") as reader:
        row = json.loads(reader.readline())
    value = row.get("result", row.get("error"))
    print(json.dumps(value, ensure_ascii=False))
    return 1 if "error" in row or value.get("isError") else 0
