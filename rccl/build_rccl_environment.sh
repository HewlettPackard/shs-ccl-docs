#!/bin/bash
# SPDX-FileCopyrightText: Copyright Hewlett Packard Enterprise Development LP
# SPDX-License-Identifier: MIT

# Hewlett Packard Enterprise 2025
# Isa Wazirzada, Ryan Hankins
set -e
set -o pipefail

# Defaults
BASE_DIR=$(pwd)
PREFIX="$BASE_DIR/opt"
MODULE_PATH=$BASE_DIR/modulefiles
LIBFABRIC_VERSION=1.22.0
LIBFABRIC_PATH="/opt/cray/libfabric"
PARALLELISM=16
ROCM_VERSION="rocm-6.4.0"
AWS_OFI_NCCL_VERSION="v1.22.0"
SKIP_CLONE=false
SKIP_TESTS=false
LOG_DIR="$BASE_DIR/logs"

# Help
usage() {
    echo "A utility to build a RCCL runtime environment."
    echo "Usage: $0 [options]"
    echo "Options:"
    echo "  -b, --base-dir <path>         Base directory for builds (default: current directory)"
    echo "  -l, --libfabric-path <path>   Path to libfabric (default: $LIBFABRIC_PATH)"
    echo "  -v, --libfabric-version <version> Libfabric version to us (default: $LIBFABRIC_VERSION)"
    echo "  -p, --parallelism <threads>   Number of threads for parallel builds (default: $PARALLELISM)"
    echo "  -r, --rccl-version <version>  RCCL ROCm version to use (default: $ROCM_VERSION)"
    echo "  -a, --aws-version <version>   AWS OFI NCCL plugin version to build (default: $AWS_OFI_NCCL_VERSION)"
    echo "  -P, --prefix <path>           Base directory for built components (default: $BASE_DIR/opt)"
    echo "  --log-dir <path>              Directory to save the build log file (default: <base-dir>/logs)"
    echo "  --skip-clone                  Skip cloning repositories and downloading release tarballs (use existing directories)"
    echo "  --skip-tests                  Skip building rccl-tests"
    echo "  -h, --help                    Give a little help"
    exit 0
}

ARGS=$(getopt -o b:l:v:p:r:a:P:h --long base-dir:,libfabric-path:,libfabric-version:,parallelism:,rccl-version:,aws-version:,prefix:,log-dir:,skip-clone,skip-tests,help -n "$0" -- "$@")
if [ $? -ne 0 ]; then usage; fi
eval set -- "$ARGS"

while true; do
    case "$1" in
        -b|--base-dir) BASE_DIR="$2"; shift 2 ;;
        -l|--libfabric-path) LIBFABRIC_PATH="$2"; shift 2 ;;
        -v|--libfabric-version) LIBFABRIC_VERSION="$2"; shift 2 ;;
        -p|--parallelism) PARALLELISM="$2"; shift 2 ;;
        -r|--rccl-version) ROCM_VERSION="$2"; shift 2 ;;
        -a|--aws-version) AWS_OFI_NCCL_VERSION="$2"; shift 2 ;;
        -P|--prefix) PREFIX="$2"; shift 2 ;;
        --log-dir) LOG_DIR="$2"; shift 2 ;;
        --skip-clone) SKIP_CLONE=true; shift ;;
        --skip-tests) SKIP_TESTS=true; shift ;;
        -h|--help) usage ;;
        --) shift; break ;;
        *) echo "Unexpected option: $1"; usage ;;
    esac
done

LIBFABRIC_PATH="/opt/cray/libfabric/$LIBFABRIC_VERSION"
TIMESTAMP=$(date +"%Y-%m-%d_%H-%M-%S")
LOG_FILE="${LOG_DIR}/build_${TIMESTAMP}.log"
mkdir -p "$LOG_DIR"

# Redirect stdout/stderr to a log file
exec > >(tee "$LOG_FILE") 2>&1

echo "============================="
echo "Build log: $LOG_FILE"
echo "============================="

# Install locations (best-effort paths)
RCCL_HOME="$BASE_DIR/rccl/build/release"
AWS_OFI_RCCL_HOME="$PREFIX/aws-ofi-rccl-plugin/${AWS_OFI_NCCL_VERSION}_${ROCM_VERSION}"
RCCL_TESTS_HOME="$BASE_DIR/rccl-tests/build"

cat <<EOF
=============================
Starting RCCL environment setup...
Base Directory: $BASE_DIR
Log Directory: $LOG_DIR
Libfabric Version: $LIBFABRIC_VERSION
Libfabric Path: $LIBFABRIC_PATH
Parallelism: $PARALLELISM
RCCL Version: $ROCM_VERSION
AWS OFI NCCL Plugin Version: $AWS_OFI_NCCL_VERSION
Skip Cloning: $SKIP_CLONE
Skip rccl-tests: $SKIP_TESTS
=============================
EOF

# Basic preflight
# Always force ROCM_PATH to match the requested ROCM_VERSION so that hwloc,
# aws-ofi-nccl, and RCCL are all built against the same ROCm installation.
# If ROCM_PATH is already set (e.g. from a loaded module) we override it to
# avoid a version mismatch between the checked-out RCCL tag and the other
# components.
if [ -n "$ROCM_PATH" ] && [ "$ROCM_PATH" != "/opt/$ROCM_VERSION" ]; then
    echo "Warning: Overriding ROCM_PATH from $ROCM_PATH to /opt/$ROCM_VERSION to match ROCM_VERSION=$ROCM_VERSION"
fi
export ROCM_PATH="/opt/$ROCM_VERSION"
echo "ROCM_PATH: $ROCM_PATH"

if [ -z "$MPICH_DIR" ]; then
    echo "Note: MPICH_DIR not set; rccl-tests and MPI builds may need MPI_HOME provided via environment."
fi

# Clone and build hwloc (replay_hwloc_commands.sh logic)
if [ "$SKIP_CLONE" = false ]; then
    if [ ! -d "$BASE_DIR/hwloc" ]; then
        echo "Cloning hwloc..."
        git clone https://github.com/open-mpi/hwloc.git "$BASE_DIR/hwloc" || { echo "Failed to clone hwloc"; exit 1; }
    fi
fi

# version_le <version> <reference>  -> true if version <= reference
version_le() {
    [ "$1" = "$2" ] || printf '%s\n%s\n' "$1" "$2" | sort -VC
}

if [ -d "$BASE_DIR/hwloc" ]; then
    pushd "$BASE_DIR/hwloc"
    # Add HWLOC_VERSION to HWLOC_HOME
    HWLOC_VERSION=`git rev-parse --short HEAD`
    HWLOC_HOME="$PREFIX/hwloc/${HWLOC_VERSION}_${ROCM_VERSION}"
    if [ -x ./autogen.sh ]; then
      ./autogen.sh || true
    fi

    # ROCm <= 7.2.4 uses --disable-rsmi-amd, newer releases use --disable-rsmi-rocm
    ROCM_VERSION_NUMBER="${ROCM_VERSION#rocm-}"
    if version_le "$ROCM_VERSION_NUMBER" "7.2.4"; then
        RSMI_FLAG="--disable-rsmi-amd"
    else
        RSMI_FLAG="--disable-rsmi-rocm"
    fi

    ./configure --with-rocm="${ROCM_PATH}" --disable-doxygen --disable-cairo \
                "$RSMI_FLAG" --prefix="$HWLOC_HOME"
    make -j"$PARALLELISM"
    make install
    popd
fi

# Download and build aws-ofi-nccl from the release tarball
if [ "$SKIP_CLONE" = false ]; then
    if [ ! -d "$BASE_DIR/aws-ofi-nccl" ]; then
        echo "Downloading aws-ofi-nccl..."
        AWS_OFI_NCCL_TARBALL="aws-ofi-nccl-${AWS_OFI_NCCL_VERSION#v}.tar.gz"
        curl -fL -o "$BASE_DIR/$AWS_OFI_NCCL_TARBALL" "https://github.com/aws/aws-ofi-nccl/releases/download/${AWS_OFI_NCCL_VERSION}/${AWS_OFI_NCCL_TARBALL}" || { echo "Failed to download aws-ofi-nccl release tarball"; exit 1; }
        mkdir -p "$BASE_DIR/aws-ofi-nccl"
        tar -xzf "$BASE_DIR/$AWS_OFI_NCCL_TARBALL" -C "$BASE_DIR/aws-ofi-nccl" --strip-components=1 || { echo "Failed to extract aws-ofi-nccl release tarball"; rm -rf "$BASE_DIR/aws-ofi-nccl"; exit 1; }
    fi
fi
if [ -d "$BASE_DIR/aws-ofi-nccl" ]; then
    pushd "$BASE_DIR/aws-ofi-nccl"
    CC=gcc ./configure --with-libfabric="$LIBFABRIC_PATH" --with-hwloc="$HWLOC_HOME" --with-rocm="$ROCM_PATH" \
        --prefix="$AWS_OFI_RCCL_HOME" || true
    make -j"$PARALLELISM" || true
    make install || true
    popd
fi

# Build RCCL
if [ "$SKIP_CLONE" = false ]; then
    if [ ! -d "$BASE_DIR/rccl" ]; then
        echo "Cloning RCCL..."
        git clone --recursive https://github.com/ROCm/rccl.git "$BASE_DIR/rccl" || { echo "Failed to clone RCCL"; exit 1; }
    fi
fi
if [ -d "$BASE_DIR/rccl" ]; then
    pushd "$BASE_DIR/rccl"
    git checkout "$ROCM_VERSION" || { echo "Failed to checkout RCCL version $ROCM_VERSION"; exit 1; }
    # If RCCL provides an install script, use hipcc as CXX similar to original script
    if [ -x ./install.sh ]; then
        CXX=hipcc ./install.sh --disable-msccl-kernel --fast -j $PARALLELISM || true
    else
        echo "No install.sh; attempting make"
        make -j"$PARALLELISM" || true
    fi
    popd
fi

# Clone and build rccl-tests (adapted from reproduce_rccl_tests.sh)
if [ "$SKIP_TESTS" = false ]; then
    if [ "$SKIP_CLONE" = false ] && [ ! -d "$BASE_DIR/rccl-tests" ]; then
        git clone https://github.com/ROCm/rccl-tests.git "$BASE_DIR/rccl-tests" || { echo "Failed to clone rccl-tests"; exit 1; }
    fi
    if [ -d "$BASE_DIR/rccl-tests" ]; then
        pushd "$BASE_DIR/rccl-tests"
        echo "Listing rccl-tests directory"
        pwd
        ls -la || true
        MPICC_PATH="${CRAY_MPICH_PREFIX}/bin/mpicc"
        echo "Using MPICC at $MPICC_PATH"
        make MPI=1 MPI_HOME="${CRAY_MPICH_PREFIX}" CXX=hipcc -j"$PARALLELISM" || true
        popd
    fi
fi

echo "============================="
echo "Build completed successfully!"
echo "============================="
echo "RCCL_HOME: $RCCL_HOME"
echo "HWLOC_HOME: $HWLOC_HOME"
echo "  -> add $HWLOC_HOME/lib to LD_LIBRARY_PATH"
echo "AWS_OFI_RCCL_HOME (install prefix): $AWS_OFI_RCCL_HOME"
echo "  -> add $AWS_OFI_RCCL_HOME/lib to LD_LIBRARY_PATH"
echo "RCCL_TESTS_HOME: $RCCL_TESTS_HOME"

echo "To verify installation, inspect the log and built artifacts under $BASE_DIR"
