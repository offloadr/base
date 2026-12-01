ARG CUDA_DEVEL_IMAGE=nvidia/cuda:13.0.3-devel-ubuntu24.04
FROM ${CUDA_DEVEL_IMAGE}

LABEL org.opencontainers.image.source="https://github.com/offloadr/base"

ARG PYTHON_VERSION
ARG PYTHON_INSTALL_VERSION
ARG UV_VERSION
ARG TORCH_VERSION
ARG TORCHVISION_VERSION
ARG TORCHAUDIO_VERSION
ARG TORCH_FLAVOR

RUN test -n "${PYTHON_VERSION}" && \
    test -n "${PYTHON_INSTALL_VERSION}" && \
    test -n "${UV_VERSION}" && \
    test -n "${TORCH_VERSION}" && \
    test -n "${TORCHVISION_VERSION}" && \
    test -n "${TORCHAUDIO_VERSION}" && \
    test -n "${TORCH_FLAVOR}"

# Apply Ubuntu's updates, which the upstream image may predate, from Ubuntu's
# sources only (sources.list, and ubuntu.sources from 24.04 on): the vendor's
# packages stay as the upstream image installed them. An index that cannot be
# fetched fails the build rather than leaving its updates out. A new
# APT_REFRESH value reruns this step instead of reusing its cache.
# Then install required native build dependencies.
ARG APT_REFRESH=
RUN echo "APT_REFRESH=${APT_REFRESH}" && \
    apt-get update --error-on=any && \
    mkdir /tmp/ubuntu-apt && \
    if [ -f /etc/apt/sources.list.d/ubuntu.sources ]; then \
        cp /etc/apt/sources.list.d/ubuntu.sources /tmp/ubuntu-apt/; \
    fi && \
    DEBIAN_FRONTEND=noninteractive apt-get upgrade -y \
        -o Dir::Etc::SourceParts=/tmp/ubuntu-apt \
        -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold && \
    rm -rf /tmp/ubuntu-apt && \
    apt-get install -y --no-install-recommends \
    ca-certificates git \
    && rm -rf /var/lib/apt/lists/*

# Install uv and uvx owned by root: the release archive's owner has no account here
ADD https://github.com/astral-sh/uv/releases/download/${UV_VERSION}/uv-x86_64-unknown-linux-gnu.tar.gz /tmp/uv.tar.gz
RUN mkdir /tmp/uv && \
    tar -xzf /tmp/uv.tar.gz --strip-components=1 --no-same-owner -C /tmp/uv && \
    install -o root -g root -m 0755 /tmp/uv/uv /tmp/uv/uvx /usr/local/bin/ && \
    rm -rf /tmp/uv /tmp/uv.tar.gz

# Configure uv cache to work with Docker BuildKit cache
ENV UV_CACHE_DIR=/cache/uv
ENV UV_LINK_MODE=copy
ENV UV_PYTHON_INSTALL_DIR=/opt/uv/python
ENV UV_PYTHON_BIN_DIR=/usr/local/bin
ENV OFFLOADR_PYTHON_VERSION=${PYTHON_INSTALL_VERSION}
COPY check-python.py /opt/offloadr/check-python.py
ENV OFFLOADR_BUILDER_VENV=/opt/builder-venv
ENV OFFLOADR_TORCH_VERSION=${TORCH_VERSION}
ENV OFFLOADR_TORCHVISION_VERSION=${TORCHVISION_VERSION}
ENV OFFLOADR_TORCHAUDIO_VERSION=${TORCHAUDIO_VERSION}
ENV OFFLOADR_TORCH_FLAVOR=${TORCH_FLAVOR}
ENV UV_TORCH_BACKEND=${TORCH_FLAVOR}
ENV OFFLOADR_TORCH_INDEX_URL=https://download.pytorch.org/whl/${TORCH_FLAVOR}
ENV UV_CONSTRAINT=/opt/offloadr/constraints/torch-stack.txt
ENV VIRTUAL_ENV=${OFFLOADR_BUILDER_VENV}
ENV PATH=${OFFLOADR_BUILDER_VENV}/bin:${PATH}
RUN mkdir -p /opt/offloadr/constraints && \
    printf 'torch==%s+%s\ntorchvision==%s+%s\ntorchaudio==%s+%s\n' \
        "${TORCH_VERSION}" "${TORCH_FLAVOR}" \
        "${TORCHVISION_VERSION}" "${TORCH_FLAVOR}" "${TORCHAUDIO_VERSION}" "${TORCH_FLAVOR}" \
        > ${UV_CONSTRAINT}

# Install uv-managed CPython for extension builds
RUN --mount=type=cache,target=/cache/uv,sharing=locked \
    UV_PYTHON_CACHE_DIR=/cache/uv/python uv python install ${PYTHON_INSTALL_VERSION} --reinstall --default && \
    /usr/local/bin/python${PYTHON_VERSION} /opt/offloadr/check-python.py && \
    uv venv --python /usr/local/bin/python${PYTHON_VERSION} ${OFFLOADR_BUILDER_VENV} && \
    ln -sf ${OFFLOADR_BUILDER_VENV}/bin/python /usr/bin/python

# Set a neutral workspace for build steps
WORKDIR /workspace

# Install PyTorch into the builder virtual environment
RUN --mount=type=cache,target=/cache/uv,sharing=locked \
    uv pip install \
    --python ${OFFLOADR_BUILDER_VENV}/bin/python \
    torch==${TORCH_VERSION} \
    torchvision==${TORCHVISION_VERSION} \
    torchaudio==${TORCHAUDIO_VERSION} \
    --torch-backend ${TORCH_FLAVOR}

RUN ${OFFLOADR_BUILDER_VENV}/bin/python -c "import importlib.metadata as m, os, torch; \
assert m.version('torch').partition('+')[0] == os.environ['OFFLOADR_TORCH_VERSION']; \
assert m.version('torchvision').partition('+')[0] == os.environ['OFFLOADR_TORCHVISION_VERSION']; \
assert m.version('torchaudio').partition('+')[0] == os.environ['OFFLOADR_TORCHAUDIO_VERSION']; \
assert 'cu' + torch.version.cuda.replace('.', '') == os.environ['OFFLOADR_TORCH_FLAVOR']"

COPY requirements.builder.txt /opt/offloadr/requirements.builder.txt

# Install build python packages
RUN --mount=type=cache,target=/cache/uv,sharing=locked \
    uv pip install --python ${OFFLOADR_BUILDER_VENV}/bin/python --requirement /opt/offloadr/requirements.builder.txt

# Exercise the interpreter selected by the venv, not just the system command.
RUN ${OFFLOADR_BUILDER_VENV}/bin/python /opt/offloadr/check-python.py && \
    uv pip check --python ${OFFLOADR_BUILDER_VENV}/bin/python
