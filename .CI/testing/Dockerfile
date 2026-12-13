# The image every library testing job runs in: it builds omc, OMSimulator and runs test.py.
# Built by .CI/Jenkinsfile, with this directory as the context (the job copies requirements.txt
# into it).
#
# One image for all of them rather than one per target: what a node then needs is docker, git and
# an ssh key instead of a set of packages kept up to date by hand, and a job moved to another
# machine tests what it tested before. The base is the one the wasm-jit target needs - the OMDev
# image the OpenModelica repository builds against, in the variant carrying the Rust toolchain,
# since a Rust omc cannot be built on the Ubuntu the nodes run, and its sccache keys only hit for
# the toolchain that job used.
FROM docker.openmodelica.org/build-deps:ubuntu-26.04-rust

# rsync/ssh publish the results; time and killall are used around test.py.
# libcomedi-dev libx11-dev is used by Modelica_DeviceDrivers
# mosquitto is the MQTT broker test.py starts for Modelica_DeviceDrivers
# libnetcdf-dev is used by NcDataReader2 (AixLib, BuildingSystems): the library ships
# libncDataReader2.a, whose netCDF calls are only resolvable with the -dev package.
# Python 3.8 and 3.12 are used by Buildings
# autoconf/automake/libtool and omniORB build v1.26 and v1.27, which still go through
# `autoreconf && ./configure --with-omniORB`: master and v1.28 build with cmake. The base image
# carries what the cmake build needs, which is not quite the same set.
# Boost is one of the differences: master dropped it (OpenModelica#17057) and so did the base
# image's `apt-get build-dep openmodelica` (OpenModelicaBuildScripts#80), but v1.26 and v1.27
# still include it in ParModelica/auto (chrono, graph) and link it in the C++ runtime
# (filesystem, system, serialization, program_options, log, thread).
RUN export DEBIAN_FRONTEND=noninteractive \
  && apt-get update \
  && apt-get install -qy software-properties-common \
  && add-apt-repository -y ppa:deadsnakes/ppa \
  && apt-get install -qy --no-install-recommends curl openssh-client psmisc rsync time \
  && apt-get install -qy --no-install-recommends libcomedi-dev libx11-dev libnetcdf-dev mosquitto \
  && apt-get install -qy --no-install-recommends autoconf automake libtool omniidl libomniorb4-dev \
  && apt-get install -qy --no-install-recommends libboost-dev libboost-chrono-dev libboost-filesystem-dev \
       libboost-system-dev libboost-serialization-dev libboost-program-options-dev libboost-log-dev \
       libboost-thread-dev \
  && apt-get install -qy python3.8 python3.12 libpython3.8-dev libpython3.12-dev \
  && apt-get clean \
  && rm -rf /var/lib/apt/lists/*

# Julia for the omjlbackend job, which simulates with OMBackend.jl. Its packages are not in the image:
# omjlbackend/setup.jl puts them in a depot under ~/saved_omc, next to the omc they are built against.
ARG JULIA_VERSION=1.13.4
ARG JULIA_SHA256=cf1658f13b91facccd57d41464d7125a0e48a1d24f49062d71532d04d4ec4130
RUN curl -fsSL -o /tmp/julia.tar.gz \
       "https://julialang-s3.julialang.org/bin/linux/x64/${JULIA_VERSION%.*}/julia-${JULIA_VERSION}-linux-x86_64.tar.gz" \
  && echo "${JULIA_SHA256}  /tmp/julia.tar.gz" | sha256sum -c - \
  && mkdir -p /opt/julia \
  && tar -xzf /tmp/julia.tar.gz -C /opt/julia --strip-components=1 \
  && rm /tmp/julia.tar.gz \
  && /opt/julia/bin/julia --version
ENV PATH=/opt/julia/bin:$PATH

# On PATH rather than named explicitly: test.py starts testmodel.py through its
# `#!/usr/bin/env python3` shebang.
COPY requirements.txt /tmp/requirements.txt
RUN python3 -m venv /opt/libtest-venv \
  && /opt/libtest-venv/bin/pip install --no-cache-dir -r /tmp/requirements.txt \
  # Python dependencies of library install scripts (e.g. Buildings EnergyPlus)
  && /opt/libtest-venv/bin/pip install --no-cache-dir jinja2 \
  # The simulator of the -fmi-fmpy targets, which test.py runs as `python3 -m fmpy`. Its version
  # is the image's: a job cannot pip install one over it that outlives the container.
  && /opt/libtest-venv/bin/pip install --no-cache-dir FMPy \
  # OMSimulator's CLI is Python, run by the python3 on PATH.
  && /opt/libtest-venv/bin/pip install --no-cache-dir lxml \
  && rm /tmp/requirements.txt
ENV PATH=/opt/libtest-venv/bin:$PATH

# The omc for --ompython_omhome (the tested one is built in the workspace).
# The apt "nightly" component is empty: use "stable". Change OMC_REFRESH to rebuild this layer.
ARG OMC_VERSION=
ARG OMC_REFRESH=2026-12-13
RUN export DEBIAN_FRONTEND=noninteractive \
  && echo "omc refresh ${OMC_REFRESH}" \
  && . /etc/os-release \
  && echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/openmodelica-keyring.gpg]" \
          "https://build.openmodelica.org/apt ${VERSION_CODENAME} stable" \
     > /etc/apt/sources.list.d/openmodelica.list \
  && apt-get update \
  && apt-get install -qy omc${OMC_VERSION:+=${OMC_VERSION}} \
  && apt-get clean \
  && rm -rf /var/lib/apt/lists/* \
  && omc --version
