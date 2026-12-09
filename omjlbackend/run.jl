#= Translates and simulates one model with OMBackend.jl: omc's frontend instantiates it inside
   Julia and OMCompiler.jl lowers the flat model to OMBackend's OMJLIR. What simulate.jl runs for
   each model, and workload.jl for the models the sysimage is compiled with. =#

import JSON, Logging, OMBackend, OMCompiler, SciMLBase

#= Seconds on a monotonic clock: time() is the wall clock, which the system may set back in the
   middle of a phase. =#
seconds()::Float64 = time_ns() / 1e9

struct PhaseFailed <: Exception
  phase::String
  message::String
end

struct Run
  request::Any
  stats::Dict{String, Any}
  started::Float64
end

Run(requestFile::String, started::Float64) =
  Run(JSON.parsefile(requestFile), Dict{String, Any}("startup" => seconds() - started, "startedAt" => Dict{String, Float64}()), started)

function saveStats(r::Run)
  local tmp = r.request["statsFile"] * ".tmp"
  write(tmp, JSON.json(r.stats))
  mv(tmp, r.request["statsFile"]; force = true)
end

#= The statistics file is rewritten after every phase, so a run that is killed still says
   how far it came. A phase run twice (the second try with omc scalarizing) has both times. =#
function phase(f::Function, r::Run, name::String)
  local started = seconds()
  r.stats["running"] = name
  r.stats["startedAt"][name] = started - r.started
  saveStats(r)
  local result = try
    f()
  catch e
    r.stats[name] = get(r.stats, name, 0.0) + (seconds() - started)
    r.stats["failed"] = name
    delete!(r.stats, "running")
    saveStats(r)
    local message = sprint(showerror, e)
    println("Failed in ", name, ": ", message)
    Base.show_backtrace(stdout, catch_backtrace())
    println()
    throw(PhaseFailed(name, message))
  end
  r.stats[name] = get(r.stats, name, 0.0) + (seconds() - started)
  delete!(r.stats, "running")
  saveStats(r)
  return result
end

function evaluate(cmd::String)::String
  local res = OMCompiler.evaluate(cmd)
  local err = OMCompiler.evaluate("getErrorString()")
  println(cmd, " => ", strip(res), isempty(strip(err, ['\n', '"'])) ? "" : "\n" * err)
  return strip(res)
end

const OMC_STARTED = Ref(false)

function startOMC(omhome::String)
  OMC_STARTED[] && return
  OMCompiler.init(omhome = omhome)
  OMC_STARTED[] = true
end

#= Values at every point the solver saved; a parameter's is constant. OMBackend names the
   derivative of x $DER_x. =#
function savedValues(sol, name::String)::Union{Nothing, Vector{Float64}}
  name == "time" && return Float64.(sol.t)
  local vals = solverValues(sol, name)
  if vals === nothing && startswith(name, "der(") && endswith(name, ")")
    vals = solverValues(sol, "\$DER_" * name[5:end-1])
  end
  vals === nothing || return vals
  local p = try
    sol.ps[OMBackend.canonicalSymbol(name)]
  catch
    nothing
  end
  return p isa Real ? fill(Float64(p), length(sol.t)) : nothing
end

function solverValues(sol, name::String)::Union{Nothing, Vector{Float64}}
  local vals = Logging.with_logger(Logging.NullLogger()) do
    try
      OMBackend.variableValues(sol, name)
    catch
      nothing
    end
  end
  return vals isa AbstractVector{<:Real} ? Float64.(vals) : nothing
end

#= Values at times between the saved points, from the solver's interpolation where it
   has one for that name, else linear. =#
function interpolatedValues(sol, name::String, saved::Vector{Float64}, ts::Vector{Float64})::Vector{Float64}
  name == "time" && return ts
  local dense = try
    Float64.(sol(ts; idxs = OMBackend.canonicalSymbol(name)).u)
  catch
    nothing
  end
  dense === nothing || return dense
  return [linear(sol.t, saved, t) for t in ts]
end

function linear(t::AbstractVector, v::Vector{Float64}, x::Float64)::Float64
  local i = clamp(searchsortedlast(t, x), 1, length(t) - 1)
  t[i + 1] == t[i] && return v[i + 1]
  return v[i] + (v[i + 1] - v[i]) * (x - t[i]) / (t[i + 1] - t[i])
end

csvName(name::String) = "\"" * replace(name, "\"" => "\"\"") * "\""

#= The solver's points and the experiment's output grid, events kept as two rows. =#
function writeResult(r::Run, sol, file::String, names::Vector{String})
  local t0, t1 = Float64(r.request["startTime"]), Float64(r.request["stopTime"])
  local n = max(Int(r.request["numberOfIntervals"]), 1)
  local saved = Set(sol.t)
  local grid = Float64[t for t in range(t0, t1; length = n + 1) if !(t in saved)]
  local order = sortperm(vcat(Float64.(sol.t), grid); alg = MergeSort)
  local columns = Vector{Float64}[]
  local written = String[]
  for name in names
    local s = savedValues(sol, name)
    if s === nothing
      println("No values for ", name)
      continue
    end
    push!(columns, vcat(s, interpolatedValues(sol, name, s, grid))[order])
    push!(written, name)
  end
  open(file, "w") do io
    println(io, join(csvName.(written), ","))
    for row in eachindex(order)
      println(io, join((repr(c[row]) for c in columns), ","))
    end
  end
  r.stats["variables"] = length(written)
end

#= The reference signals as OMBackend's observedFilter: the variables it matches stay through
   OMBackend's eliminations (a protected variable no equation reads, an alias of an array's
   element: without a filter, OMBackend drops both) and can be read from the solution; the
   observations it does not match are dropped, as the C target's variableFilter does. One anchored
   pattern per name, on OMBackend's identifier: a dot may be an underscore (a_b), the subscripts
   [1,2], [1][2] or none (an array kept whole), so the elements of one array share a pattern.
   der(x) keeps x, whose derivative is the state's. No filter without names, or with more than
   MAX_OBSERVED patterns, where matching every variable against each would cost more than it saves. =#
const MAX_OBSERVED = 5000

function observedFilter(names::Vector{String})::Union{Nothing, Vector{String}}
  local patterns = unique(String[signalPattern(startswith(n, "der(") && endswith(n, ")") ? n[5:end-1] : n)
                                 for n in names if n != "time"])
  (isempty(patterns) || length(patterns) > MAX_OBSERVED) && return nothing
  return patterns
end

function signalPattern(name::String)::String
  local io = IOBuffer()
  local depth = 0
  local subscripts = false
  print(io, "^")
  for c in name
    if c == '['
      depth == 0 && !subscripts && print(io, "(\\[[^\\]]*\\])*")
      depth += 1
      subscripts = true
      continue
    elseif c == ']'
      depth -= 1
      continue
    end
    depth > 0 && continue
    subscripts = false
    if c == '.'
      print(io, "[._]")
    elseif c in "\\^\$|?*+(){}"
      print(io, '\\', c)
    else
      print(io, c)
    end
  end
  print(io, "\$")
  return String(take!(io))
end

#= Instantiates, translates and simulates the model, the classes loaded. omc keeps its arrays
   (scalarize = false: omc's debug flags -nfScalarize and vectorizeBindings, those of its new
   backend), so OMBackend gets array variables and equations instead of rolling scalars back into
   arrays. translate (the lowering, OMBackend's passes and its code generation) then gives
   OMBackend's array code, or an error with OMBackend's reasons where no array route takes the
   model. Such a model, or one omc cannot instantiate with its arrays kept, is instantiated again
   with omc scalarizing; translate gives the array code where OMBackend rolls it up, else the
   scalar code. stats "arrays" says which of the two the model was translated from,
   "arraysFailed" why not the first. `overwriteCache`: simulate builds the problem again rather
   than take the build OMBackend kept of the model. =#
function translateAndSimulate(r::Run; overwriteCache::Bool = false)
  local req = r.request
  local observed = observedFilter(String.(req["variables"]))
  local fm = try
    local kept = phase(() -> instantiate(req["model"]; scalarize = false), r, "frontend")
    phase(() -> OMCompiler.translate(kept; observedFilter = observed), r, "translate")
    r.stats["arrays"] = true
    kept
  catch e
    e isa PhaseFailed || rethrow()
    r.stats["arrays"] = false
    r.stats["arraysFailed"] = e.phase * ": " * first(e.message, 2000)
    delete!(r.stats, "failed")
    println("Translating ", req["model"], " again, instantiated with omc scalarizing its arrays")
    #= the failed translation is not what translate finds of the model =#
    OMBackend.forgetModel(req["model"])
    local scalarized = phase(() -> instantiate(req["model"]; scalarize = true), r, "frontend")
    phase(() -> OMCompiler.translate(scalarized; observedFilter = observed), r, "translate")
    scalarized
  end
  return phase(r, "sim") do
    local s = OMBackend.simulate(fm.name; tspan = (Float64(req["startTime"]), Float64(req["stopTime"])),
                                 reltol = Float64(req["tolerance"]), overwriteCache)
    s isa SciMLBase.AbstractODESolution || error("No result file for a $(typeof(s))")
    println("Solver: ", s.retcode, " at t = ", last(s.t), " after ", length(s.t), " points")
    SciMLBase.successful_retcode(s) || error("The solver stopped: $(s.retcode)")
    s
  end
end

#= OMCompiler.instantiate, and omc's messages of an instantiation that succeeded, which it does not
   read (those of one that failed are in its error): to the .sim file, where testmodel.py finds the
   non-standard Modelica among them as it does in omc's messages for the other targets. =#
function instantiate(model::String; scalarize::Bool)
  local fm = OMCompiler.instantiate(model; scalarize)
  local messages = OMCompiler.errorMessages()
  isempty(messages) || println(join(messages, "\n"))
  return fm
end

const TIMED_PHASES = ("frontend", "translate", "sim")

function runModel(r::Run)
  local req = r.request
  phase(r, "parsing") do
    startOMC(req["omhome"])
    evaluate("setModelicaPath(\"$(escape_string(req["modelicaPath"]))\")")
    for f in req["loadFiles"]
      evaluate("loadFile(\"$(escape_string(f))\", uses=false)") == "true" || error("Failed to load $f")
    end
    for cmd in req["commands"]
      evaluate(cmd)
    end
  end
  local sol = translateAndSimulate(r)
  if !isempty(req["resultFile"])
    phase(() -> writeResult(r, sol, req["resultFile"], String.(req["variables"])), r, "result")
  end
  #= test.py --coldhot: the model once more in this process, with what Julia compiled for the first
     run but nothing OMBackend kept of the model: clearCaches! drops its builds, generated code and
     the Modelica functions it compiled, and simulate builds the problem again (overwriteCache).
     The phase times are the second run's and "cold" has the first's: cold minus hot is what this
     process spent compiling OMBackend, ModelingToolkit and OMCompiler.jl, which a warm process
     (a sysimage, a worker kept between models) would not. The result file is the cold run's. As
     for wasm-jit, a hot run that fails keeps the cold times ("hotFailed" says why). =#
  if get(req, "coldHot", false)
    local cold = Dict{String, Float64}(k => r.stats[k] for k in TIMED_PHASES if haskey(r.stats, k))
    r.stats["cold"] = cold
    foreach(k -> delete!(r.stats, k), TIMED_PHASES)
    sol = nothing
    OMBackend.clearCaches!()
    println("Cold: ", JSON.json(cold), "; translating and simulating again, nothing of the model kept")
    try
      translateAndSimulate(r; overwriteCache = true)
    catch e
      e isa PhaseFailed || rethrow()
      r.stats["hotFailed"] = e.phase * ": " * first(e.message, 2000)
      delete!(r.stats, "failed")
      merge!(r.stats, cold)
      saveStats(r)
    end
  end
end
