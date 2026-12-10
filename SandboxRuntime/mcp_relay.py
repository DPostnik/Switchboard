#!/usr/bin/env python3
"""stdio <-> unix-socket relay for an app-owned MCP server that runs outside the agent's sandbox.

The agent process (inside the external sandbox) spawns this script as the MCP server command. It connects
to the host socket Switchboard owns, names the server it stands for, and copies bytes both ways until
either side closes. No protocol parsing, no retries, no buffering beyond one chunk.
"""
import errno
import os
import select
import selectors
import socket
import sys


def main():
    if len(sys.argv) != 3:
        sys.stderr.write('usage: mcp_relay.py <socket> <server-name>\n')
        return 64
    path, name = sys.argv[1], sys.argv[2]
    if not name or any(c in name for c in '\n\r\0/') or len(name) > 128:
        sys.stderr.write('mcp_relay: invalid server name\n')
        return 64
    connection = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        connection.connect(path)
    except OSError as error:
        sys.stderr.write('mcp_relay: cannot reach the host socket: %s\n' % error)
        return 69
    connection.sendall((name + '\n').encode())
    stdin, stdout = sys.stdin.fileno(), sys.stdout.fileno()
    conn_fd = connection.fileno()
    os.set_blocking(stdin, False)
    connection.setblocking(False)
    ppid = os.getppid()
    kq = None
    proc_watched = False
    selector = None
    if hasattr(select, 'kqueue') and ppid > 1:
        try:
            kq = select.kqueue()
            kq.control([
                select.kevent(stdin, filter=select.KQ_FILTER_READ, flags=select.KQ_EV_ADD),
                select.kevent(conn_fd, filter=select.KQ_FILTER_READ, flags=select.KQ_EV_ADD),
            ], 0)
            try:
                kq.control([select.kevent(ppid, filter=select.KQ_FILTER_PROC,
                                          flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT,
                                          fflags=select.KQ_NOTE_EXIT)], 0)
                proc_watched = True
            except OSError as error:
                if error.errno == errno.ESRCH:
                    connection.close()
                    kq.close()
                    return 0
        except OSError:
            if kq is not None:
                kq.close()
                kq = None
    if kq is None:
        selector = selectors.DefaultSelector()
        selector.register(stdin, selectors.EVENT_READ)
        selector.register(connection, selectors.EVENT_READ)
    open_ends = 2
    try:
        while open_ends == 2:
            if ppid <= 1 or (not proc_watched and os.getppid() == 1):
                break
            ready_fds = []
            if kq is not None:
                try:
                    events = kq.control(None, 4, None if proc_watched else 5.0)
                except InterruptedError:
                    continue
                parent_exited = False
                for event in events:
                    if event.filter == select.KQ_FILTER_PROC:
                        parent_exited = True
                        break
                    ready_fds.append(event.ident)
                if parent_exited:
                    break
            else:
                ready = selector.select(timeout=5.0)
                if not ready and os.getppid() == 1:
                    break
                ready_fds = [key.fd for key, _ in ready]
            for fd in ready_fds:
                if fd == stdin:
                    try:
                        chunk = os.read(stdin, 65536)
                    except BlockingIOError:
                        continue
                    if not chunk:
                        open_ends -= 1
                        try:
                            connection.shutdown(socket.SHUT_WR)
                        except OSError:
                            pass
                        break
                    connection.setblocking(True)
                    connection.sendall(chunk)
                    connection.setblocking(False)
                else:
                    try:
                        chunk = connection.recv(65536)
                    except BlockingIOError:
                        continue
                    except OSError:
                        chunk = b''
                    if not chunk:
                        open_ends -= 1
                        break
                    view = memoryview(chunk)
                    while view:
                        written = os.write(stdout, view)
                        view = view[written:]
    finally:
        if kq is not None:
            kq.close()
        if selector is not None:
            selector.close()
    # Drain the remaining direction briefly so a final response is not lost, then exit.
    if open_ends == 1:
        connection.setblocking(True)
        connection.settimeout(1.0)
        try:
            while True:
                chunk = connection.recv(65536)
                if not chunk:
                    break
                view = memoryview(chunk)
                while view:
                    written = os.write(stdout, view)
                    view = view[written:]
        except OSError:
            pass
    connection.close()
    return 0


if __name__ == '__main__':
    sys.exit(main())
