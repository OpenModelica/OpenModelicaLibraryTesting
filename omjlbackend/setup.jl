#= The Julia environment the omjlbackend target simulates in: OMCompiler.jl from the OpenModelica
   checkout the tested omc was built from, and OMBackend.jl, its dependency, at the newest release
   in the General registry that OMCompiler.jl's [compat] admits. --rev takes a branch, tag or
   commit of OMBackend.jl instead; it has to satisfy that [compat] too.

     JULIA_DEPOT_PATH=<dir>/depot: julia omjlbackend/setup.jl [--rev=<ref>]
         [--omhome=<omc installation> --libraries=<directory>] <dir> <OMCompiler.jl>

   <dir> keeps the environment (environment/) and the depot, so a later run only updates them.
   test.py --omjlbackend=<dir> then runs every model in it.

   With --omhome and --libraries (holding Modelica 4.1.0), it also compiles <dir>/sysimage.so
   from the models of workload.jl. Julia then starts with OMBackend.jl loaded and much of it
   compiled, which every model would pay for otherwise. It is compiled again only when a
   package or the workload changes. =#

const OPTIONS = Dict{String, String}()
const POSITIONAL = String[]
for a in ARGS
  local m = match(r"^--(rev|omhome|libraries)=(.*)$", a)
  m === nothing ? push!(POSITIONAL, a) : (OPTIONS[m[1]] = m[2])
end
if length(POSITIONAL) != 2 || haskey(OPTIONS, "omhome") != haskey(OPTIONS, "libraries")
  println(stderr, "usage: julia omjlbackend/setup.jl [--rev=<ref>] [--omhome=<dir> --libraries=<dir>] <dir> <OMCompiler.jl>")
  exit(2)
end

const DIR = abspath(POSITIONAL[1])
const OMCOMPILER = abspath(POSITIONAL[2])
const DEPOT = joinpath(DIR, "depot")
const ENVIRONMENT = joinpath(DIR, "environment")

mkpath(DEPOT)
if realpath(mkpath(first(DEPOT_PATH))) != realpath(DEPOT)
  println(stderr, "Run with JULIA_DEPOT_PATH=$DEPOT: so that test.py finds what this precompiles")
  exit(2)
end
isfile(joinpath(OMCOMPILER, "Project.toml")) || error("$OMCOMPILER is not the OMCompiler.jl package")

ENV["JULIA_PKG_PRECOMPILE_AUTO"] = "0"
import Libdl, Pkg, SHA

const OMBACKEND_URL = "https://github.com/OpenModelica/OMBackend.jl.git"

"General" in [r.name for r in Pkg.Registry.reachable_registries()] || Pkg.Registry.add("General")
Pkg.Registry.update()

Pkg.activate(ENVIRONMENT)
Pkg.develop(Pkg.PackageSpec(path = OMCOMPILER))
#= OMBackend and SciMLBase are direct dependencies so that run.jl can import them; their versions
   are the ones OMCompiler.jl resolves to. The Manifest is kept between runs, so that only what
   OMCompiler.jl or --rev changes is resolved again: an update of every SciML package would
   compile the sysimage again. =#
Pkg.add(["JSON", "SciMLBase"])
if haskey(OPTIONS, "rev")
  Pkg.add(Pkg.PackageSpec(name = "OMBackend", url = OMBACKEND_URL, rev = OPTIONS["rev"]))
else
  #= back to the registry, from a branch an earlier run tracked =#
  let info = get(Pkg.dependencies(), Base.UUID("9400bd5f-7561-42f6-8760-03756753da50"), nothing)
    info !== nothing && info.is_direct_dep && !info.is_tracking_registry && Pkg.free("OMBackend")
  end
  Pkg.add("OMBackend")
  Pkg.update("OMBackend")
end
#= run.jl as a package (OMJLBackendHarness), for the sysimage to hold its compiled functions =#
Pkg.develop(Pkg.PackageSpec(path = joinpath(@__DIR__, "OMJLBackendHarness")))
Pkg.instantiate()
Pkg.build()
Pkg.precompile(; strict = true)

const SYSIMAGE = joinpath(DIR, "sysimage." * Libdl.dlext)
const SYSIMAGE_KEY = joinpath(DIR, "sysimage.key")

#= What the sysimage is compiled from: the resolved packages (OMBackend's tree hash included),
   the sources of OMCompiler.jl (uncommitted changes included) and the workload. =#
function sysimageKey()::String
  local parts = [string(VERSION), read(joinpath(ENVIRONMENT, "Manifest.toml"), String),
                 readchomp(`git -C $OMCOMPILER rev-parse HEAD:./`), read(`git -C $OMCOMPILER diff HEAD -- .`, String)]
  for f in ("run.jl", "workload.jl", joinpath("OMJLBackendHarness", "Project.toml"),
            joinpath("OMJLBackendHarness", "src", "OMJLBackendHarness.jl"))
    push!(parts, read(joinpath(@__DIR__, f), String))
  end
  return bytes2hex(SHA.sha256(join(parts, "\n")))
end

const JULIA = joinpath(Sys.BINDIR, Base.julia_exename())

const BUILD_SYSIMAGE = """
import PackageCompiler
PackageCompiler.create_sysimage(["OMBackend", "OMCompiler", "JSON", "SciMLBase", "OMJLBackendHarness"]; project = ENV["OMJLBACKEND_ENVIRONMENT"],
                                sysimage_path = ENV["OMJLBACKEND_SYSIMAGE"],
                                precompile_execution_file = ENV["OMJLBACKEND_WORKLOAD"])
"""

function buildSysimage(key::String, omhome::String, libraries::String)
  local compiler = joinpath(DIR, "packagecompiler")
  Pkg.activate(compiler)
  Pkg.add("PackageCompiler")
  local new = joinpath(DIR, "sysimage-new." * Libdl.dlext)
  local cmd = addenv(`$JULIA --startup-file=no --project=$compiler -e $BUILD_SYSIMAGE`,
                     "OMJLBACKEND_ENVIRONMENT" => ENVIRONMENT, "OMJLBACKEND_SYSIMAGE" => new,
                     "OMJLBACKEND_WORKLOAD" => joinpath(@__DIR__, "workload.jl"),
                     "OMJLBACKEND_OMHOME" => abspath(omhome), "OMJLBACKEND_LIBRARIES" => abspath(libraries))
  #= A failure ends the setup. Without the sysimage every model loads and compiles OMBackend.jl
     itself: the job would run several times as long, and its times would not compare with
     those of a run that had one. =#
  if !success(pipeline(cmd; stdout, stderr))
    rm(new; force = true)
    error("Compiling the sysimage failed")
  end
  mv(new, SYSIMAGE; force = true)
  write(SYSIMAGE_KEY, key)
end

const KEY = sysimageKey()
if isfile(SYSIMAGE) && isfile(SYSIMAGE_KEY) && read(SYSIMAGE_KEY, String) == KEY
  println("The sysimage is up to date")
else
  #= test.py would start with it, and an outdated one runs the packages it was compiled from. =#
  rm(SYSIMAGE; force = true)
  rm(SYSIMAGE_KEY; force = true)
  haskey(OPTIONS, "omhome") && buildSysimage(KEY, OPTIONS["omhome"], OPTIONS["libraries"])
end

const SYSIMAGE_FLAGS = isfile(SYSIMAGE) ? ["--sysimage=$SYSIMAGE"] : String[]
run(`$JULIA $SYSIMAGE_FLAGS --startup-file=no --project=$ENVIRONMENT $(joinpath(@__DIR__, "simulate.jl")) --version`)
