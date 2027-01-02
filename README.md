# OpenModelica Library Testing

[![Continuous Integration](https://github.com/OpenModelica/OpenModelicaLibraryTesting/actions/workflows/test.yml/badge.svg)](https://github.com/OpenModelica/OpenModelicaLibraryTesting/actions/workflows/test.yml)
[![License: OSMC-PL](https://img.shields.io/badge/license-OSMC--PL-lightgrey.svg)](OSMC-License.txt)

This repository provides scripts and documentation to run the nightly Modelica
library tests for OpenModelica.

## OpenModelica nightly testsuite

Some of the open-source Modelica libraries managed by the
[Open Modelica Package Manager](https://github.com/OpenModelica/OMPackageManager)
are tested on a daily basis on the OSMC servers.

[Test results reports](testresults.md#open-source-modelica-library-testing-using-openmodelica)
are publicly available.

The configuration file for the regular library nightly testsuite is
[conf.json](configs/conf.json). Additional old and non-standard libraries are
listed in [conf-old.json](configs/conf-old.json) and
[conf-nonstandard.json](configs/conf-nonstandard.json); failures in those may be
due to the libraries not fully complying with the Modelica standard rather than
to OpenModelica issues. The setup of the configuration files is discussed in
[conf-howto.md](conf-howto.md).

The reports are collected in
[libraries.openmodelica.org/branches](https://libraries.openmodelica.org/branches/).
[overview.html](https://libraries.openmodelica.org/branches/overview.html) gives
the results of the regular testsuite with the default C runtime and solvers;
others cover the C++ runtime, FMI, daeMode and the old frontend, and the
combined ones include the old and nonstandard libraries.
[history](https://libraries.openmodelica.org/branches/history/) holds regression
reports and plots across versions (master included) and runtime
configurations.

If you want to include your open-source library in the testsuite, please open a
pull request on [conf.json](configs/conf.json), or open an issue on the
OpenModelica
[issue tracker](https://github.com/OpenModelica/OpenModelica/issues/new/choose)
and ask us to do it for you.

### The image the OSMC jobs run in

Every job of [.CI/Jenkinsfile](.CI/Jenkinsfile) runs in one docker image, built
with `--pull` from [.CI/testing/Dockerfile](.CI/testing/Dockerfile) at the start
of the job. A node needs docker, git and an ssh key to publish the results with;
the compilers, the python environment, the `omc` that generates the mos files,
FMPy and the packages the tested libraries need are the image's, so a job moved
to another machine tests what it tested before.

The omc build, the OMSimulator build and `test.py` run inside the image; the
steps using the node's own `omc` - installing the libraries and preparing the
reference files - stay outside. The node's home directory and
`/mnt/ReferenceFiles` are mounted, so the cached omc build in `~/saved_omc`, the
installed libraries, the ssh key and the reference results are the node's own
files, the hash `test.py` keeps next to a reference file included. The container
is capped at 85% of the node's memory.

A dependency a library needs is therefore a line in the Dockerfile rather than
an `apt-get install` repeated on every machine:

```bash
cp requirements.txt .CI/testing/          # the build context has to carry it
docker build -t openmodelica-library-testing:testing .CI/testing
docker run --rm -it openmodelica-library-testing:testing bash
```

## Running the library testing infrastructure on your own server

The scripts from this repository can be used to run regression tests for public,
private, and commercial Modelica libraries to keep track of coverage with
different OpenModelica versions, according to the conditions of the
[OSMC-PL license](OSMC-License.txt).

### Dependencies

- [OpenModelica](https://openmodelica.org)
- [Python](https://www.python.org/)
- (Optional) Reference simulation result files

### Set-Up

- Install or build OpenModelica
  - [Install instructions](https://openmodelica.org/download/download-linux)
  - [Build instructions](https://github.com/OpenModelica/OpenModelica#readme)
  - Make sure `omc` is in your `PATH`
- Install Python requirements

  ```bash
  pip install -r requirements.txt
  ```

- OMC will search for libraries in the location provided with test.py argument
  `--libraries`. The default value is `/home/username/.openmodelica/libraries/`
  (Linux) or `%APPDATA%/.openmodelica/libraries` (Windows).
  - Install your libraries into the location specified with `--libraries`
    or use `loadFile` command inside `loadFileCommands` in the config JSON:

    ```yml
    "loadFileCommands": [
      "loadFile(\"/path/to/package.mo\")"
    ]
    ```

- Create configs/myConf.json to specify what libraries to test.

  ```json
  [
    {
      "library":"MyModelicaLibrary",
      "libraryVersion":"main",
      "libraryVersionExactMatch":true, // to be sure that the exact version is loaded, not the latest compatible
      "libraryVersionLatestInPackageManager":true, // load the latest from the package manager
      "referenceFileExtension":"mat",
      "referenceFileNameDelimiter":"/",
      "referenceFileNameExtraName":"$ClassName",
      "referenceFiles": "/path/to/some/SomeDirectory", // specifies a directory with the files
      "referenceFiles": "$ENV_VAR/SomeDirectory", // specifies a directory with the files via an env var
      "referenceFiles":{ // specified as an URL, directory destination, git branch and git directory
        "giturl":"https://github.com/myName/MyModelicaLibrary-ref",
        "destination":"ReferenceFiles/MyModelicaLibrary",
        "git-ref": "main",
        "git-directory": "ReferenceFiles"
      },
      "reference_tube": "rectangle", // diffSimulationResults(tube=OpenModelica.Scripting.TubeAlgorithm.<this>): rectangle (when left out), ellipse or ellipse2014
      "reference_tolerance": 0.002, // rangeDelta of the rectangle and ellipse tubes (csv-compare's --tolerance); when left out, the default of diffSimulationResults, which is csv-compare's; ellipse2014 uses reference_rangeDelta
      "defaultTolerance": 1e-6, // tolerance for tests if not specified by the model, defaults to 1e-6
      "defaultNumberOfIntervals": 2500, // number of intervals for tests if not specified by the model, defaults to 2500
      "ulimitOmc":800, // specify a max timeout for a model build
      "ulimitExe":300, // specify a max timeout for a model simulation, defaults to 240
      "ulimitExeModels":{ // the models of this library that are allowed longer, see Simulation timeouts
        "MyModelicaLibrary.Examples.SomethingBig":600
      },
      "ulimitMemory":62000000, // specify a max for the virtual memory of the running process when building a model
      "procOMC":0, // [if procOMC = 0 use max procs, use procOMC = 1 if not defined, else use the given value] how many CPU cores should be used to run omc (load Modelica libraries in parallel and generate the C code in parallel)
      "procCCompile":0, // [if procCCompile = 0 use max procs, use procCCompile = 1 if not defined, else use the given value] how many CPU cores should be used to compile the generated code
      "optlevel":"-Os -march=native" // what optimizations should be used by the C compiler
    }
  ]
  ```

  You can add extra compiler settings

  ```json
  "extraCustomCommands":["setCommandLineOptions(\"--std=3.2\");"]
  ```

  and extra simulation flags

  ```json
  "extraSimFlags": "-s=ida -nls=kinsol"
  ```

  A library of data reconciliation models sets `"dataReconciliation": true`
  (see [configs/dataReconciliation.json](./configs/dataReconciliation.json)):
  the model's simulation flags, its `-sx` measurements included, are then
  given to `translateModel` too, and the report the run writes (`<model>.html`
  and the pages it links) is published in `files/<model>.dr/`, linked as
  `(dr)` next to `(sim)`, with a *Reconciliation result* column in the library
  page. The simulation columns of the reports are titled *Reconciliation
  computation* for such a library.
  A *Reconciliation extraction* column before it says whether omc extracted
  the model to reconcile, which it does in its back end: the model counts as
  extracted when omc wrote `<model>_Reconciled_tmp.mo`, the file the cell
  links. The result database keeps that as `drextracted`, for the overview.
  [configs/dataReconciliation-newBackend.json](./configs/dataReconciliation-newBackend.json)
  is the same configuration with `--newBackend`; it fills the branch
  `dataReconciliation-newBackend`, and `overview-dataReconciliation.html` has
  a row for each of the two.

  Check [configs/conf.json](./configs/conf.json) for more.
- If you used [.CI/installLibraries.mos](./.CI/installLibraries.mos) to test all
  libraries you'll need to install reference results and set environment
  variables, see [Reference Results](#reference-results).

  ```bash
  export MSLREFERENCE="/path/to/ReferenceFiles/"
  export REFERENCEFILES="/path/to/OpenModelica/testsuite/ReferenceFiles"
  export PNLIBREFS="/path/to/ReferenceFiles/PNlib/ReferenceFiles"
  export THERMOFLUIDSTREAMREFS="/path/to/ReferenceFiles/ThermofluidStream-main-regression/ReferenceData"
  export THERMOFLUIDSTREAMREFSOM="/path/to/ReferenceFiles/ThermofluidStream-OM-regression/ReferenceData"
  ```

### Library Test

Run the library test:

```bash
./test.py --noclean configs/myConf.json
```

Use `configs/*.json` to specify what to test.
The test results are saved in `sqlite3.db`.

Options:

- `--branch=master`: Branch of OpenModelica
- `--fmi=False`: Test FMI
- `--output=''`: Result location
- `--omplot=URL`: OMPlot page a failed verification links to, by default the
  one on the playground. That page must be able to fetch the report's files, so
  a report behind a login or on a private network needs its own copy
  (see [below](#plotting-failed-verifications-in-a-private-report)).
- `--libraries=~/.openmodelica/libraries/`: Location of Modelica libraries
- `--extraflags=''`: omc scripting command to run before each model, e.g.
  `'setCommandLineOptions("--daeMode=true")'`. Repeat it for several commands.
- `--extrasimflags=''`: Extra simulation flags.
- `--ompython_omhome=''`: Path to OpenModelica for OMPython (can be different to
                          the OM running the tests)
- `--noclean=False`: Clean (most) generated files.
- `--fmisimulator=''`: The FMI simulator to run the FMUs with, as `name=command`
                       or just the command, e.g. the path to the OMSimulator
                       executable or `'python3 -m fmpy'`. Repeat the option to
                       simulate every FMU with several tools without building it
                       more than once, see [Testing FMI with several
                       simulators](#testing-fmi-with-several-simulators)
- `--wasmfmu=[]`: Export every model once as a wasm FMU and simulate that one
                  FMU several ways, see [One wasm FMU, several ways to simulate
                  it](#one-wasm-fmu-several-ways-to-simulate-it)
- `--solver=[]`: Build every model once and simulate it once per solver, see
                 [One build, several solvers](#one-build-several-solvers)
- `--ulimitvmem=8388608`: Virtual memory limit (in kB)
- `--default=[]`: Add a default value for some configuration key, such as
                  `--default=ulimitExe=60`. The equals sign is mandatory
- `-j`,`--jobs`: Number of cores to use for testing, default is `0` (max cores),
                 use `1` to run serial (for large tests) and see `procOMC` and
                 `procCCompile` above for more insight into individual test
                 parallelization.

### Plotting failed verifications in a private report

The OMPlot page is static files and reads the result files in the browser, so
it can be hosted with the report. Build it from
[OpenModelica](https://github.com/OpenModelica/OpenModelica) (needs
`rustup target add wasm32-unknown-unknown`):

```sh
R=OMCompiler/SimulationRuntime/rust
W=OMCompiler/Compiler/OpenModelica.rs/wasm
cargo run --release --manifest-path $R/openmodelica_result_web_embed/Cargo.toml \
  --bin install-result-web -- $OUTPUT/../omplot-web/omplot
cp $W/omplot/index.html $OUTPUT/../omplot-web/omplot/
cp $W/plot.js $W/units.js $W/ui.js $W/theme.css $OUTPUT/../omplot-web/
```

`$OUTPUT` is the `--output` directory. Then run `test.py` with
`--omplot=../../omplot-web/omplot/index.html`, relative to
`$OUTPUT/<library>/<library>.html`, and serve the results over HTTP, e.g.
`python3 -m http.server -d $OUTPUT/..`. A page opened from `file://` cannot fetch
files, so there the link downloads the `.mat` file instead.

### Simulation timeouts

A simulation is killed after `ulimitExe` seconds, 240 by default - 99.5% of the
models that simulate at all are done inside 105 on master, which runs on the
slower test machines. One number per library would have to cover its slowest
model, giving every other model of the library the same licence to hang, so a
library keeps the short timeout and names the forty-odd models that earned more:

```json
"ulimitExeModels":{
  "Buildings.DHC.Examples.Combined.SeriesVariableFlow":810
}
```

[update-ulimit-exe.py](./update-ulimit-exe.py) writes those lists from the
results, so they stay measurements rather than guesses. The first line says what
would change, the second changes it:

```bash
./update-ulimit-exe.py --db postgresql://om@openmodelica.org/omdb configs/conf.json
./update-ulimit-exe.py --db postgresql://om@openmodelica.org/omdb --write configs/*.json
```

Both lines only read the database - `--write` writes the configuration files -
so a read-only user is enough for either.

Every model is allowed `--factor` times the longest it has taken over `--runs`
runs of `--branch`. A model that only ever ran into the timeout, and a library
the database has never heard of, are reported rather than guessed at. Run it
after a machine is replaced, after a change that moves the timings, or when the
reports start showing models killed by the timeout.

### Heavy models

[configs/heavy-models.json](./configs/heavy-models.json) names the models that
need gigabytes of memory, for every configuration. At most `--heavyjobs` of them
run at the same time: by default one for each 32 GB of RAM, thus 2 on a machine
with 64 GB and 4 with 128 GB. Each may use 16 GB of virtual memory, or the
`ulimitMemory` of its library if that is more. The other models get 8 GB when the
library sets no `ulimitMemory`. [heavy-models.py](./heavy-models.py) proposes the
list from the measured memory.

### Testing FMI with several simulators

Building an FMU costs far more than simulating it: on the twelve models of
ExternData, 178 seconds building the FMUs against 0.7 simulating them with
OMSimulator and 2.6 with FMPy. Give `--fmisimulator` once per tool and the FMUs
are built once and simulated with each of them:

```bash
./test.py --branch=v1.27-fmi --fmi=true \
          --fmisimulator=/path/to/OMSimulator \
          --fmisimulator='python3 -m fmpy' \
          configs/myConf.json
```

`--branch` names the job; every simulator stores its results in a branch of its
own derived from it, so the run above fills

| simulator | branch | published to |
| --- | --- | --- |
| OMSimulator | `v1.27-fmi` | `branches/v1.27-fmi` |
| FMPy | `v1.27-fmi-fmpy` | `branches/v1.27-fmi-fmpy` |

OMSimulator keeps the plain `-fmi` branch and every other tool adds its name.
The branch depends on the tool and not on the order, so asking for FMPy alone
still fills `v1.27-fmi-fmpy` and leaves `v1.27-fmi` alone. A library is only run
for the tools missing it: asking for both when `v1.27-fmi` already has that
library builds its FMUs and simulates them with FMPy alone.

A branch directory looks the same as it always did, file names included: the
`.err` is written by the build and shared, the `.sim` and the difference files
are the ones that simulator produced.

Only the simulator may differ between results that share an FMU. Anything that
changes the FMU itself - a different compiler, a different library, a different
`--fmuType` or `--fmiFlags` - is a different job.

The one exception is the Co-Simulation solver of the C runtime. An FMU reads it
from `resources/<prefix>_flags.json` when it is instantiated, so an entry with
`fmiFlags` runs a copy of the FMU with that file replaced. Build the FMU with
`--fmuType=me_cs` and one build covers both interfaces and both solvers:

```bash
./test.py --branch=v1.27-fmi --fmi=true --fmuType=me_cs \
          --fmisimulator=OMSimulator=/path/to/OMSimulator \
          --fmisimulator=OMSimulator-cs-cvode=/path/to/OMSimulator \
          --fmisimulator='python3 -m fmpy' \
          configs/myConf.json
```

| simulator | interface | branch |
| --- | --- | --- |
| `OMSimulator` | Model Exchange | `v1.27-fmi` |
| `OMSimulator-cs-cvode` | Co-Simulation, CVODE | `v1.27-fmi-cs-cvode` |
| `fmpy` | Model Exchange | `v1.27-fmi-fmpy` |

FMI 3.0 is tested from the same build. When an entry has `"fmiVersion": "3.0"`,
the FMU is built with `version="2.0+3.0"`: one binary that serves both versions,
in an FMU laid out for FMI 2.0, with the FMI 3.0 description in
`modelDescription.fmi3.xml`. That simulator runs a copy with the FMI 3.0
`modelDescription.xml` and the binaries in the FMI 3.0 platform directory
(`binaries/x86_64-linux` in place of `binaries/linux64`). This needs an omc that
knows `version="2.0+3.0"`, which is v1.28 and later.

```bash
./test.py --branch=master-fmi --fmi=true --fmuType=me_cs \
          --fmisimulator=fmpy-fmi3-cs-cvode='python3 -m fmpy' \
          configs/myConf.json
```

| simulator | interface | branch |
| --- | --- | --- |
| `fmpy-fmi3-cs-cvode` | FMI 3.0 Co-Simulation, CVODE | `master-fmi3-cs-cvode` |

OMSimulator cannot run these FMUs as FMI 3.0 yet
([OMSimulator#1694](https://github.com/OpenModelica/OMSimulator/issues/1694)).

In Jenkins, `fmi_v1_27`, `fmi_v1_28` and `fmi_master` each run
this job for their branch, with all four FMI 2.0 simulators; `fmi_master` also
runs `fmpy-fmi3-cs-cvode`, and builds its FMUs with `--simCodeTarget=cranelift`.

### Adding an FMI simulator

The simulators live in [configs/fmi-simulators.json](configs/fmi-simulators.json).
Adding one is an entry there and no change to any script:

```json
"fmusim": {
  "resultExtension": "csv",
  "versionArgument": "--version",
  "optionalArguments": { "stepSizeArgument": " --output-interval {stepSize:g}" },
  "arguments": "--interface-type ModelExchange --output-file {result} --start-time {startTime:g} --stop-time {stopTime:g}{stepSizeArgument} {fmu}"
}
```

- `arguments` is the command line, a template over `simulator`, `fmu`,
  `result`, `requestedResult`, `tempDir`, `startTime`, `stopTime`, `tolerance`,
  `timeout`, `stepSize`, `outputVariables` (the variables of the reference),
  `variablesFile` (a file with their names) and anything named in
  `optionalArguments`.
- `optionalArguments` are the flags that have to disappear when there is nothing
  to put in them: OMSimulator hangs on `--stepSize=0` rather than ignoring it,
  while FMPy wants `--output-interval 0` all the same and writes it straight
  into its `arguments`.
- `command` is how the tool is invoked, `{simulator}` by default. FMPy needs a
  subcommand, `{simulator} simulate`.
- `resultExtension` is what the tool writes, so that the comparison against the
  reference file knows what to read.
- `versionArgument` prints the version, which is recorded with the results.
- `branchSuffix` overrides the `-<name>` a tool adds to the branch. OMSimulator
  has `""`.
- `interface`, `me` or `cs`, is the interface the tool runs of an `me_cs` FMU,
  available to the templates as `{interface}`. It is empty for an FMU with one
  interface, which the tool then runs.
- `fmiFlags` makes the tool run a copy of the FMU whose
  `resources/<prefix>_flags.json` holds these flags. `"s": "cvode"` in any entry
  of the job builds the FMU with `--fmiFlags=s:cvode`, which links CVODE into it;
  the Euler solver needs nothing linked.
- `untested` marks an entry nobody has run yet; the run then says so instead of
  failing every model with a puzzling error. Remove it once it works.

Then run it with `--fmisimulator=fmusim=/path/to/fmusim`, or just
`--fmisimulator=/path/to/fmusim` if the command contains the name.

A tool that is a Python package rather than a command line needs a driver script
that takes the arguments its entry passes, writes the result file and exits
non-zero when it fails; `command` then points at it.

### One wasm FMU, several ways to simulate it

`--simCodeTarget=wasm-jit` translates a model to WebAssembly and JIT-compiles it
inside the omc that translated it. Two jobs test it, and between them they fill
the three `wasm-jit` tables the reports show:

```bash
# wasm-jit: the plain simulation path, what simulate() does
./test.py --branch=wasm-jit --nobuildmodel \
          --extraflags='--simCodeTarget=wasm-jit' configs/myConf.json

# wasm-jit-me and wasm-jit-cs: one exported FMU, driven through both interfaces
./test.py --branch=wasm-jit --wasmfmu=me,cs \
          --extraflags='--simCodeTarget=wasm-jit' configs/myConf.json

./report.py --branches="wasm-jit wasm-jit-me wasm-jit-cs"
# the overview.html it writes is published as overview-wasm-jit.html
```

`--wasmfmu` exports the model as a single WebAssembly FMU carrying three things
at once: the model's own simulation runtime, an FMI 3.0 Model Exchange interface
and an FMI 3.0 Co-Simulation interface. Exporting it costs one translation and
one compilation, and driving it both ways then costs two simulations - the same
bargain the FMI simulators above strike.

The build phase is `buildModelFMU(..., fmuType="me_cs", version="3.0",
platforms={"wasm"})` with `--fmuDirectory=true`, which writes `<model>.fmu` as a
directory holding the model description and the model kernel. Each runner then
simulates it through `simulate(..., resimulateExecutable="<model>.fmu")`, omc
linking that kernel against an FMI 3.0 adapter it compiled once into
`~/.openmodelica/cache` — so a model is translated once, compiled once, and
neither packed nor loaded:

| runner | branch        | what runs |
| ---    | ---           | --- |
| `me`   | `wasm-jit-me` | FMI 3.0 Model Exchange, integrated by omc with DASKR |
| `cs`   | `wasm-jit-cs` | FMI 3.0 Co-Simulation, the FMU integrating itself with DASKR |
| `sim`  | `wasm-jit`    | the translated model, run by omc's simulation runtime as `simulate()` runs it |

Every run reports what loading and linking the FMU cost, so a short simulation's
`.sim` says how much of it was the FMU.

`sim` is the export driven the way the plain job drives the translated model, so
naming it beside `me` and `cs` writes the FMU's results into the `wasm-jit`
table the plain job fills. It is what the older job that tested all three from
one export used, and `--wasmjitrunner` is still accepted as the name that job
spelled `--wasmfmu`.

The runners live in
[configs/wasm-fmu-runners.json](configs/wasm-fmu-runners.json); adding one is an
entry there (`simflags` is what is appended to the model's simulation flags,
`branchSuffix` overrides the `-<name>` it adds to the branch).

`--wasmfmu`, `--fmisimulator` and `--solver` each fan one build out into
several result branches, so a job uses one of them, not several.

### The Rust simulation runtime under the C code generator

`--simCodeTarget=C` links `libSimulationRuntimeC`; `--simCodeTarget=C+Rust`
emits the same sources and links `libSimulationRuntimeRust`, so a run against
master differs in the simulation runtime and nothing else.

```bash
./test.py --branch=c-plus-rust --extraflags='--simCodeTarget=C+Rust' configs/myConf.json
./report.py --branches="master c-plus-rust"
```

The Jenkins job lists it as a column of the default overview.html.

### Native code with Cranelift

`--simCodeTarget=cranelift` compiles the model to native object files in omc,
with no C compiler for the generated code, and links them with
`libSimulationRuntimeC`. A run against master differs in the code generator
and nothing else.

```bash
./test.py --branch=cranelift --extraflags='--simCodeTarget=cranelift' configs/myConf.json
./report.py --branches="master cranelift"
```

The Jenkins job lists it as a column of the default overview.html, after
c-plus-rust. A pull request can also run with it as `pull_request_target`.
The `newInst-newBackend`, `newInst-daeMode`, `solvers` and `fmi_master` jobs also
use this target.

### C from the lowering of cranelift

`--simCodeTarget=C.new` lowers the model as cranelift does, but writes C source
files, which the C compiler compiles, and links them with
`libSimulationRuntimeC`. A run against cranelift differs in the last step of
the code generator and nothing else.

```bash
./test.py --branch=c-new --extraflags='--simCodeTarget=C.new' configs/myConf.json
./report.py --branches="master cranelift c-new"
```

The Jenkins job lists it as a column of the default overview.html, after
cranelift. A pull request can also run with it as `pull_request_target`.

### Native code with LLVM

`--simCodeTarget=llvm` lowers the model as cranelift and C.new do, and compiles
it to native object files with LLVM. The executable links
`libSimulationRuntimeC`. A run against cranelift or C.new differs in the last
step of the code generator and nothing else.

```bash
./test.py --branch=llvm --extraflags='--simCodeTarget=llvm' configs/myConf.json
./report.py --branches="master cranelift c-new llvm"
```

The Jenkins job lists it as a column of the default overview.html, after
c-new. A pull request can also run with it as `pull_request_target`.

`llvm-O3` is the same target with `-O3` instead of the default `-O2`, also for
a library whose `optlevel` sets another level. The `targets` job runs it with
the other targets, from the same translation, and the reports list it after
llvm.

### OMBackend.jl

`--omjlbackend` translates and simulates every model with
[OMBackend.jl](https://github.com/OpenModelica/OMBackend.jl) instead of omc's
backend. omc's frontend still instantiates the model, inside Julia:
OMCompiler.jl loads `libOpenModelicaCompiler`, reads the flat model and lowers
it to OMBackend.jl's OMJLIR. That library is only built by the Rust port of
omc, which the master jobs build.

[omjlbackend/setup.jl](omjlbackend/setup.jl) prepares a directory with a Julia
environment and a depot. It needs Julia 1.13 and the OMCompiler.jl of the
OpenModelica checkout omc was built from. OMBackend.jl is a dependency of
OMCompiler.jl and comes from the General registry, at the newest release its
`[compat]` admits; `--rev` takes an OMBackend.jl branch, tag or commit instead.
With `--omhome` and `--libraries` (a directory holding Modelica 4.1.0) it also
compiles a sysimage from the MSL examples of
[omjlbackend/workload.jl](omjlbackend/workload.jl), which `test.py` then starts
Julia with: without it, every model loads OMBackend.jl and compiles its code
itself.

```bash
JULIA_DEPOT_PATH=$HOME/omjlbackend/depot: julia omjlbackend/setup.jl \
  --omhome=$OPENMODELICAHOME --libraries=$HOME/.openmodelica/libraries \
  $HOME/omjlbackend /path/to/OpenModelica/OMCompiler/Compiler/OpenModelica.rs/OMCompiler.jl
./test.py --branch=omjlbackend --omjlbackend=$HOME/omjlbackend configs/myConf.json
./report.py --branches="master omjlbackend"
```

Every model runs in a Julia process of its own,
[omjlbackend/simulate.jl](omjlbackend/simulate.jl), which loads the files again,
instantiates the model (`OMCompiler.instantiate`), translates it
(`OMCompiler.translate`) and simulates it (`OMBackend.simulate`), and writes
the variables of the reference to a CSV result file. omc keeps the model's
arrays (`-d=-nfScalarize,vectorizeBindings`, as for its new backend), so that
OMBackend.jl gets array equations instead of rolling scalars back up. A model
that no array route of OMBackend.jl takes is instantiated again with omc
scalarizing; the statistics line in the `.err` file says which of the two
(`"arrays"`) and why (`"arraysFailed"`), and the frontend and backend columns
include both tries.
The reference's variables go to `OMCompiler.translate` as OMBackend.jl's
`observedFilter`: those keep through its eliminations (a protected variable
nothing reads, an alias of an array element), and the other observations are
dropped, as `variableFilter` does for the C target.

With `--coldhot`, as for wasm-jit, every model is translated and simulated twice
in its Julia process and the report keeps the second (hot) run's times. The
second run reuses nothing OMBackend.jl kept of the model
(`OMBackend.clearCaches!`, `simulate(...; overwriteCache = true)`), only what
Julia compiled, so cold minus hot is what each process spends compiling
OMBackend.jl and its dependencies: what a sysimage or a worker kept between
models would save. `test.py` prints both times per model at the end. The report columns are
the phases of that process: frontend is omc's instantiation, backend the whole
translation (the lowering, OMBackend.jl's passes and its code generation), and
the simulation includes Julia compiling the generated code. Loading Julia and
OMBackend.jl is in no column; the `.sim` file has it. The OMBackend.jl version
is part of the library version, so a new release tests the libraries again.

### One build, several solvers

Which solver integrates a model is a simulation flag, so testing another one
costs a simulation and not a build. `--solver` builds every model once and runs
it once per solver:

```bash
./test.py --branch=master --solver=default,cvode,gbode,ida configs/myConf.json
./report.py --branches="cvode master"
# the overview.html it writes is published as overview-cvode.html
```

`default` is the model's own solver - omc's default (`-s auto` on master) unless
the model says otherwise - and every other name is what the run is given as
`-s`. A solver fills the table its entry names, which is the one each of them
has always had:

| solver | branch | simulated with |
| --- | --- | --- |
| `default` | `master` | the solver the model asks for |
| `cvode` | `cvode` | `-s cvode` |
| `dassl` | `dassl` | `-s dassl` |
| `gbode` | `gbode` | `-s gbode -gbm=radauIIA3` |
| `ida` | `ida` | `-s ida` |

The branches are not filled at the same rate - master is tested twice a day,
cvode and gbode once a week, ida now and then - so a library is only run for the
solvers missing it: a weekly `--solver=default,cvode` builds a library master
already has and simulates it with CVODE alone, and one master has not been run
for with both.

The solvers live in [configs/solvers.json](configs/solvers.json); adding one is
an entry there (`simflags` is what is appended to the model's simulation flags,
`branch` is the table it fills, a template over `{branch}` and `{name}` that
defaults to `{name}`).

In Jenkins, the `solvers` job builds every model once with
`--simCodeTarget=cranelift` and simulates it with `cvode`, `dassl`, `gbode` and
`ida`. The `master` job uses the model's own solver and the C target.

### Testing a pull request

A branch is tested against its own previous run, which says what broke *after* a
change was merged. A pull request can be tested before that, against the newest
run of `wasm-jit`, or of `master` when it is simulated with the C, the
cranelift, the C.new or the llvm target.

In Jenkins, set the **`pull_request`** parameter to the pull request number and
start the job; `pull_request_target` says which `--simCodeTarget` it is
simulated with (`wasm-jit` by default, which is the cheaper run), and
`pull_request_baseline`, `pull_request_config` and `pull_request_node` what it
is compared against, what it tests and where. The baseline defaults to the job
testing that target. `pull_request_omcflags` and `pull_request_simflags` add
options for omc and for the simulation, for example `-d=evaluateAllParameters`.
None of the branch jobs run unless their own parameter is ticked as well.

By hand it is two steps. The compiler is built from the merge ref - the pull
request as it would land, not the branch on its own - and the run fills a
`pr/<N>` table like any other branch:

```bash
git fetch --force https://github.com/OpenModelica/OpenModelica.git refs/pull/<N>/merge
git checkout -f --detach FETCH_HEAD
# build omc with -DOM_OMC_ENABLE_RUST=ON, then
./test.py --branch=pr/<N> --nobuildmodel \
          --extraflags='--simCodeTarget=wasm-jit' configs/conf.json
```

`pr/<N>` rather than `pr-<N>`: the pull requests sit together in one directory
of `branches/`, which otherwise holds branches. It is the one job name that
keeps the directory part of its name - `maintenance/v1.27` is tested as `v1.27`.

The report compares that run against the newest run of `wasm-jit`:

```bash
./pr-report.py <N>                 # --baseline=wasm-jit by default; master for C, cranelift, C.new and llvm
```

It writes `history/pr/<N>/<baseline run>..<pull request run>.html`, the same
kind of page as the nightly regression reports, next to `00_comment.md`, a
summary to comment on the pull request with. Both are published with the other
reports.

Both also total what the two runs spent per phase on the models they have in
common, next to the same totals over only the models that reached the same
phase in both: a model that fails earlier stops paying for the phases it no
longer reaches, which makes those phases look cheaper than they are.

`--comment` posts that summary on the pull request, replacing the one an earlier
run posted. It posts as whoever the token belongs to: `GITHUB_TOKEN` or
`GH_TOKEN` in the environment, or the account [`gh`](https://cli.github.com) is
logged in as. In Jenkins it is the `pull_request_comment` parameter, which takes
the token from an `OpenModelica-Hudson` credential; without one the report is
still written and published, and the summary is in the build log.

`--comment-only` posts the summary a run already wrote, without generating the
report again or touching the database. Jenkins uses it to comment after the
upload rather than before it, so that the link in the comment is a report that
is already there.

Two things make a difference mean something other than "the pull request did
this", and the report says so when they apply: **the machine**, since runs on
different hardware compare the hardware as much as the change, and **the
libraries**, since runs that tested different library versions or verified
against different reference files differ for reasons of their own. The baseline
is the newest `master` run rather than the commit the pull request is based on,
so a difference can also come from anything merged since it was branched.

A full run takes days, so testing every pull request this way is not the idea;
point `--branch=pr/<N>` at a smaller configuration file when the question is
narrower.

The tables accumulate, about 19500 rows each. `drop-pr-tables.py` drops the ones
whose pull request has been merged or closed, and those tested more than
`--older-than` days ago, together with the rows their runs left in the other
tables; it lists them and does nothing unless it is given `--yes`. The reports
published for them are not touched.

### Generate HTML results

  ```bash
  ./report.py configs/myConf.json
  ```

- Upload and backup
  - Upload HTML files somewhere
  - backup sqlite3.db

### Reference Results

If you use the default configs `config/conf.json` and
`config/conf-c++.json` to test all libraries you need to
download the reference files and make them available by
defining `MSLREFERENCE` and `REFERENCEFILES`.

Some result file locations:

- Modelica Association: [modelica/MAP-LIB_ReferenceResults](https://github.com/modelica/MAP-LIB_ReferenceResults)
- PNLib: [AMIT-HSBI/PNlib](https://github.com/AMIT-HSBI/PNlib)
- DLR-SR: [DLR-SR/ThermoFluidStream-Regression](https://github.com/DLR-SR/ThermoFluidStream-Regression)
  and [DLR-SR/PlanarMechanics_ReferenceResults](https://github.com/DLR-SR/PlanarMechanics_ReferenceResults)

To download the MSL reference files create a file
installReferenceResults.sh with

```sh
#!/bin/sh

refdir="/some/path/to/ReferenceFiles"   # Change the path!

# Update git repo for MSL Reference files
mkdir -p $refdir/modelica.org/ReferenceResults
cd $refdir/modelica.org/ReferenceResults
rm -rf $refdir/MAP-LIB_ReferenceResults/

test -f MAP-LIB_ReferenceResults.git/config || git clone --bare https://github.com/modelica/MAP-LIB_ReferenceResults.git MAP-LIB_ReferenceResults.git
cd MAP-LIB_ReferenceResults.git
git fetch origin '*:*'
git fetch --tags --force

for tag in $(git for-each-ref --format="%(refname:lstrip=-1)" refs/heads/)
do
  echo "tag: $tag"
  base="$refdir/MAP-LIB_ReferenceResults/$tag"
  mkdir -p $base
  echo "mkdir -p $base"
  git archive --format=tar $tag | (cd $base && tar xvf -)
done
```

and run it

```bash
chmod a+rx installReferenceResults.sh
./installReferenceResults.sh
export MSLREFERENCE="/some/path/to/ReferenceFiles/"
```

For the other libraries just clone the repositories to `/some/path/to/ReferenceFiles/`.
