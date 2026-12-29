# Test Results of Open-Source Modelica Libraries using OpenModelica

## Test reports

- **Overview with library test results across OMC versions**:
  These reports shows how libraries with full or partial support level (see
  [OMPackageManager, Library support levels](https://github.com/OpenModelica/OMPackageManager/blob/master/README.md#library-support-levels-in-openmodelica)
  for more details) are handled by released versions of OpenModelica and by the
  development version on the master branch. Regressions are marked in orange,
  improvements in green.

  - [Default settings](https://libraries.openmodelica.org/branches/overview.html):
    simulation with the C code generator and default settings. Its `c-plus-rust`
    column is master with `--simCodeTarget=C+Rust`: the same generated C sources
    linked against the Rust simulation runtime `libSimulationRuntimeRust`
    instead of `libSimulationRuntimeC`. Its `cranelift` column is master with
    `--simCodeTarget=cranelift`: omc compiles the model to native code with
    Cranelift instead of a C compiler. Its `c-new` column is master with
    `--simCodeTarget=C.new`: the same lowering as cranelift, written as C
    source for the C compiler. Its `llvm` column is master with
    `--simCodeTarget=llvm`: the same lowering, compiled to native code with
    LLVM. Its `llvm-O3` column is the same with `-O3` instead of `-O2`
  - [daeMode](https://libraries.openmodelica.org/branches/overview-dae.html):
    simulation with daeMode (compiler flag
    [--daeMode](https://openmodelica.org/doc/OpenModelicaUsersGuide/latest/omchelptext.html#omcflag-daemode))
    and `--simCodeTarget=cranelift`
  - [C++](https://libraries.openmodelica.org/branches/overview-c++.html):
    simulation with C++ runtime
  - [FMI](https://libraries.openmodelica.org/branches/overview-fmi.html):
    simulation with FMI and C runtime. The FMUs of master are built with
    `--simCodeTarget=cranelift`
  - [FMI C++](https://libraries.openmodelica.org/branches/overview-c++.html):
    simulation with FMI and C++ runtime
  - [wasm-jit](https://libraries.openmodelica.org/branches/overview-wasm-jit.html):
    simulation with the WebAssembly runtime. `wasm-jit` is the plain simulation
    path, the model translated and run the way `simulate()` runs it;
    `wasm-jit-me` and `wasm-jit-cs` come from a second job that exports each
    model once as a wasm FMU and drives that one FMU through its FMI 3.0 Model
    Exchange and Co-Simulation interfaces
  - [omjlbackend](https://libraries.openmodelica.org/branches/overview-omjlbackend.html):
    translation and simulation with
    [OMBackend.jl](https://github.com/OpenModelica/OMBackend.jl), from the flat
    model of omc's frontend, against master

- **Regression reports and history plots**:
  Regression reports are periodically generated, using the latest development
  version of OMC. Changes w.r.t. the previous report are shown. For each tested
  library, .svg plots are also provided, showing the trends of the results of
  each step over time.

  - [Default settings](https://libraries.openmodelica.org/branches/history/master/):
    default omc settings, C runtime
  - [daeMode](https://libraries.openmodelica.org/branches/history/daemode/):
    simulation with --daeMode and `--simCodeTarget=cranelift`
  - [C++](https://libraries.openmodelica.org/branches/history/cpp/):
    simulation with C++ runtime
  - [FMI](https://libraries.openmodelica.org/branches/history/master-fmi/):
    simulation with FMI, C runtime and `--simCodeTarget=cranelift`

## How to read the test reports

The library testsuite job is run every night on the OSMC servers, testing
open-source Modelica libraries covered by the
[Package Manager](https://github.com/OpenModelica/OMPackageManager#readme)
with various versions of OpenModelica, including the development version on the
master branch. The simulations are run with the C-runtime, unless specified
differently.

Within each library, all models with an experiment(StopTime) annotations are
run. For each tested model, the results of the following steps are reported:

- _parsing_
- _frontend_: flattening the model
- _backend_: structural analysis, index reduction, causalization, tearing, and
  all kind of symbolic manipulations and optimization to solve the model
  efficiently
- _simcode_: intermediate stap towards simulation code generation
- _templates_: generation of the actual C code
- _compilation_: compilation of the C code into a simulation executable
- _simulation_: the simulation is actually run to produce simulation results
- _verification_: if reference results file are available, they are compared
  with the simulation results

The database also records _maxrss_: the most resident memory, in bytes, that
the processes testing the model held at any one time - omc, the compilers
running beside it and the simulation executable added together.

A model is _invalid_ when it is not standard Modelica: omc translates it only
because the testing sets `--warnNonStandardModelica`, which turns the errors
that `--allowNonStandardModelica` would remove into warnings. The library
reports mark such a model with a red cross; hover over it to see the options it
needs. The overviews take the newest run of `master` on each library as the
judge of which models are invalid (`report.py --invalid-branch` picks another
branch) and leave them out of the counts and times. The buttons at the top of
an overview show them included, or only them.

Clicking on the model name shows the log of phases from parsing to compilation.
Clicking on the (sim) link shows the log of the runtime simulation.

## How to get your open-source library in the testsuite

If you are actively developing an open-source Modelica library using a GIT
repository, you can easily get it included in the OpenModelica library
testsuite. Please open a request on the
[OpenModelica issue tracker](https://github.com/OpenModelica/OpenModelica/issues/new/choose).
Ideally, you should have two tests for it: one testing the latest official
release, which can be used to check if changes to OMC cause regressions to the
existing library, another one testing the development version, which also checks
regressions caused by changes to the library code. You can then bookmark the
page with the regression reports and the page with the test results obtained
with your favourite settings.
