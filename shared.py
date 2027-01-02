#!/usr/bin/env python3

import collections, csv, glob, itertools, re, os, shutil, signal, string, subprocess, threading, traceback, zipfile
import simplejson as json
from xml.etree import ElementTree

# Windows has no SIGKILL, and no process group to signal instead; os.kill there
# is TerminateProcess whichever signal it is handed.
SIGKILL = getattr(signal, "SIGKILL", signal.SIGTERM)

# A job is named after the branch it tests, and takes the last part of the name:
# maintenance/v1.27 is stored and published as v1.27. A pull request is the
# exception - pr/16370 keeps the directory it is in, so that the branches
# directory holds branches and the pull requests sit together under one of them.
prBranchRe = re.compile(r"^pr/[0-9]+$")

def resultTable(branch):
  """The results of a job named after this branch: its table and its directory."""
  return branch if prBranchRe.match(branch) else branch.split("/")[-1]

# How long a model may simulate when nothing asks for longer; update-ulimit-exe.py
# derives it, and the exceptions, from the master results.
DEFAULT_ULIMIT_EXE = 240

# The tag omc --warnNonStandardModelica adds to the warning for non-standard Modelica.
nonStandardRe = re.compile(r"\[Non-standard Modelica: --allowNonStandardModelica=(\w+)\]")

def isInvalid(data):
  """Whether a model needed non-standard Modelica or a workaround of the testing."""
  return bool(data.get("nonstandard") or data.get("workarounds"))

simCodeTargetRe = re.compile('--simCodeTarget=([^"\'\\s,;)]+)')

def simCodeTargetFromCommands(target, commands):
  for cmd in commands:
    found = simCodeTargetRe.findall(str(cmd))
    if found:
      target = found[-1]
  return target

def diffSimulationResultsOptions(conf):
  """The named arguments of the diffSimulationResults call that verifies a result."""
  opts = [("relTol", conf["reference_reltol"]), ("relTolDiffMinMax", conf["reference_reltolDiffMinMax"])]
  tube = conf["reference_tube"]
  # Without reference_tolerance, the csv-compare tubes get the default of diffSimulationResults, which is csv-compare's.
  if tube not in ("rectangle", "ellipse"):
    opts.append(("rangeDelta", conf["reference_rangeDelta"]))
  elif "reference_tolerance" in conf:
    opts.append(("rangeDelta", conf["reference_tolerance"]))
  opts.append(("tube", tube))
  return opts

def omJLBackendCommand(julia, directory, *args, memoryLimitKB=None, script="simulate.jl"):
  """omjlbackend/simulate.jl (or `script`: worker.jl) run in the environment omjlbackend/setup.jl
  prepared in that directory.

  memoryLimitKB is the ulimit -v the process runs under: Julia's GC is told to keep its heap
  within 80% of it, as testmodel.py caps omc's GC heap (GC_set_max_heap_size)."""
  sysimage = [f for f in glob.glob(os.path.join(directory, "sysimage.*")) if not f.endswith(".key")]
  heapSizeHint = ["--heap-size-hint=%dK" % int(memoryLimitKB * 0.8)] if memoryLimitKB else []
  return [julia, "--project=%s" % os.path.join(directory, "environment"), "--startup-file=no", "--history-file=no",
          # Never precompile: thousands of parallel processes would queue to write the same depot.
          "--compiled-modules=existing", "--threads=1"] + heapSizeHint + ["--sysimage=%s" % f for f in sysimage] + \
         [os.path.join(os.path.dirname(os.path.abspath(__file__)), "omjlbackend", script)] + list(args)

def omJLBackendEnvironment(directory):
  """JULIA_DEPOT_PATH, and one BLAS thread: test.py runs a model per core, and a BLAS sized for the
  whole machine in each of them oversubscribes it, as omc's -n=1 avoids for the other targets."""
  # The trailing separator keeps Julia's own depots, which hold the precompiled standard library.
  return {"JULIA_DEPOT_PATH": os.path.join(directory, "depot") + os.pathsep,
          "OPENBLAS_NUM_THREADS": "1", "MKL_NUM_THREADS": "1", "OMP_NUM_THREADS": "1"}

def fixData(data,abortSimulationFlag,alarmFlag,overrideDefaults,defaultCustomCommands,extrasimflags,environmentTranslation,environmentSimulation):
  data["configFromFile"] = dict(data)
  for (key,default) in overrideDefaults:
    if key not in data:
      data[key] = default
  try:
    data["runOnceBeforeTesting"] = (data.get("runOnceBeforeTesting") or [])
    data["simCodeTarget"] = data.get("simCodeTarget") or "C"
    data["referenceFileExtension"] = data.get("referenceFileExtension") or "mat"
    data["referenceFileNameDelimiter"] = data.get("referenceFileNameDelimiter") or "."
    data["defaultTolerance"] = float(data.get("defaultTolerance") or 1e-6)
    data["defaultNumberOfIntervals"] = int(data.get("defaultNumberOfIntervals") or 2500)
    data["reference_reltol"] = float(data.get("reference_reltol") or 3e-3)
    data["reference_reltolDiffMinMax"] = float(data.get("reference_reltolDiffMinMax") or 3e-3)
    data["reference_rangeDelta"] = float(data.get("reference_rangeDelta") or 1e-3)
    data["reference_tube"] = data.get("reference_tube") or "rectangle"
    if data["simCodeTarget"]=="Cpp":
      defaultCustomCommands2 = defaultCustomCommands[:]
      defaultCustomCommands2.append('setCommandLineOptions("--simCodeTarget=Cpp")')
    else:
      defaultCustomCommands2 = defaultCustomCommands
    data["customCommands"] = (data.get("customCommands") or defaultCustomCommands2) + (data.get("extraCustomCommands") or [])
    # A --simCodeTarget in the commands (e.g. from --extraflags) is what omc will
    # actually use, so the rest of the testing scripts need to see it
    data["simCodeTarget"] = simCodeTargetFromCommands(data["simCodeTarget"], data["customCommands"])
    data["ulimitOmc"] = int(data.get("ulimitOmc") or 660) # 11 minutes to generate the C-code
    data["ulimitExe"] = int(data.get("ulimitExe") or DEFAULT_ULIMIT_EXE)
    data["ulimitExeModels"] = dict((k,int(v)) for (k,v) in (data.get("ulimitExeModels") or {}).items())
    data["heavyModels"] = dict((k,float(v)) for (k,v) in (data.get("heavyModels") or {}).items())
    data["exclusiveModels"] = dict(data.get("exclusiveModels") or {})
    data["ulimitLoadModel"] = int(data.get("ulimitLoadModel") or 3*60) # 3 minutes to load the files (could take a while if the ssd is doing backup)
    simflags = []
    if data.get("extraSimFlags"):
      simflags.append(data.get("extraSimFlags"))
    if extrasimflags:
      simflags.append(extrasimflags)
    data["extraSimFlags"] = " ".join(simflags) # no extra sim flags
    if data.get("environmentSimulation"):
      data["environmentSimulation"] = data.get("environmentSimulation") + environmentSimulation
    else:
      data["environmentSimulation"] = environmentSimulation
    if data.get("environmentTranslation"):
      data["environmentTranslation"] = data.get("environmentTranslation") + environmentTranslation
    else:
      data["environmentTranslation"] = environmentTranslation
    data["libraryVersion"] = data.get("libraryVersion") or "default"
    data["libraryVersionLatestInPackageManager"] = data.get("libraryVersionLatestInPackageManager") or False
    data["libraryVersionExactMatch"] = data.get("libraryVersionExactMatch") or False
    data["alarmFlag"] = data.get("alarmFlag") or (alarmFlag if data["simCodeTarget"] in ("C","C+Rust","cranelift","C.new","llvm","llvm-O3","wasm-jit") else "")
    data["abortSlowSimulation"] = data.get("abortSlowSimulation") or (abortSimulationFlag if data["simCodeTarget"] in ("C","C+Rust","cranelift","C.new","llvm","llvm-O3","wasm-jit") else "")
    data["simFlags"] = simulationFlags(data, data["ulimitExe"])
    if "changeHash" in data: # Force rebuilding the library due to change in the testing script
      data["changeHash"] = data["changeHash"]
    return (data["library"],data)
  except:
    print("Failed to fix data for: %s with extra args: %s" % (str(data),str((abortSimulationFlag,alarmFlag,defaultCustomCommands))))
    raise

# What a wasm-jit run gives every model
HEAVY_ULIMIT_MEMORY = 16*1024*1024

def alarmGrace(timeout):
  """How long omc keeps running past its own alarm before it kills itself.

  Mirrors SystemImpl__alarm. Waiting it out is what lets a timed-out command
  report the phases it did complete.
  """
  return min(60, max(5, timeout // 10))

def modelUlimitExe(conf, modelName):
  """How long that model may simulate: what its library allows, unless the model
  is one of the few named in ulimitExeModels."""
  return conf["ulimitExeModels"].get(modelName) or conf["ulimitExe"]

def defaultHeavyJobs(ram):
  """One heavy model for each 32 GB of RAM, so that the heavy ones together may
  use half of it. Rounded, because a machine reports a little less than it has."""
  return max(1, round(ram / (2*HEAVY_ULIMIT_MEMORY*1024)))

def modelUlimitMemory(conf, modelName):
  """The virtual memory in kB that model may use: what its library allows, and
  at least HEAVY_ULIMIT_MEMORY for a heavy model."""
  if isHeavyModel(conf, modelName):
    return max(conf["ulimitMemory"], HEAVY_ULIMIT_MEMORY)
  return conf["ulimitMemory"]

def runCapped(jobs, jobClass, run, workers, caps, progress=None):
  """Run the jobs over that many worker threads, at most caps[c] of the jobs
  jobClass puts in class c at a time. A job of class None is not capped.

  One queue per class, so that a cap costs only what it limits and not machine
  time: a worker that may not start a capped job takes the next uncapped one
  rather than wait for a slot, and waits only when capped jobs are all that is
  left. The first caps[c] workers start the class c jobs as soon as there is a
  slot, so that they are not all left for the end.
  """
  queues = dict((c, collections.deque()) for c in caps)
  queues[None] = collections.deque()
  for job in jobs:
    queues[jobClass(job)].append(job)
  total = sum(len(q) for q in queues.values())
  cond = threading.Condition()
  running = dict.fromkeys(caps, 0)
  state = {"done": 0}

  def take(preferred):
    with cond:
      while True:
        for c in sorted(caps, key=lambda c: c != preferred):
          if queues[c] and running[c] < caps[c] and (c == preferred or not queues[None]):
            running[c] += 1
            return (queues[c].popleft(), c)
        if queues[None]:
          return (queues[None].popleft(), None)
        if not any(queues[c] for c in caps):
          return (None, None)
        cond.wait()

  def worker(preferred):
    while True:
      (job, c) = take(preferred)
      if job is None:
        return
      try:
        run(job)
      except Exception:
        # Losing the worker would leave its share of the queue untested.
        traceback.print_exc()
      finally:
        with cond:
          if c is not None:
            running[c] -= 1
          state["done"] += 1
          done = state["done"]
          cond.notify_all()
        if progress is not None:
          progress(done, total)

  preferences = [c for c in caps for _ in range(caps[c])]
  threads = [threading.Thread(target=worker, args=(preferences[i] if i < len(preferences) else None,), daemon=True)
             for i in range(workers)]
  for thread in threads:
    thread.start()
  for thread in threads:
    thread.join()
  return total

def isHeavyModel(conf, modelName):
  """Whether that model is one of the few needing gigabytes, of which only so
  many run at a time."""
  return modelName in conf["heavyModels"]

def isExclusiveModel(conf, modelName):
  """Whether that model uses a fixed port or other named resource that another
  model may use too, so that it has to run on its own."""
  return modelName in conf["exclusiveModels"]

def simulationFlags(conf, ulimitExe):
  """The flags a simulation allowed that many seconds is run with."""
  if conf["alarmFlag"] == "":
    return "%s %s" % (conf["abortSlowSimulation"],conf["extraSimFlags"])
  return "%s %s=%d %s" % (conf["abortSlowSimulation"],conf["alarmFlag"],ulimitExe,conf["extraSimFlags"])

def readConfig(c,abortSimulationFlag="",alarmFlag="",overrideDefaults=[],defaultCustomCommands=[],extrasimflags="",environmentTranslation=[],environmentSimulation=[]):
  return [fixData(data,abortSimulationFlag,alarmFlag,overrideDefaults,defaultCustomCommands,extrasimflags,environmentTranslation,environmentSimulation) for data in json.load(open(c))]

def libname(library, conf):
  if "libraryVersionNameForTests" in conf:
    return library+"_"+conf["libraryVersionNameForTests"] if conf["libraryVersionNameForTests"] else library
  return library+("_"+conf["libraryVersion"] if conf["libraryVersion"]!="default" else "")+(("_" + conf["configExtraName"]) if "configExtraName" in conf else "")

# What the reports of a data reconciliation run call the simulation phase: the
# executable of such a run computes the reconciliation of the extracted model.
DR_SIMULATION_LABEL = "Reconciliation computation"
# The part omc does before it, in its back end: extracting the model to reconcile.
DR_EXTRACTION_LABEL = "Reconciliation extraction"

# A model the run no longer found in its library; the reports ask for >= 0.
DELETED_PHASE = -1

def finalphaseName(finalphase):
  if finalphase == DELETED_PHASE:
    return "Removed"
  return ("Failed","FrontEnd","BackEnd","SimCode","Templates","Compile","Simulate","Verify")[finalphase]

def getReferenceFileName(conf):
  referenceFile=""
  if "referenceFiles" in conf:
    modelName = conf["modelName"]
    if "referenceFileNameExtraName" in conf:
      if conf["referenceFileNameExtraName"] == "$ClassName":
        modelName += "."+(modelName.split(".")[-1])
      else:
        modelName += "."+conf["referenceFileNameExtraName"]
    referenceFile = conf["referenceFiles"]+"/"+modelName.replace(".",conf["referenceFileNameDelimiter"])+(conf.get("referenceFinalDot") or ".")+conf["referenceFileExtension"]
    if not os.path.exists(referenceFile) and not os.path.isdir(referenceFile):
      if conf.get("allReferenceFilesExist"):
        raise Exception("Missing reference file %s for config %s" % (referenceFile,conf))
      else:
        referenceFile=""
  return referenceFile

# What Dymola writes to a result file besides the model: run statistics, the
# dummy state of a model without states, and package constants.
dymolaOnlyVariableRe = re.compile(r"CPUtime|EventCounter|Time|_derdummy|_dummy|(?:NonlinearSystems|_GlobalScope)\..*")

def isDymolaOnlyVariable(name):
  return dymolaOnlyVariableRe.fullmatch(name) is not None

def openmodelicaStyleName(name):
  """The name as readSimulationResultVars(openmodelicaStyle=true) gives it: der(a.b) for a.der(b), no spaces."""
  i = name.find("der(")
  if i > 0:
    name = "der(" + name[:i] + name[i+4:]
  return name.replace(" ", "")

def joinSplitNames(fields):
  """Join the fields that a comma inside [] or () split apart: a[1 and 2] are a[1,2]."""
  names = []
  depth = 0
  for field in fields:
    if depth > 0:
      names[-1] += "," + field
    else:
      names.append(field)
    depth += field.count("[") + field.count("(") - field.count("]") - field.count(")")
  return names

def quoteCsvHeader(inFile, outFile):
  """A copy of a CSV file whose header has the names in quotes, for a header such as time,a[1,2]."""
  with open(inFile, newline="") as fin, open(outFile, "w", newline="") as fout:
    header = fin.readline()
    newline = "\r\n" if header.endswith("\r\n") else "\n"
    names = joinSplitNames(next(csv.reader([header])))
    csv.writer(fout, quoting=csv.QUOTE_ALL, lineterminator=newline).writerow(names)
    shutil.copyfileobj(fin, fout)

# The values of referenceFilePreprocessor in a configuration.
referenceFilePreprocessors = {"quoteCsvHeader": quoteCsvHeader}

# A subscript of a result variable: the [1] of a[1], the [3,7] of a[3,7].
arraySubscriptRe = re.compile(r"\[[0-9]+(?:,[0-9]+)*\]")
# Stands in for a subscript while the rest of the name is escaped. No Modelica
# name contains it.
subscriptPlaceholder = "\x00"

# How many alternations we are willing to hand the runtime. Its regcomp builds a
# state machine that grows with the square of the number of branches - 1000
# branches cost it 30 MB, 2000 cost 120 MB and 10000 cost 2.5 GB - so a filter
# with more than this is dropped rather than compiled.
MAX_VARIABLE_FILTER_BRANCHES = 2000

def variableFilterOf(variables):
  """The variableFilter that keeps these result variables.

  The names go in as the reference file writes them - a[1,2], der(x) - and come
  out as one regex branch each, except that all the elements of an array share a
  single branch: a reference file lists every element separately, so a model with
  a 280x280 parameter array would otherwise give a filter of 78400 branches.
  That branch also matches the elements the reference file leaves out, which
  costs a few columns in the result file and nothing else.

  A model with more distinct variables than regcomp can afford gets ".*": a
  result file with everything in it, rather than an expensive regex.
  """
  branches = []
  seen = set()
  for v in variables:
    # The subscript is put aside first, so that the escaping below cannot eat the
    # brackets it is recognized by.
    branch = arraySubscriptRe.sub(subscriptPlaceholder, v)
    # (), [] and " are regex metacharacters. Matching them with . rather than
    # escaping them is what this filter has always done; either way it matches
    # the names they appear in.
    for c in '[]()"':
      branch = branch.replace(c, ".")
    branch = branch.replace(subscriptPlaceholder, ".[0-9,]+.")
    if branch not in seen:
      seen.add(branch)
      branches.append(branch)
  if len(branches) > MAX_VARIABLE_FILTER_BRANCHES:
    return ".*"
  return "|".join(branches)

def simulationAcceptsFlag(f, checkOutput=True, cwd=None, isWin=False):
  try:
    os.unlink("HelloWorld_res.mat")
  except OSError:
    pass
  try:
    if isWin:
        subprocess.check_output("HelloWorld.bat %s" % f, shell=True, stderr=subprocess.STDOUT, cwd=cwd)
    else:
        subprocess.check_output("./HelloWorld %s" % f, shell=True, stderr=subprocess.STDOUT, cwd=cwd)

    #if (not os.path.exists("HelloWorld_res.mat")):
    #  print("Result file HelloWorld_res.mat WAS NOT generated running: ./HelloWorld with flags [%s]" % f)
    if (not checkOutput) or os.path.exists("HelloWorld_res.mat"):
      return True
  except subprocess.CalledProcessError as e:
    pass
  return False

def isFMPy(fmisimulator):
  if fmisimulator:
    return 'fmpy' in fmisimulator
  else:
    return False

def fmiSimulatorName(command):
  """The name of the simulator a bare --fmisimulator runs.

  Any of the known names appearing in the command wins; a command that names
  none of them is OMSimulator, which is how --fmisimulator was used before it
  could name its simulator.
  """
  for name in sorted(fmiSimulators(), key=len, reverse=True):
    if name.lower() in command.lower():
      return name
  return "OMSimulator"

def parseFmiSimulators(fmisimulators):
  """The --fmisimulator values as an ordered list of (name, command).

  A value is either "name=command" or just the command, whose name is then
  taken from the command itself.  The name decides which simulator of
  configs/fmi-simulators.json is run and which branch its results go to, see
  branchForSimulator.
  """
  res = []
  for s in fmisimulators or []:
    if not s:
      continue
    name, sep, command = s.partition("=")
    if not sep or "/" in name or " " in name:
      (name, command) = (fmiSimulatorName(s), s)
    res.append((name, command))
  names = [n for (n, _) in res]
  if len(set(names)) != len(names):
    raise Exception("The same FMI simulator name is used twice: %s" % ", ".join(names))
  for name in names:
    if fmiSimulator(name).get("untested"):
      print("Warning: nobody has run %s through the testing yet; if its flags in %s are wrong, "
            "every model will fail to simulate." % (name, FMI_SIMULATORS_FILE))
  return res

# The FMI simulators live in configs/fmi-simulators.json, so that adding one is
# an entry in a file rather than a change to the scripts.  A simulator stores
# its results in the branch of the job with its name appended, except
# OMSimulator, which has always had the plain -fmi table to itself; the mapping
# is keyed by the simulator and not by the order it was given in, so that a job
# running only FMPy still fills v1.27-fmi-fmpy and not v1.27-fmi.
FMI_SIMULATORS_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                   "configs", "fmi-simulators.json")
_fmiSimulators = None

def fmiSimulators(path=None):
  """Everything the testing knows about the FMI simulators."""
  global _fmiSimulators
  if _fmiSimulators is None or path:
    with open(path or FMI_SIMULATORS_FILE) as fin:
      _fmiSimulators = dict((k, v) for (k, v) in json.load(fin).items() if not k.startswith("_"))
  return _fmiSimulators

def fmiSimulator(name):
  """What is known about an FMI simulator, by the name --fmisimulator gave it."""
  known = fmiSimulators()
  if name not in known:
    raise Exception("Unknown FMI simulator %s; known are %s. Adding one is an entry in %s."
                    % (name, ", ".join(sorted(known)), FMI_SIMULATORS_FILE))
  return known[name]

def fmiVersionOfSimulator(name):
  """Which side of a version="2.0+3.0" FMU a simulator runs."""
  return fmiSimulator(name).get("fmiVersion", "2.0")

def withArrayNames(variables):
  """The variables and the arrays they are elements of: a[1,2] gives a[1,2] and a.
  An FMI 3.0 FMU can have a as one variable with dimensions."""
  arrays = [re.sub(r"\[[^\[\]]*\]$", "", v) for v in variables]
  return list(dict.fromkeys(variables + [a for (a, v) in zip(arrays, variables) if a != v]))

def fmi3ArrayShapes(fmu):
  """The dimensions of each array variable in the modelDescription.xml of an FMI 3.0 FMU."""
  with zipfile.ZipFile(fmu) as z:
    root = ElementTree.fromstring(z.read("modelDescription.xml"))
  modelVariables = root.find("ModelVariables")
  variables = list(modelVariables) if modelVariables is not None else []
  starts = dict((v.get("valueReference"), v.get("start")) for v in variables)
  shapes = {}
  for v in variables:
    dims = [d.get("start") or starts.get(d.get("valueReference")) for d in v.findall("Dimension")]
    if dims and all(d and d.isdigit() for d in dims):
      shapes[v.get("name")] = [int(d) for d in dims]
  return shapes

def expandArrayColumns(csvFile, shapes):
  """Give each element of an array its own column, a[1,1] a[1,2] ..., in a CSV
  file that has one column per array variable with the elements separated by
  spaces in row-major order, as FMPy writes it."""
  with open(csvFile, newline="") as f:
    rows = list(csv.reader(f))
  if not rows:
    return
  columns = []
  for name in rows[0]:
    shape = shapes.get(name)
    if shape:
      columns.append(["%s[%s]" % (name, ",".join(str(i+1) for i in idx)) for idx in itertools.product(*[range(n) for n in shape])])
    else:
      columns.append(None)
  if not any(columns):
    return
  header = []
  for (name, elements) in zip(rows[0], columns):
    header += elements or [name]
  out = [header]
  for row in rows[1:]:
    expanded = []
    for (value, elements) in zip(row, columns):
      if elements:
        values = value.split()
        if len(values) != len(elements):
          return
        expanded += values
      else:
        expanded.append(value)
    out.append(expanded)
  with open(csvFile, "w", newline="") as f:
    writer = csv.writer(f, lineterminator="\n")
    writer.writerows(out)

# The FMI 3.0 platform directory of each FMI 2.0 one.
FMI3_PLATFORMS = {"linux32": "x86-linux", "linux64": "x86_64-linux",
                  "win32": "x86-windows", "win64": "x86_64-windows",
                  "darwin64": "x86_64-darwin"}

def fmiSimulatorCommand(name, command, **values):
  """The command line that runs one FMU with one simulator.

  arguments is a template over the values below plus anything the entry defines
  in optionalArguments, which are the flags that have to disappear when there
  is nothing to put in them: OMSimulator crashes on --stepSize=0 rather than
  ignoring it, while FMPy wants --output-interval 0 all the same and therefore
  writes the value straight into its arguments.
  """
  spec = fmiSimulator(name)
  values["simulator"] = command
  for (key, template) in (spec.get("optionalArguments") or {}).items():
    used = [f.split(":")[0].split(".")[0].split("[")[0]
            for (_, f, _, _) in string.Formatter().parse(template) if f]
    values[key] = template.format(**values) if all(values.get(u) for u in used) else ""
  return "%s %s" % (spec.get("command", "{simulator}").format(**values),
                    spec["arguments"].format(**values))

# The ways an exported wasm FMU can be simulated, in configs/wasm-fmu-runners.json.
# The same shape as the FMI simulators above, except that a runner is not a tool
# to invoke: it is a set of simulation flags omc itself is given, since the FMU
# is run inside omc.
WASM_FMU_RUNNERS_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                     "configs", "wasm-fmu-runners.json")
_wasmFmuRunners = None

def wasmFmuRunners(path=None):
  """Everything the testing knows about the wasm FMU runners."""
  global _wasmFmuRunners
  if _wasmFmuRunners is None or path:
    with open(path or WASM_FMU_RUNNERS_FILE) as fin:
      _wasmFmuRunners = dict((k, v) for (k, v) in json.load(fin).items() if not k.startswith("_"))
  return _wasmFmuRunners

def wasmFmuRunner(name):
  known = wasmFmuRunners()
  if name not in known:
    raise Exception("Unknown wasm FMU runner %s; known are %s. Adding one is an entry in %s."
                    % (name, ", ".join(sorted(known)), WASM_FMU_RUNNERS_FILE))
  return known[name]

# The table each --simCodeTarget fills when --target names no other.
targetTables = {"C": "master", "C+Rust": "c-plus-rust", "cranelift": "cranelift",
                "C.new": "c-new", "llvm": "llvm", "llvm-O3": "llvm-O3",
                "wasm-jit": "wasm-jit"}

def parseTargets(specs):
  """The --target values as an ordered list of (simCodeTarget, table): a
  comma-separated list of target or target:table."""
  res = []
  for spec in specs or []:
    for item in spec.split(","):
      item = item.strip()
      if item:
        (name, _, table) = item.partition(":")
        if name not in targetTables:
          raise Exception("Unknown --target %s; known are %s" % (name, ", ".join(targetTables)))
        res.append((name, table or targetTables[name]))
  seen = [n for (n, _) in res]
  if len(set(seen)) != len(seen):
    raise Exception("The same target is named twice: %s" % ", ".join(seen))
  if "wasm-jit" in seen[:-1]:
    raise Exception("--target: wasm-jit must come last, so that the main target of omc builds an executable")
  return res

def targetPrefix(fileName, target, main):
  """The fileNamePrefix omc gives the files of a --simCodeTarget: the first one
  keeps fileName, a further one gets _<target> with what is not [A-Za-z0-9_]
  replaced by _."""
  return fileName if main else "%s_%s" % (fileName, re.sub("[^A-Za-z0-9_]", "_", target))

def parseWasmFmuRunners(names):
  """The --wasmfmu values as an ordered list of (name, simflags)."""
  res = []
  for spec in names or []:
    for name in spec.split(","):
      name = name.strip()
      if name:
        res.append((name, wasmFmuRunner(name).get("simflags") or ""))
  seen = [n for (n, _) in res]
  if len(set(seen)) != len(seen):
    raise Exception("The same wasm FMU runner name is used twice: %s" % ", ".join(seen))
  return res

def branchForWasmFmuRunner(branch, name):
  """Where the results of one wasm FMU runner are stored: --branch, then -<name>."""
  return branch + wasmFmuRunner(name).get("branchSuffix", "-%s" % name)

# The solvers one built model can be run with, in configs/solvers.json. Like the
# wasm FMU runners, a solver is not a tool but a set of simulation flags, so
# cvode, dassl, gbode and ida share one translation and one compilation.
SOLVERS_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                            "configs", "solvers.json")
_solvers = None

def solvers(path=None):
  """Everything the testing knows about the solvers."""
  global _solvers
  if _solvers is None or path:
    with open(path or SOLVERS_FILE) as fin:
      _solvers = dict((k, v) for (k, v) in json.load(fin).items() if not k.startswith("_"))
  return _solvers

def solver(name):
  known = solvers()
  if name not in known:
    raise Exception("Unknown solver %s; known are %s. Adding one is an entry in %s."
                    % (name, ", ".join(sorted(known)), SOLVERS_FILE))
  return known[name]

def parseSolvers(names):
  """The --solver values as an ordered list of (name, simflags)."""
  res = []
  for spec in names or []:
    for name in spec.split(","):
      name = name.strip()
      if name:
        res.append((name, solver(name).get("simflags") or ""))
  seen = [n for (n, _) in res]
  if len(set(seen)) != len(seen):
    raise Exception("The same solver name is used twice: %s" % ", ".join(seen))
  return res

def branchForSolver(branch, name):
  """Where the results of one solver are stored: the table its entry names, as a
  template over the branch of the job and the name of the solver."""
  return (solver(name).get("branch") or "{name}").format(branch=branch, name=name)

def branchForSimulator(branch, name):
  """Where the results of one FMI simulator of a run are stored.

  --branch names the job, v1.27-fmi, and every simulator derives its own from
  it: OMSimulator fills v1.27-fmi, FMPy v1.27-fmi-fmpy, whether they run
  together or on their own.
  """
  return branch + fmiSimulator(name).get("branchSuffix", "-%s" % name)
