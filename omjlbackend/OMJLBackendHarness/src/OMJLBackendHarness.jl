#= run.jl as a package of the environment setup.jl prepares, so that its functions are in the
   sysimage with what the workload compiled of them. Included into Main by simulate.jl they were
   compiled again in every model's process: about a second of each model, half of it in writing
   the result file. =#
module OMJLBackendHarness

include(joinpath(@__DIR__, "..", "..", "run.jl"))

end
