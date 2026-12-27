#= A Julia process that stays between models (omjlbackend only): testmodel.py sends it one model at a
   time over a Unix socket (workerclient.py) instead of starting simulate.jl for each.

     julia --project=<dir>/environment omjlbackend/worker.jl [--owner=<pid>] [--idle=<s>] [--max-models=<n>]
           [--max-rss-mb=<n>] [--max-vsize-mb=<n>] <socket>

   What a model's own process did, it does per request: the working directory, the environment, and
   what it prints (omc's messages too) into the model's .sim file. The libraries are loaded once.
   After each model it drops what OMBackend.jl kept of it and collects. The process still grows with
   every model (most of it outside Julia's heap: omc keeps memory for every instantiation), so it ends
   (and the next request starts a new one) when its memory passes a limit or it has run --max-models. It also ends when it has been idle for --idle
   seconds, when the process that owns the run (--owner, test.py) is gone, and when a request asks
   for other libraries than it has loaded. =#

const STARTED = time_ns() / 1e9

import JSON, Logging, OMBackend, OMCompiler, Sockets
import OMJLBackendHarness
using OMJLBackendHarness: PhaseFailed, Run, seconds

function option(name::String, default::T)::T where {T}
  for a in ARGS
    local m = match(Regex("^--" * name * "=(.*)\$"), a)
    m === nothing || return T <: AbstractString ? T(m[1]) : parse(T, m[1])
  end
  return default
end

const SOCKET = only(filter(a -> !startswith(a, "--"), ARGS))
const OWNER = option("owner", 0)
const IDLE = option("idle", 120.0)
const MAX_MODELS = option("max-models", 500)
const MAX_RSS_MB = option("max-rss-mb", 3000.0)
const MAX_VSIZE_MB = option("max-vsize-mb", Inf)

#= Resident and virtual memory of this process in MB (0.0 where it cannot be read). The resident
   size after the collection is what the next model starts from; the virtual size is what `ulimit
   -v` of the run counts. =#
function memoryMB()::Tuple{Float64, Float64}
  if isfile("/proc/self/statm")
    local fields = split(read("/proc/self/statm", String))
    local page = ccall(:getpagesize, Cint, ()) / 1048576
    return (parse(Float64, fields[2]) * page, parse(Float64, fields[1]) * page)
  end
  try
    local fields = split(read(`ps -o rss=,vsz= -p $(getpid())`, String))
    #= macOS reserves address space freely: its virtual size is not a measure =#
    return (parse(Float64, fields[1]) / 1024, 0.0)
  catch
    return (0.0, 0.0)
  end
end

ownerAlive()::Bool = OWNER == 0 || ccall(:kill, Cint, (Cint, Cint), OWNER, 0) == 0

#= What the libraries of this process are: a request with others gets a new process (the classes
   omc has loaded are not unloaded). =#
const LOADED = Ref{Any}(nothing)
const PACKAGES = Ref{Any}(nothing)

libraryKey(req)::Any = (req["omhome"], req["modelicaPath"], String.(req["loadFiles"]), String.(req["commands"]))

struct OtherLibraries <: Exception end

#= Set where the process is not to take another model: the libraries did not load whole (omc keeps
   what did load), or a model ran out of memory or stack in it. =#
const BROKEN = Ref{String}("")

#= run.jl's runModel with the libraries loaded once (no --coldhot here: that is a model's own process) =#
function runModelWarm(r::Run)
  local req = r.request
  local H = OMJLBackendHarness
  local key = libraryKey(req)
  (LOADED[] === nothing || LOADED[] == key) || throw(OtherLibraries())
  H.phase(r, "parsing") do
    if LOADED[] === nothing
      try
        H.startOMC(req["omhome"])
        H.evaluate("setModelicaPath(\"$(escape_string(req["modelicaPath"]))\")")
        for f in req["loadFiles"]
          H.evaluate("loadFile(\"$(escape_string(f))\", uses=false)") == "true" || error("Failed to load $f")
        end
        isempty(req["loadFiles"]) || H.checkLoaded(r)
        PACKAGES[] = get(r.stats, "packages", nothing)
        for cmd in req["commands"]
          H.evaluate(cmd)
        end
      catch
        BROKEN[] = "the libraries did not load"
        rethrow()
      end
      LOADED[] = key
    else
      PACKAGES[] === nothing || (r.stats["packages"] = PACKAGES[])
    end
    haskey(req, "simulationOptions") && H.readExperiment(r)
  end
  local sol = H.translateAndSimulate(r)
  if !isempty(req["resultFile"])
    H.phase(() -> H.writeResult(r, sol, req["resultFile"], String.(req["variables"])), r, "result")
  end
  return nothing
end

#= One request: {"request": <file>, "log": <.sim file>, "cwd": <dir>, "env": {name: value}}. The
   reply: "status" 0 (simulated) or 1 (failed, as simulate.jl's exit code), and "restart" with the
   reason where this process ends after it. =#
function handle(message::AbstractDict, models::Int)::Dict{String, Any}
  local started = seconds()
  local status = 1
  local other = false
  open(message["log"], "a") do io
    redirect_stdio(stdout = io, stderr = io) do
      Logging.with_logger(Logging.ConsoleLogger(stdout, Logging.Warn)) do
        cd(message["cwd"]) do
          withenv((String(k) => String(v) for (k, v) in message["env"])...) do
            try
              runModelWarm(Run(message["request"], started))
              status = 0
            catch e
              if e isa OtherLibraries
                other = true
              elseif e isa PhaseFailed
                (occursin("OutOfMemoryError", e.message) || occursin("StackOverflowError", e.message)) &&
                  (BROKEN[] = "out of memory or stack in " * e.phase)
              else
                println("Failed: ", sprint(showerror, e))
                Base.show_backtrace(stdout, catch_backtrace())
                println()
              end
            end
          end
        end
      end
      flush(stdout); flush(stderr)
      #= what omc and C libraries still buffer belongs to this model's file too =#
      Libc.flush_cstdio()
    end
  end
  #= nothing of the model kept: its builds, generated code, compiled Modelica functions, tables =#
  #= a model's result stands, but a process that could not drop what it kept takes no other model =#
  try
    OMBackend.clearCaches!()
  catch e
    @warn "clearCaches! failed" exception = e
    isempty(BROKEN[]) && (BROKEN[] = "clearCaches! failed")
  end
  GC.gc()
  local (rss, vsize) = memoryMB()
  local reply = Dict{String, Any}("status" => status, "models" => models, "rssMB" => round(rss; digits = 1),
                                  "vsizeMB" => round(vsize; digits = 1), "seconds" => round(seconds() - started; digits = 3))
  if other
    reply["restart"] = "other libraries"
    reply["retry"] = true
  elseif !isempty(BROKEN[])
    reply["restart"] = BROKEN[]
  elseif models >= MAX_MODELS
    reply["restart"] = "$(models) models"
  elseif rss > MAX_RSS_MB
    reply["restart"] = "resident memory $(round(Int, rss)) MB over $(round(Int, MAX_RSS_MB)) MB"
  elseif vsize > MAX_VSIZE_MB
    reply["restart"] = "virtual memory $(round(Int, vsize)) MB over $(round(Int, MAX_VSIZE_MB)) MB"
  end
  return reply
end

function serve()
  ispath(SOCKET) && rm(SOCKET)
  local server = Sockets.listen(SOCKET)
  write(SOCKET * ".pid", string(getpid()))
  println("worker ", getpid(), " listening on ", SOCKET, " after ", round(seconds() - STARTED; digits = 2), " s")
  flush(stdout)
  local models = 0
  local reason = "idle"
  try
    while true
      #= accept ends when the server is closed: after IDLE seconds, or when the owner is gone =#
      local lastUse = seconds()
      local watch = Timer(1.0; interval = 1.0) do _
        (seconds() - lastUse > IDLE || !ownerAlive()) && close(server)
      end
      local conn = try
        Sockets.accept(server)
      catch
        nothing
      finally
        close(watch)
      end
      if conn === nothing
        ownerAlive() || (reason = "owner gone")
        break
      end
      local line = readline(conn)
      if isempty(line)
        close(conn)
        continue
      end
      models += 1
      local reply = try
        handle(JSON.parse(line), models)
      catch e
        Dict{String, Any}("status" => 1, "restart" => "worker error: " * first(sprint(showerror, e), 500))
      end
      println(reply)
      flush(stdout)
      try
        println(conn, JSON.json(reply))
        close(conn)
      catch
      end
      if haskey(reply, "restart")
        reason = reply["restart"]
        break
      end
    end
  finally
    close(server)
    #= only its own: a worker that was slow to start may have been replaced in its slot =#
    if (try strip(read(SOCKET * ".pid", String)) catch; "" end) == string(getpid())
      rm(SOCKET; force = true)
      rm(SOCKET * ".pid"; force = true)
    end
  end
  println("worker ", getpid(), " ends: ", reason, ", ", models, " models")
end

Logging.global_logger(Logging.ConsoleLogger(stdout, Logging.Warn))
serve()
