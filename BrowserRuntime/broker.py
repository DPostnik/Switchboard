"""Private per-root browser executor. One worker, separate client contexts.

Only connection establishment may poll/reconnect, before any tool is sent.
An interrupted operation leaves a durable fence. A confirmed Chrome exit is
required to retire that fence; action IDs are never removed or replayed.
"""
from contextlib import contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
import queue
import select
import signal
import socket
import stat
import subprocess
import sys
import threading
import time

sys.dont_write_bytecode = True
PROTOCOL = 1
# Seconds an idle Chrome (blank tabs only) keeps running after the last browser_close.
IDLE_QUIT_SECONDS = float(os.environ.get('SWITCHBOARD_BROWSER_IDLE_QUIT_SECONDS', '90'))
LIMIT = 8_000_000


def revision():
    digest = hashlib.sha256()
    for name in ('broker.py', 'server.py', 'assist.py', 'transport.py', 'chrome_host.py', 'profiles.py', 'cdp.py', 'page_input.py', 'page_read.js', 'page_tree.js', 'runtime.lock.json'):
        digest.update(Path(__file__).with_name(name).read_bytes())
    return digest.hexdigest()


BUILD_REVISION = revision()


def endpoint(root):
    # macOS Unix sockets have a short pathname limit. The directory is private,
    # checked without following links; the hash separates app/test roots.
    directory = Path('/tmp') / ('switchboard-browser-' + str(os.getuid()))
    directory.mkdir(mode=0o700, exist_ok=True)
    info = directory.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o700:
        raise RuntimeError('unsafe_browser_ipc_directory')
    return directory / (hashlib.sha256(str(Path(root).resolve()).encode()).hexdigest()[:32] + '.sock')


@contextmanager
def environment_lock(root, name, wait=True):
    """Hold one lock file of this environment.

    The app deletes unused environments while it holds both locks. A lock granted after that
    belongs to a deleted file and excludes nobody, so it is refused before anything is dispatched.
    """
    path = Path(root) / name
    with path.open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | (0 if wait else fcntl.LOCK_NB))
        try:
            current = Path(root).is_dir() and os.stat(path).st_ino == os.fstat(lock.fileno()).st_ino
        except OSError:
            current = False
        if not current:
            from server import Rejected, tr
            raise Rejected(tr('Окружение браузера удалено во время запуска. Действие не отправлено; повтори вызов.',
                              'The browser environment was removed during startup. No action was sent; call again.'))
        yield


class Wire:
    def __init__(self, connection):
        self.socket = connection
        self.socket.setblocking(False)
        self.buffer = b''
        self.write_lock = threading.Lock()
        self._wake_r, self._wake_w = os.pipe()
        os.set_blocking(self._wake_r, False)
        os.set_blocking(self._wake_w, False)
        self._closed = False

    def send(self, value):
        data = json.dumps(value, ensure_ascii=False, separators=(',', ':')).encode() + b'\n'
        if len(data) > LIMIT:
            raise ValueError('browser_ipc_message_too_large')
        with self.write_lock:
            self.socket.setblocking(True)
            try:
                self.socket.sendall(data)
            finally:
                try:
                    self.socket.setblocking(False)
                except OSError:
                    pass

    def receive(self, deadline=None, stopped=None):
        while True:
            if self._closed or (stopped is not None and stopped.is_set()):
                raise EOFError('browser_client_disconnected')
            if b'\n' in self.buffer:
                line, self.buffer = self.buffer.split(b'\n', 1)
                value = json.loads(line)
                if not isinstance(value, dict):
                    raise ValueError('invalid_browser_ipc_message')
                return value
            if len(self.buffer) > LIMIT:
                raise ValueError('browser_ipc_message_too_large')
            timeout = None
            if deadline is not None:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise TimeoutError('browser_executor_deadline_no_replay')
                timeout = remaining
            try:
                readable, _, _ = select.select([self.socket, self._wake_r], [], [], timeout)
            except InterruptedError:
                continue
            except OSError:
                raise EOFError('browser_client_disconnected')
            if self._closed or (stopped is not None and stopped.is_set()):
                raise EOFError('browser_client_disconnected')
            if not readable:
                if deadline is not None and time.monotonic() >= deadline:
                    raise TimeoutError('browser_executor_deadline_no_replay')
                continue
            if self._wake_r in readable:
                try:
                    os.read(self._wake_r, 4096)
                except OSError:
                    pass
                if self._closed or (stopped is not None and stopped.is_set()):
                    raise EOFError('browser_client_disconnected')
            if self.socket not in readable:
                continue
            try:
                data = self.socket.recv(65536)
            except BlockingIOError:
                continue
            except OSError:
                if self._closed or (stopped is not None and stopped.is_set()):
                    raise EOFError('browser_client_disconnected')
                raise
            if not data:
                raise EOFError('browser_executor_disconnected_outcome_may_be_unknown')
            self.buffer += data

    def close(self):
        self._closed = True
        try:
            os.write(self._wake_w, b'1')
        except OSError:
            pass
        try:
            self.socket.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        try:
            self.socket.close()
        except OSError:
            pass
        for fd in (self._wake_r, self._wake_w):
            try:
                os.close(fd)
            except OSError:
                pass


class RemoteBrowser:
    """MCP-facing client; never reconnects or resends after tool dispatch."""
    def __init__(self, root, workspace, language, installation_root=None, max_browsers=2, profile_lease=None):
        self.root = Path(root).resolve()
        self.workspace = str(Path(workspace).resolve(strict=True))
        self.language = language
        self.installation_root = Path(installation_root).resolve() if installation_root is not None else None
        self.max_browsers = max_browsers
        self.profile_lease = profile_lease
        self.wire = None
        self.failed = False
        self.terminal = False
        self.stopped = threading.Event()
        self.counter = 0

    def connect(self):
        from server import Rejected
        def tr(ru, en):
            return ru if self.language == 'ru' else en
        path = endpoint(self.root)
        # This lock protects only startup. No tool bytes have been sent yet.
        with (self.root / 'broker-start.lock').open('a') as launch_lock:
            deadline = time.monotonic() + 5
            while True:
                try:
                    fcntl.flock(launch_lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError:
                    if self.stopped.wait(0.05) or time.monotonic() >= deadline:
                        raise Rejected(tr('Исполнитель запускается. Действие не отправлено.', 'The executor is starting. No action was sent.'))
            connection = socket.socket(socket.AF_UNIX)
            try:
                connection.connect(str(path))
            except (FileNotFoundError, ConnectionRefusedError):
                connection.close()
                child = subprocess.Popen([sys.executable, '-B', str(Path(__file__).resolve()),
                    '--root', str(self.root), '--max-browsers', str(self.max_browsers)] + (['--installation-root', str(self.installation_root)] if self.installation_root else []), stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL, start_new_session=True, close_fds=True)
                # Reap only the child we created, without owning its lifetime.
                threading.Thread(target=child.wait, daemon=True).start()
                while True:
                    if self.stopped.is_set():
                        raise EOFError('browser_start_cancelled_before_dispatch')
                    if child.poll() is not None or time.monotonic() >= deadline:
                        raise Rejected(tr(
                            'Общий исполнитель недоступен. Возможно, старый адаптер держит блокировку. После завершения задач выйди через Cmd+Q и открой приложение. Действие не отправлено.',
                            'The shared executor is unavailable. An old adapter may hold the lock. After active tasks finish, quit with Cmd+Q and reopen the app. No action was sent.'))
                    connection = socket.socket(socket.AF_UNIX)
                    try:
                        connection.connect(str(path))
                        break
                    except (FileNotFoundError, ConnectionRefusedError):
                        connection.close()
                        self.stopped.wait(0.05)
            wire = Wire(connection)
            self.wire = wire
            if self.stopped.is_set():
                wire.close()
                raise EOFError('browser_start_cancelled_before_dispatch')
            wire.send({'hello': PROTOCOL, 'revision': BUILD_REVISION, 'workspace': self.workspace,
                       'language': self.language, 'maxBrowsers': self.max_browsers, 'profileLease': self.profile_lease})
            reply = wire.receive(deadline, self.stopped)
            if reply.get('hello') != PROTOCOL or reply.get('revision') != BUILD_REVISION:
                wire.close()
                raise Rejected(tr('Версия исполнителя изменилась. Перезапусти приложение после завершения задач.',
                                  'The executor version changed. Restart the app after active tasks finish.'))

    def call(self, name, arguments):
        from server import Rejected, require
        # The executor keeps the authoritative failed state and decides per tool
        # (browser_close and browser_open can recover); only a lost wire stops this client.
        require(not self.stopped.is_set(), 'executor_stopped_outcome_may_be_unknown')
        if name == 'browser_assist' and isinstance(arguments, dict) and arguments.get('action') in ('status', 'wait'):
            import assist
            return assist.observe(self.root, arguments, self.stopped)
        if self.wire is None:
            self.connect()
        self.counter += 1
        try:
            self.wire.send({'id': self.counter, 'name': name, 'arguments': arguments})
            result = self.wire.receive(time.monotonic() + 80, self.stopped)
            if result.get('id') != self.counter:
                raise ValueError('browser_executor_response_mismatch')
        except Exception:
            self.failed = True
            self.stop()
            raise
        self.failed = bool(result.get('outcomeUnknown'))
        self.terminal = bool(result.get('failed'))
        if 'error' in result:
            raise Rejected(result['error'])
        return result['result']

    def persist(self):
        pass  # Checkpoints belong to the executor, not to the MCP front end.

    def stop(self):
        self.stopped.set()
        if self.wire:
            self.wire.close()

    disconnect = stop


class Client:
    def __init__(self, wire, browser, language, profile_lease=None):
        self.wire, self.browser, self.language = wire, browser, language
        self.profile_lease = profile_lease
        self.closed = threading.Event()
        self.pending = False
        self.last_id = 0
        self.lock = threading.Lock()


class Executor:
    def __init__(self, root, browser_factory=None, installation_root=None, max_browsers=2):
        import server
        self.root = Path(root).resolve()
        self.factory = browser_factory or server.Browser
        self.installation_root = installation_root
        self.max_browsers = max_browsers
        self.jobs = queue.Queue(maxsize=32)
        self.clients = set()
        self.clients_lock = threading.Lock()
        self.stopped = threading.Event()
        self.fence = self.root / 'executor-in-flight.json'
        self.quit_record = self.root / 'idle-quit.json'
        self.last_call = self.root / 'last-call'  # Its modification time tells the app when a tool last used this browser.
        self.worker = None
        self.listener = None
        self.path = endpoint(self.root)
        self.identity = BUILD_REVISION
        # Chrome that only has blank tabs left quits after this grace period, not at once:
        # a chat that opens one page after another reuses the running browser. Each fresh
        # launch and each new browser window takes focus on macOS.
        self.idle_quit = None  # (monotonic deadline, Browser that saw the idle Chrome)
        self._wake_r, self._wake_w = os.pipe()
        os.set_blocking(self._wake_r, False)
        os.set_blocking(self._wake_w, False)

    def _wake(self):
        try:
            os.write(self._wake_w, b'1')
        except OSError:
            pass

    def stop_on_signals(self):
        def stop(*_):
            self.stopped.set()
            self._wake()  # Python resumes select() after a handler: without this SIGTERM is never noticed.
        for sig in (signal.SIGTERM, signal.SIGINT):
            signal.signal(sig, stop)

    def record_quit(self, state, reason=None, **extra):
        """Last known fate of this chat's Chrome after a close, for browser_status. No URLs or titles."""
        import server
        server.save(self.quit_record, {'state': state, **({'reason': reason} if reason else {}), 'at': int(time.time()), **extra})

    def mark_interrupted_quit(self):
        """Called at startup under executor.lock: the executor that left this quit pending is gone."""
        try:
            state = json.loads(self.quit_record.read_text()).get('state')
        except (OSError, ValueError, AttributeError):
            return
        if state in ('scheduled', 'quitting'):
            self.record_quit('interrupted', 'executor_stopped_while_' + state)

    def _notify_jobs(self):
        try:
            self.jobs.put_nowait(None)
        except queue.Full:
            pass

    def apply_approved_read_recovery(self):
        """Called only at startup, after acquiring the legacy executor lock.

        An operator may explicitly identify an old, otherwise untyped fence as
        a failed snapshot read. Approval is bound to exact bytes AND mtime;
        neither another failure nor a known mutating tool can consume it.
        This archives evidence and retires a fence; it never dispatches a tool.
        """
        import server
        approval_path = self.root / 'approved-read-recovery.json'
        if not self.fence.exists() or not approval_path.exists():
            return False
        try:
            raw = self.fence.read_bytes()
            modified = self.fence.stat().st_mtime_ns
            fence = json.loads(raw)
            approval = json.loads(approval_path.read_text())
            if (not isinstance(fence, dict) or not isinstance(approval, dict)
                    or approval.get('schema') != 1
                    or approval.get('confirmedTool') != 'browser_snapshot'
                    or approval.get('reason') != 'operator_confirmed_read_failure'
                    or approval.get('fenceSHA256') != hashlib.sha256(raw).hexdigest()
                    or approval.get('fenceModifiedNS') != modified
                    or fence.get('tool') not in (None, 'browser_snapshot')
                    or fence.get('state') != 'outcome_unknown'):
                return False
        except (OSError, ValueError):
            return False
        records = self.root / 'records'
        records.mkdir(exist_ok=True, mode=0o700)
        evidence = records / ('read-recovery-' + approval['fenceSHA256'] + '-' + str(modified) + '.json')
        server.save(evidence, {'fence': fence, 'approval': approval,
                               'state': 'operator_confirmed_read_failure_retired', 'replayed': False})
        self.fence.unlink()
        approval_path.unlink()
        return True

    def quarantine(self):
        """A stale fence is retired only after the recorded Chrome has exited."""
        if not self.fence.exists():
            return False
        from chrome_host import ChromeHost
        record = self.root / 'testing-chrome-owner.json'
        if record.exists():
            try:
                owner = json.loads(record.read_text())
                if ChromeHost(self.root).process_gone(owner):
                    self.fence.unlink()
                    return False
            except (OSError, ValueError):
                pass
        return True

    def receive(self, connection):
        import server
        wire, client = Wire(connection), None
        try:
            hello = wire.receive(time.monotonic() + 5, self.stopped)
            if hello.get('hello') != PROTOCOL or hello.get('revision') != self.identity:
                wire.send({'error': 'executor_version_mismatch'})
                return
            language = hello.get('language')
            if language not in ('ru', 'en') or not isinstance(hello.get('workspace'), str):
                return
            limit = hello.get('maxBrowsers', 2)
            if type(limit) is not int or not 1 <= limit <= 8:
                return
            workspace = Path(hello['workspace']).resolve(strict=True)
            if not workspace.is_dir() or workspace.parent == workspace:
                return
            options = {'workspace': workspace}
            if self.installation_root is not None:
                options['installation_root'] = self.installation_root
                options['max_browsers'] = limit
            client = Client(wire, self.factory(self.root, **options), language, hello.get('profileLease'))
            with self.clients_lock:
                if len(self.clients) >= 32 or self.stopped.is_set():
                    return
                self.clients.add(client)
            wire.send({'hello': PROTOCOL, 'revision': self.identity})
            while not self.stopped.is_set():
                message = wire.receive(stopped=self.stopped)
                with client.lock:
                    ident = message.get('id')
                    if client.pending or type(ident) is not int or ident <= client.last_id:
                        return
                    client.last_id, client.pending = ident, True
                try:
                    self.jobs.put_nowait((client, message))
                except queue.Full:
                    with client.lock:
                        client.pending = False
                    raise
        except Exception:
            pass
        finally:
            if client:
                client.closed.set()
                client.browser.stop()
            wire.close()
            self._notify_jobs()
            self._wake()
            # Cleanup is performed by the worker, never in parallel with dispatch.

    def cleanup(self):
        with self.clients_lock:
            dead = [c for c in self.clients if c.closed.is_set() and not c.pending]
            for client in dead:
                browser = client.browser
                browser.stop()
                if browser.live_session():
                    browser.checkpoint.update(state='disconnected', outcomeUnknown=browser.failed)
                    browser.persist()
                self.clients.remove(client)

    def work(self):
        try:
            self.run_jobs()
            self.quit_idle()  # The executor stops: do not leave an idle Chrome behind.
        except BaseException:
            self.stopped.set()  # Persistence/cleanup failure stops every dispatch.
            self._wake()

    def run_jobs(self):
        import server
        while not self.stopped.is_set() or not self.jobs.empty():
            timeout = max(0.0, self.idle_quit[0] - time.monotonic()) if self.idle_quit else None
            try:
                item = self.jobs.get(timeout=timeout)
            except queue.Empty:
                self.cleanup()
                if self.idle_quit and time.monotonic() >= self.idle_quit[0]:
                    self.quit_idle()
                    self._wake()
                continue
            if item is None:
                self.cleanup()
                if self.idle_quit and time.monotonic() >= self.idle_quit[0]:
                    self.quit_idle()
                self._wake()
                continue
            client, message = item
            browser = client.browser
            response = {'id': message['id']}
            server.LANGUAGE = client.language  # Only this worker dispatches tools.
            try:
                if client.closed.is_set() or self.stopped.is_set():
                    continue
                with environment_lock(self.root, 'operation.lock'):
                    if client.closed.is_set() or self.stopped.is_set():
                        continue
                    from profiles import validate
                    validate(self.root, client.profile_lease, browser.workspace, language=client.language)
                    name = message.get('name')
                    browser.uncertain = False
                    was_failed = browser.failed
                    shared = False
                    arguments = message.get('arguments')
                    closes_parked = name == 'browser_assist' and isinstance(arguments, dict) and arguments.get('action') == 'close'
                    if name == 'browser_close' or closes_parked:
                        with self.clients_lock:
                            shared = any(c is not client and c.browser.live_session() for c in self.clients)
                    # browser_close passes an existing fence: a live task closes its own tab, and the
                    # client whose action left the fence quits Chrome, which is what retires it.
                    fenced = name == 'browser_close' and self.fence.exists()
                    if not fenced:
                        server.require(not self.quarantine(), server.tr(
                            'Исход прошлой операции неизвестен. Действия остановлены без повтора. Вызови browser_close для своей сессии; если session нет (например, browser_open не ответил), передай любое значение session. Вызов закроет Chrome чата; затем начни новую сессию через browser_open.',
                            'A previous operation has an unknown outcome. Actions are stopped without replay. Call browser_close for your session; if you have no session (for example, browser_open did not answer), pass any session value. It quits the chat’s Chrome; then start a new session with browser_open.'))
                        server.save(self.fence, {'client': id(client), 'request': message['id'],
                            'tool': name, 'state': 'outcome_unknown'})
                    retired = False
                    try:
                        result = server.dispatch(browser, name, arguments, shared=shared, fenced=fenced)
                        # A close that quit (or found no) Chrome after an unknown outcome retires the
                        # fence, even one left by an earlier connection of this chat.
                        retired = fenced and result.get('outcomeUnknown') is True
                        browser.persist()
                        # Only a new tab keeps Chrome; reads and rejected calls leave the pending quit alone.
                        if name == 'browser_open' and self.idle_quit:
                            self.idle_quit = None
                            self.record_quit('kept', 'new_tab')
                        if (name == 'browser_close' or closes_parked) and 'browserQuit' not in result:
                            # Another task of this chat still works in the same Chrome: keep it.
                            other_task = shared or closes_parked and browser.live_session() is not None
                            verdict = 'kept' if other_task else browser.quit_idle_chrome(check_only=True)
                            if verdict == 'idle':
                                self.idle_quit = (time.monotonic() + IDLE_QUIT_SECONDS, browser)
                                result['browserQuit'] = 'scheduled'
                            else:
                                result['browserQuit'] = verdict
                            if result['browserQuit'] == 'kept':
                                result.update(browser.kept_reason(other_task=other_task))
                        if name == 'browser_close' or closes_parked:
                            if result['browserQuit'] in ('quit', 'none'):
                                self.idle_quit = None
                            self.record_quit(result['browserQuit'], result.get('keptReason'),
                                             **({'dueAt': int(time.time() + IDLE_QUIT_SECONDS)} if self.idle_quit else {}))
                        response['result'] = result
                    finally:
                        self.last_call.touch(mode=0o600)
                        if not browser.failed and (not fenced or was_failed or retired):
                            self.fence.unlink(missing_ok=True)
            except Exception as error:
                response.update(error=str(error)[:2000], failed=browser.failed,
                                outcomeUnknown=browser.failed or browser.uncertain or self.fence.exists())
            finally:
                with client.lock:
                    client.pending = False
                if not client.closed.is_set() and not self.stopped.is_set():
                    try:
                        client.wire.send(response)
                    except Exception:
                        client.closed.set()
                        client.browser.stop()
                        client.wire.close()
                self.cleanup()

    def quit_idle(self):
        """Quit the idle Chrome once its grace period ended (or the executor stops).

        Rechecked under operation.lock: any live task tab or non-blank page keeps it.
        One graceful close, never resent; an unconfirmed quit is not retried.
        The app SIGKILLs a stopping executor after 2 s, so the intent is recorded before the
        request and the check is not repeated: quit_idle_chrome makes it itself.
        """
        pending, self.idle_quit = self.idle_quit, None
        if pending is None:
            return
        browser = pending[1]
        with self.clients_lock:
            live = any(c.browser.live_session() for c in self.clients)
        if live:
            self.record_quit('kept', 'other_task')
            return
        with environment_lock(self.root, 'operation.lock'):
            if self.fence.exists():
                self.record_quit('kept', 'outcome_unknown')
                return
            self.record_quit('quitting')
            try:
                if browser.retire_exited_browser():
                    self.record_quit('quit', 'already_exited')
                    return
                state = browser.quit_idle_chrome()
                reason = browser.kept_reason()['keptReason'] if state == 'kept' else None
            except Exception as error:
                state, reason = 'failed', type(error).__name__
            self.record_quit(state, reason)

    def run(self):
        self.root.mkdir(parents=True, exist_ok=True, mode=0o700)
        # Also excludes old adapters. Never remove or replace this lock file.
        with environment_lock(self.root, 'executor.lock', wait=False):
            self.apply_approved_read_recovery()
            self.mark_interrupted_quit()
            self.path.unlink(missing_ok=True)
            self.listener = socket.socket(socket.AF_UNIX)
            self.listener.bind(str(self.path))
            os.chmod(self.path, 0o600)
            self.listener.listen(32)
            self.listener.setblocking(False)
            self.worker = threading.Thread(target=self.work)
            self.worker.start()
            empty_since = time.monotonic()
            try:
                while not self.stopped.is_set():
                    with self.clients_lock:
                        busy = bool(self.clients or self.idle_quit)
                    if busy:
                        empty_since = time.monotonic()
                        timeout = None
                    else:
                        remaining = 3.0 - (time.monotonic() - empty_since)
                        if remaining <= 0:
                            break
                        timeout = remaining
                    try:
                        readable, _, _ = select.select([self.listener, self._wake_r], [], [], timeout)
                    except InterruptedError:
                        continue
                    except OSError:
                        break
                    if self._wake_r in readable:
                        try:
                            os.read(self._wake_r, 4096)
                        except OSError:
                            pass
                    if self.listener in readable:
                        while not self.stopped.is_set():
                            try:
                                connection, _ = self.listener.accept()
                            except BlockingIOError:
                                break
                            except OSError:
                                self.stopped.set()
                                break
                            connection.setblocking(True)
                            empty_since = time.monotonic()
                            threading.Thread(target=self.receive, args=(connection,), daemon=True).start()
            finally:
                self.stopped.set()
                self._notify_jobs()
                self.listener.close()
                with self.clients_lock:
                    for client in self.clients:
                        client.closed.set()
                        client.browser.stop()
                        client.wire.close()
                self.worker.join()
                for fd in (self._wake_r, self._wake_w):
                    try:
                        os.close(fd)
                    except OSError:
                        pass
                self.cleanup()
                self.path.unlink(missing_ok=True)


def main():
    import argparse
    parser = argparse.ArgumentParser()
    parser.add_argument('--root', required=True, type=Path)
    parser.add_argument('--installation-root', type=Path)
    parser.add_argument('--max-browsers', type=int, choices=range(1, 9), default=2)
    args = parser.parse_args()
    os.umask(0o077)
    executor = Executor(args.root, installation_root=args.installation_root, max_browsers=args.max_browsers)
    executor.stop_on_signals()
    executor.run()


if __name__ == '__main__':
    main()
