#= What setup.jl compiles the sysimage with: MSL examples through the same code as every
   tested model. OMJLBACKEND_OMHOME is the omc to use and OMJLBACKEND_LIBRARIES a directory holding
   Modelica 4.1.0. =#

import JSON
using OMJLBackendHarness: OMCompiler, PhaseFailed, Run, checkLoaded, omcElements, readExperiment, runModel, seconds

const MODELS = [
  ("Modelica.Mechanics.Rotational.Examples.First", 1.0, ["time", "damper.phi_rel", "inertia3.phi"]),
  ("Modelica.Electrical.Analog.Examples.Rectifier", 0.1, ["Capacitor1.v", "Inductor2.i"]),
  ("Modelica.Blocks.Examples.PID_Controller", 4.0, ["PI.I.y", "inertia1.w"]),
  ("Modelica.Mechanics.MultiBody.Examples.Elementary.Pendulum", 5.0, ["rev.phi", "rev.w"]),
  ("Modelica.Media.Examples.SimpleLiquidWater", 100.0, ["medium.T"]),
  ("Modelica.Mechanics.Rotational.Examples.CoupledClutches", 1.5, ["J1.w", "clutch1.phi_rel"]),
  ("Modelica.Blocks.Examples.BooleanNetwork1", 10.0, ["and1.u[1]", "and1.u[2]"]),
  ("Modelica.Blocks.Examples.Filter", 0.9, ["CriticalDamping.y", "Bessel.y", "ChebyshevI.y"]),
  ("Modelica.Electrical.Analog.Examples.ChuaCircuit", 5e4, ["L.i", "C1.v", "C2.v"]),
  ("Modelica.Mechanics.MultiBody.Examples.Elementary.DoublePendulum", 3.0, ["revolute1.phi", "revolute2.phi"]),
  ("Modelica.Clocked.Examples.SimpleControlledDrive.ClockedWithDiscreteTextbookController", 5.0, ["load.w", "speed.w"]),
  ("Modelica.StateGraph.Examples.FirstExample", 5.5, ["initialStep.active", "step.active"]),
  ("Modelica.Electrical.Digital.Examples.FlipFlop", 250.0, ["FF.q", "CLK.y"]),
  ("Modelica.Electrical.QuasiStatic.SinglePhase.Examples.SeriesResonance", 1.0, ["I_abs", "I_arg"]),
  ("Modelica.Utilities.Examples.readRealParameterModel", 1.01, ["J.phi", "J.w"]),
  ("Modelica.Fluid.Examples.PumpingSystem", 2000.0, ["reservoir.level", "controller.y"]),
]

for (model, stopTime, variables) in MODELS
  local dir = mktempdir()
  local request = joinpath(dir, "request.json")
  write(request, JSON.json(Dict(
    "omhome" => ENV["OMJLBACKEND_OMHOME"], "modelicaPath" => ENV["OMJLBACKEND_LIBRARIES"], "loadFiles" => String[],
    "commands" => ["loadModel(Modelica, {\"4.1.0\"})"], "model" => model, "startTime" => 0.0,
    "stopTime" => stopTime, "tolerance" => 1e-6, "numberOfIntervals" => 500, "variables" => variables,
    "resultFile" => joinpath(dir, "result.csv"), "statsFile" => joinpath(dir, "stats.json"))))
  local started = seconds()
  try
    runModel(Run(request, started))
    println("workload: ", model, " in ", round(seconds() - started; digits = 1), " s")
  catch e
    e isa PhaseFailed || rethrow()
    println("workload: ", model, " failed in ", e.phase)
  end
end

#= What a tested model's request has and the ones above do not: the files test.py listed, checked
   against the loaded ones, and the call that reads the experiment. =#
let dir = mktempdir(), request = joinpath(dir, "request.json")
  local files = String[strip(strip(OMCompiler.evaluate("getSourceFile($c)")), '"') for c in omcElements(OMCompiler.evaluate("getClassNames()"))]
  local model = first(first(MODELS))
  write(request, JSON.json(Dict("loadFiles" => files, "statsFile" => joinpath(dir, "stats.json"),
    "simulationOptions" => "getSimulationOptions($model,defaultTolerance=1e-06,defaultNumberOfIntervals=500)")))
  redirect_stdout(devnull) do
    local r = Run(request, seconds())
    checkLoaded(r)
    readExperiment(r)
  end
end
