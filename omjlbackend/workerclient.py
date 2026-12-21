"""The client of omjlbackend/worker.jl: a model sent to a Julia process that stays between models.

Only testmodel.py of an omjlbackend run uses it (runOMJLBackend). A directory of slots, one worker
each: a model takes a free slot (a file lock), starts the slot's worker if none listens, sends its
request and waits for the reply. The worker is started outside the model's own job (no OMLT_JOB,
a session of its own): test.py kills what a finished model left running, and this is meant to stay.
It ends by itself when the run's owner (test.py) is gone or it has been idle.

A worker serves one set of libraries (its slot's .key file); see run."""
import fcntl, hashlib, json, os, signal, socket, stat, subprocess, tempfile, time

class Unavailable(Exception):
  """No worker could take the model: run it in a process of its own."""

class Failed(Exception):
  """The model did not finish in a worker: no reply in time, or the worker died under it. (A class
  of its own: testmodel.py has a TimeoutError that is not Python's.)"""

def _connect(path):
  s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
  try:
    s.connect(path)
    return s
  except OSError:
    s.close()
    return None

def _pid(sock):
  try:
    with open(sock + ".pid") as fp:
      return int(fp.read().strip())
  except (OSError, ValueError):
    return None

def _isWorker(pid):
  """Whether that process is a worker: a pid file outlives a worker that was killed, and its pid
  may be another process's by now."""
  try:
    with open("/proc/%d/cmdline" % pid, "rb") as fp:
      return b"worker.jl" in fp.read()
  except OSError:
    pass
  try:
    return "worker.jl" in subprocess.check_output(["ps", "-o", "command=", "-p", str(pid)], stderr=subprocess.DEVNULL).decode(errors="replace")
  except (OSError, subprocess.CalledProcessError):
    return False

def kill(sock):
  """The slot's worker killed, its socket removed: the next model starts a new one."""
  pid = _pid(sock)
  if pid and _isWorker(pid):
    try:
      os.kill(pid, signal.SIGKILL)
    except OSError:
      pass
  for f in (sock, sock + ".pid"):
    try:
      os.remove(f)
    except OSError:
      pass

def socketDirectory(directory):
  """Where the sockets of the workers of `directory` are: a Unix socket's path is at most about
  100 characters, which a job's own directory often is not.

  The directory is this user's alone (mode 0700): only processes of this user can connect to a
  worker or listen in its place. One that exists already is used if it is a directory of this user
  that no one else can write to (one made by an earlier run with mode 0755 is closed to 0700);
  otherwise (a link, another owner, writable by others) Unavailable, and the model runs in a
  process of its own."""
  d = os.path.join(tempfile.gettempdir(), "omjlw-" + hashlib.sha1(os.path.abspath(directory).encode()).hexdigest()[:12])
  try:
    os.mkdir(d, 0o700)
  except FileExistsError:
    pass
  st = os.lstat(d)
  mode = stat.S_IMODE(st.st_mode)
  if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.getuid() or mode & 0o022:
    raise Unavailable("the socket directory %s is not this user's alone (mode %o, owner %d)" % (d, mode, st.st_uid))
  if mode & 0o077:
    os.chmod(d, 0o700)
  return d

#: A slot whose worker did not start is not tried again for this long: every model would wait
#: the start's timeout before it runs in a process of its own.
BROKEN_SECONDS = 600

def _start(command, sock, logFile, env, startTimeout):
  broken = sock[:-len(".sock")] + ".broken"
  try:
    if time.time() - os.path.getmtime(broken) < BROKEN_SECONDS:
      raise Unavailable("the worker of this slot did not start %d s ago (%s)" % (time.time() - os.path.getmtime(broken), logFile))
  except OSError:
    pass
  kill(sock)
  env = dict(env)
  env.pop("OMLT_JOB", None)
  # Through a shell that leaves at once: the worker is no child of this process (it would stay a
  # zombie of it after it ends), and no descendant test.py's timeout kills with the model.
  with open(logFile, "a") as log:
    subprocess.Popen(["/bin/sh", "-c", '"$@" &', "sh"] + command + [sock], stdout=log, stderr=subprocess.STDOUT,
                     stdin=subprocess.DEVNULL, env=env, start_new_session=True, cwd=os.path.dirname(sock)).wait()
  deadline = time.monotonic() + startTimeout
  while time.monotonic() < deadline:
    s = _connect(sock)
    if s:
      return s
    time.sleep(0.02)
  kill(sock)
  with open(broken, "w") as fp:
    fp.write("%s\n" % logFile)
  raise Unavailable("the worker did not start within %d s (%s)" % (startTimeout, logFile))

def _key(sock):
  try:
    with open(sock + ".key") as fp:
      return fp.read()
  except OSError:
    return None

#: What a model's .sim file may hold while its worker writes to it, as a process of its own's
#: (head -c 1048576), with room for the lines before.
LOG_LIMIT = 1048576 + 4096

def _capLog(log):
  """The model's log cut to LOG_LIMIT. The worker appends to it (O_APPEND), so it goes on at the
  end of what is left."""
  try:
    if log and os.path.getsize(log) > LOG_LIMIT:
      os.truncate(log, LOG_LIMIT)
  except OSError:
    pass

def _request(s, sock, message, timeout):
  """The reply of the worker connected by `s` to `message`. Raises Failed (the worker is killed).
  While it waits, the model's log is kept within LOG_LIMIT (checked every second)."""
  deadline = time.monotonic() + timeout
  try:
    s.settimeout(timeout)
    s.sendall((json.dumps(message) + "\n").encode())
    data = b""
    while not data.endswith(b"\n"):
      left = deadline - time.monotonic()
      if left <= 0:
        raise socket.timeout()
      s.settimeout(min(1.0, left))
      try:
        chunk = s.recv(65536)
      except socket.timeout:
        _capLog(message.get("log"))
        continue
      if not chunk:
        break
      data += chunk
  except socket.timeout:
    kill(sock)
    raise Failed("no reply from the worker in %d s" % timeout)
  except OSError as e:
    kill(sock)
    raise Failed("the worker's connection failed: %s" % e)
  finally:
    s.close()
  if not data.endswith(b"\n"):
    kill(sock)
    raise Failed("the worker ended without a reply")
  try:
    reply = json.loads(data.decode())
  except ValueError as e:
    kill(sock)
    raise Failed("the worker's reply is not JSON: %s" % e)
  if reply.get("restart"):
    # it ends by itself and removes its socket; a model sent before that would get no reply
    deadline = time.monotonic() + 10
    while os.path.exists(sock) and time.monotonic() < deadline:
      time.sleep(0.005)
    if os.path.exists(sock):
      kill(sock)
  return reply

def run(directory, command, message, timeout, slots, env, key="", startTimeout=120):
  """The model of `message` run by a worker of `directory`; its reply (a dict with "status").

  command: the worker's command without its socket (julia ... worker.jl --owner=...).
  key: what tells the libraries of the model apart from other models'. A worker has one set of
  libraries loaded, and the tests of a run mix several: the model takes a free slot whose worker
  has its key, else a free slot without a worker and starts one. It does not take another key's
  worker (that worker would be restarted for nearly every model): Unavailable then.
  Raises Failed when the model did not finish in `timeout` seconds or the worker died (it is
  killed then), Unavailable when no slot can take the model or no worker starts."""
  os.makedirs(directory, exist_ok=True)
  sockets = socketDirectory(directory)
  # first the slots whose worker has the key, then those without a worker
  for own in (True, False):
    for k in range(slots):
      sock = os.path.join(sockets, "slot-%d.sock" % k)
      if own != (_key(sock) == key and os.path.exists(sock)):
        continue
      lock = open(os.path.join(directory, "slot-%d.lock" % k), "w")
      try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
      except OSError:
        lock.close()
        continue
      try:
        for attempt in range(2):
          s = _connect(sock)
          if s is not None and _key(sock) != key:
            # another model's worker came to this slot before the lock was taken
            s.close()
            break
          if s is None:
            if own and attempt == 0:
              # its worker is gone: its socket removed, so that the second pass starts one here
              kill(sock)
              break
            with open(sock + ".key", "w") as fp:
              fp.write(key)
            s = _start(command, sock, os.path.join(directory, "slot-%d.log" % k), env, startTimeout)
          reply = _request(s, sock, message, timeout)
          if not reply.get("retry"):
            return reply
        else:
          raise Unavailable("the worker asked for a new process twice")
      finally:
        lock.close()
  raise Unavailable("no free worker for these libraries in %d slots" % slots)
