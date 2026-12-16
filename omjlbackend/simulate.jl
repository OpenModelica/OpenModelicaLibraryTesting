#= testmodel.py runs this for every model, in a process of its own:

     julia --project=<dir>/environment omjlbackend/simulate.jl <request>.json

   `--version` prints the versions instead. =#

const STARTED = time_ns() / 1e9   #= seconds(), which run.jl defines =#

#= run.jl, as the package setup.jl put into the environment and the sysimage =#
import Logging, OMBackend, OMCompiler
using OMJLBackendHarness: PhaseFailed, Run, runModel, seconds

#= OMBackend's tree hash tells a commit of a branch (setup.jl --rev) from the release of the same
   version. =#
if ARGS == ["--version"]
  import Pkg
  let info = Pkg.dependencies()[Base.PkgId(OMBackend).uuid]
    println("OMBackend.jl ", info.version,
            info.is_tracking_registry ? "" : " ($(something(info.git_revision, "")) $(first(something(info.tree_hash, ""), 8)))",
            ", OMCompiler.jl ", pkgversion(OMCompiler), ", Julia ", VERSION)
  end
  exit(0)
end

Logging.global_logger(Logging.ConsoleLogger(stdout, Logging.Warn))
println("Loaded Julia and OMBackend.jl in ", round(seconds() - STARTED; digits = 1), " s")

try
  runModel(Run(ARGS[1], STARTED))
catch e
  e isa PhaseFailed || rethrow()
  exit(1)
end
