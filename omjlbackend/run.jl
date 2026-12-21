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

#= The rows of the result file, as the C target writes them: the experiment's output grid and each
   event's instant twice, its left and its right limit (the two points the solver saved there).
   (t, i): i the saved point of an event's row, 0 for a grid point. Not the solver's other steps: a
   model of many steps would give a file, and an evaluation of its variables, that costs as much
   as its simulation. =#
function resultRows(sol, t0::Float64, t1::Float64, n::Int)::Vector{Tuple{Float64, Int}}
  local ts = sol.t
  local events = Int[i for i in eachindex(ts)
                     if (i > firstindex(ts) && ts[i - 1] == ts[i]) || (i < lastindex(ts) && ts[i + 1] == ts[i])]
  local eventTimes = Set{Float64}(ts[i] for i in events)
  local rows = Tuple{Float64, Int}[(t, 0) for t in range(t0, t1; length = n + 1) if !(t in eventTimes)]
  append!(rows, (Float64(ts[i]), i) for i in events)
  return sort!(rows)
end

"The second of an event's saved points: its right limit."
rightLimit(sol, i::Int)::Bool = i > firstindex(sol.t) && sol.t[i - 1] == sol.t[i]

#= A variable's values at the rows: the solver's interpolation, at an event its left or right limit;
   where that does not know the name, the saved points' values (savedValues), linear between them. =#
function rowValues(sol, name::String, rows::Vector{Tuple{Float64, Int}})::Union{Nothing, Vector{Float64}}
  name == "time" && return Float64[t for (t, _) in rows]
  local values = try
    local sym = OMBackend.canonicalSymbol(name)
    local v = Vector{Float64}(undef, length(rows))
    for (kind, continuity) in ((:grid, :left), (:left, :left), (:right, :right))
      local at = Int[r for (r, (_, i)) in enumerate(rows)
                     if kind === (i == 0 ? :grid : rightLimit(sol, i) ? :right : :left)]
      isempty(at) && continue
      v[at] = Float64.(sol(Float64[rows[r][1] for r in at]; idxs = sym, continuity).u)
    end
    v
  catch
    nothing
  end
  values === nothing || return values
  local saved = savedValues(sol, name)
  saved === nothing && return nothing
  return Float64[i == 0 ? linear(sol.t, saved, t) : saved[i] for (t, i) in rows]
end

function linear(t::AbstractVector, v::Vector{Float64}, x::Float64)::Float64
  local i = clamp(searchsortedlast(t, x), 1, length(t) - 1)
  t[i + 1] == t[i] && return v[i + 1]
  return v[i] + (v[i + 1] - v[i]) * (x - t[i]) / (t[i + 1] - t[i])
end

#= The module of a model OMBackend translated to its array code, nothing for another. =#
function arrayModel(sol)::Union{Nothing, Module}
  local C = OMBackend.CodeGeneration
  (isdefined(C, :ArrayPreserveDE) && isdefined(C.ArrayPreserveDE, :ArrayModelParameters)) || return nothing
  local p = sol.prob.p
  p isa C.ArrayPreserveDE.ArrayModelParameters || return nothing
  local m = p.model
  #= in the latest world: the module is newer than the caller =#
  return all(s -> Base.invokelatest(isdefined, m, s), (:STATE_INDEX, :ALGEBRAIC_INDEX, :DISCRETE_INDEX, :pointValues)) ? m : nothing
end

#= The states, algebraic and discrete variables among `names` at the rows, of a model in OMBackend's
   array code (module `m`): at each row one evaluation of the model's algebraic and discrete values
   (pointValues), where a read of one variable (variableValues, sol(t; idxs)) evaluates all of them.
   By the indices variableValues reads (OMBackend's own, not its API: a model without them is read a
   variable at a time, rowValues). Parameters and der() are not among them. In the latest world: the
   model's module is newer than the caller. =#
function arrayValues(sol, m::Module, names::Vector{String}, rows::Vector{Tuple{Float64, Int}})::Dict{String, Vector{Float64}}
  local p = sol.prob.p
  local found = Dict{String, Vector{Float64}}()
  local index(table, name) = get(table, name, get(table, OMBackend.canonicalName(name), 0))
  local states = Tuple{String, Int}[]
  local algebraics = Tuple{String, Int}[]
  local discretes = Tuple{String, Int}[]
  for name in names
    local k = index(m.STATE_INDEX, name)
    if k > 0
      push!(states, (name, k))
    elseif (k = index(m.ALGEBRAIC_INDEX, name)) > 0
      push!(algebraics, (name, k))
    elseif !isempty(p.dlog) && (k = index(m.DISCRETE_INDEX, name)) > 0
      push!(discretes, (name, k))
    end
  end
  for (name, _) in Iterators.flatten((states, algebraics, discretes))
    found[name] = Vector{Float64}(undef, length(rows))
  end
  local evaluate = !(isempty(algebraics) && isempty(discretes))
  for (r, (t, i)) in enumerate(rows)
    local u = i == 0 ? sol(t) : sol.u[i]
    for (name, k) in states
      found[name][r] = u[k]
    end
    evaluate || continue
    local (a, d) = m.pointValues(u, p, t, i > 0 && rightLimit(sol, i))
    for (name, k) in algebraics
      found[name][r] = a[k]
    end
    for (name, k) in discretes
      found[name][r] = d[k]
    end
  end
  return found
end

csvName(name::String) = "\"" * replace(name, "\"" => "\"\"") * "\""

function writeResult(r::Run, sol, file::String, names::Vector{String})
  local t0, t1 = Float64(r.request["startTime"]), Float64(r.request["stopTime"])
  local rows = resultRows(sol, t0, t1, max(Int(r.request["numberOfIntervals"]), 1))
  local m = arrayModel(sol)
  local batch = m === nothing ? Dict{String, Vector{Float64}}() : Base.invokelatest(arrayValues, sol, m, names, rows)
  local columns = Vector{Float64}[]
  local written = String[]
  for name in names
    local c = haskey(batch, name) ? batch[name] : rowValues(sol, name, rows)
    if c === nothing
      println("No values for ", name)
      continue
    end
    push!(columns, c)
    push!(written, name)
  end
  open(file, "w") do io
    println(io, join(csvName.(written), ","))
    for row in eachindex(rows)
      for (j, c) in enumerate(columns)
        j > 1 && print(io, ',')
        print(io, c[row])
      end
      println(io)
    end
  end
  r.stats["variables"] = length(written)
  r.stats["rows"] = length(rows)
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

#= Each model is simulated once, with the parameters it has: OMBackend (2.3 on, withFixedParameters) may then take a
   parameter as a constant where the translation gains from one (the part of a function call that reads only
   constants and parameters is computed once). An older OMBackend translates as before. =#
const FIXED_PARAMETERS = isdefined(OMBackend, :withFixedParameters)

translateModel(fm, observed) = FIXED_PARAMETERS ?
  OMBackend.withFixedParameters(() -> OMCompiler.translate(fm; observedFilter = observed)) :
  OMCompiler.translate(fm; observedFilter = observed)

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
    phase(() -> translateModel(kept, observed), r, "translate")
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
    phase(() -> translateModel(scalarized, observed), r, "translate")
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

"The elements of an array or tuple omc printed: {a,\"b\"} or (1.0,2.0). Not for nested ones."
function omcElements(text::AbstractString)::Vector{String}
  local inner = strip(text)
  (length(inner) >= 2 && first(inner) in "{(" && last(inner) in "})") || error("Not an array or a tuple: $text")
  inner = strip(inner[2:end-1])
  return isempty(inner) ? String[] : String[strip(strip(e), '"') for e in split(inner, ',')]
end

#= The libraries are loaded here only: testmodel.py's own omc does not load them for this target,
   so what it reads from the loaded classes for the other targets is read here. "packages" of the
   statistics has each top-level class, its version and its file ("Using package" in the .err file);
   the files have to be the ones test.py listed for the library, as testmodel.py checks. =#
function checkLoaded(r::Run)
  local packages = Vector{String}[]
  for class in omcElements(OMCompiler.evaluate("getClassNames()"))
    push!(packages, String[class, strip(strip(OMCompiler.evaluate("getVersion($class)")), '"'),
                           strip(strip(OMCompiler.evaluate("getSourceFile($class)")), '"')])
  end
  r.stats["packages"] = packages
  local expected = sort!(String.(r.request["loadFiles"]))
  local actual = sort!(String[p[3] for p in packages])
  expected == actual || error("Loaded the wrong files. Expected:\n" * join(expected, "\n") * "\nActual:\n" * join(actual, "\n"))
end

#= The model's experiment: the request's "simulationOptions" is the getSimulationOptions call
   (testmodel.py's, with the job's defaults). The request gets its values, the statistics too
   ("experiment"), and the .sim file the lines the other targets' have. =#
function readExperiment(r::Run)
  local cmd = String(r.request["simulationOptions"])
  local res = OMCompiler.evaluate(cmd)
  local values = try
    parse.(Float64, omcElements(res))
  catch
    String[]
  end
  length(values) == 5 || error("$cmd failed: $res\n" * OMCompiler.evaluate("getErrorString()"))
  local experiment = Dict{String, Any}("startTime" => values[1], "stopTime" => values[2], "tolerance" => values[3],
                                       "numberOfIntervals" => round(Int, values[4]), "stepSize" => values[5])
  merge!(r.request, experiment)
  r.stats["experiment"] = experiment
  for k in ("startTime", "stopTime", "tolerance", "numberOfIntervals", "stepSize")
    println(k, "=", experiment[k])
  end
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
    isempty(req["loadFiles"]) || checkLoaded(r)
    for cmd in req["commands"]
      evaluate(cmd)
    end
    haskey(req, "simulationOptions") && readExperiment(r)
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
