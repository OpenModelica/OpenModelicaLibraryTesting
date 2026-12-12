"""The client of omjlbackend/worker.jl: a model sent to a Julia process that stays between models.

Only testmodel.py of an omjlbackend run uses it (runOMJLBackend). A directory of slots, one worker
each: a model takes a free slot (a file lock), starts the slot's worker if none listens, sends its
request and waits for the reply. The worker is started outside the model's own job (no OMLT_JOB,
a session of its own): test.py kills what a finished model left running, and this is meant to stay.
It ends by itself when the run's owner (test.py) is gone or it has been idle."""
import fcntl, hashlib, json, os, signal, socket, subprocess, tempfile, time

class Unavailable(Exception):
  """No worker could take the model: run it in a process of its own."""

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

def kill(sock):
  """The slot's worker killed, its socket removed: the next model starts a new one."""
  pid = _pid(sock)
  if pid:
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
  100 characters, which a job's own directory often is not."""
  d = os.path.join(tempfile.gettempdir(), "omjlw-" + hashlib.sha1(os.path.abspath(directory).encode()).hexdigest()[:12])
  os.makedirs(d, exist_ok=True)
  return d

def _start(command, sock, logFile, env, startTimeout):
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
  raise Unavailable("the worker did not start within %d s (%s)" % (startTimeout, logFile))

def run(directory, command, message, timeout, slots, env, startTimeout=120):
  """The model of `message` run by a worker of `directory`; its reply (a dict with "status").

  command: the worker's command without its socket (julia ... worker.jl --owner=...).
  Raises TimeoutError when the model did not finish in `timeout` seconds or the worker died (it is
  killed then), Unavailable when no slot is free or no worker starts."""
  os.makedirs(directory, exist_ok=True)
  for k in range(slots):
    lock = open(os.path.join(directory, "slot-%d.lock" % k), "w")
    try:
      fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
      lock.close()
      continue
    try:
      sock = os.path.join(socketDirectory(directory), "slot-%d.sock" % k)
      for attempt in range(2):
        s = _connect(sock) or _start(command, sock, os.path.join(directory, "slot-%d.log" % k), env, startTimeout)
        try:
          s.settimeout(timeout)
          s.sendall((json.dumps(message) + "\n").encode())
          data = b""
          while not data.endswith(b"\n"):
            chunk = s.recv(65536)
            if not chunk:
              break
            data += chunk
        except socket.timeout:
          kill(sock)
          raise TimeoutError("no reply from the worker in %d s" % timeout)
        except OSError as e:
          kill(sock)
          raise TimeoutError("the worker's connection failed: %s" % e)
        finally:
          s.close()
        if not data.endswith(b"\n"):
          kill(sock)
          raise TimeoutError("the worker ended without a reply")
        reply = json.loads(data.decode())
        if reply.get("restart"):
          # it ends by itself and removes its socket; a model sent before that would get no reply
          deadline = time.monotonic() + 10
          while os.path.exists(sock) and time.monotonic() < deadline:
            time.sleep(0.005)
          if os.path.exists(sock):
            kill(sock)
        if not reply.get("retry"):
          return reply
      raise Unavailable("the worker asked for a new process twice")
    finally:
      lock.close()
  raise Unavailable("no free worker slot of %d" % slots)
