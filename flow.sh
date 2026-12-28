#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later

# This script sets up the build environment and runs the flow steps in steps.sh,
# in a container (podman or docker, whichever is installed) or on the host's tools (ENGINE=native).

set -euo pipefail
[[ $# -ge 4 ]] || {
	echo "usage: $0 <top> <pins.pcf> <out dir> <source.{v,sv,vhd,vhdl}>..." >&2
	exit 1
}

# Where this script is, with symlinks resolved, for lib.sh.
self=$0
while [[ -L $self ]]; do
	t=$(readlink "$self")
	[[ $t == /* ]] && self=$t || self=$(dirname "$self")/$t
done
. "$(dirname "$self")/lib.sh"
pick_engine

# Converts a host path into the form Yosys can open: C:/... on Windows, and in the container
# relative to the output directory (its Yosys, YoWASP, has its own /tmp).
convert_to_yosys_path() {
	case $ENGINE:$OSTYPE in
	native:msys* | native:cygwin*) cygpath -m "$1" ;;
	native:*) printf '%s' "$1" ;;
	*)
		local base=${OUT%/} up=
		while [[ $base && $1 != "$base"/* ]]; do
			base=${base%/*}
			up+=../
		done
		printf '%s' "$up${1#"$base"/}"
		;;
	esac
}

REPO=$(dirname "$(abspath "$0")")
TOP=$1

[[ -f $2 ]] || {
	echo "$2: no such file" >&2
	exit 1
}
PINS=$(abspath "$2")

mkdir -p "$3"
OUT=$(abspath "$3")
shift 3

# Create lists of Verilog/SystemVerilog and VHDL source files
SOURCES=()
VERILOG_SOURCES=()
VHDL_SOURCES=()
for src; do
	[[ -f $src ]] || {
		echo "$src: no such file" >&2
		exit 1
	}
	abs=$(abspath "$src")
	SOURCES+=("$abs")
	case $abs in
	*.[vV][hH][dD] | *.[vV][hH][dD][lL]) VHDL_SOURCES+=("$abs") ;;
	*) VERILOG_SOURCES+=("$abs") ;;
	esac
done

# Check if the submodules are there
[[ -d $REPO/db/slg47910 ]] || {
	echo "the submodules are missing: git submodule update --init --recursive" >&2
	exit 1
}

# Create build directory
mkdir -p "$REPO/build"

# Create the Yosys script (synth.ys) in the output directory
ysrcs=
for src in "${VERILOG_SOURCES[@]}"; do ysrcs+="\"$(convert_to_yosys_path "$src")\" "; done
if [[ ${#VHDL_SOURCES[@]} -gt 0 ]]; then
	: >"$OUT/vhdl_sources.txt"
	for src in "${VHDL_SOURCES[@]}"; do
		host_tool_path "$src" >>"$OUT/vhdl_sources.txt"
	done
	ysrcs+="\"vhdl_synth.v\" "
else
	rm -f "$OUT/vhdl_sources.txt" "$OUT/vhdl_synth.v"
fi
ys=$(<"$REPO/synth/synth.ys")
ys=${ys//@TOP@/"$TOP"}
ys=${ys//@SOURCES@/"${ysrcs% }"}
ys=${ys//@SYNTH@/"$(convert_to_yosys_path "$REPO/synth")"}
printf '%s\n' "$ys" >"$OUT/synth.ys"

if [[ $ENGINE == native ]]; then

	# When no container is used, we use the host's Yosys plus a
	# nextpnr-forgefpga: nextpnr-himbaechel built with -DHIMBAECHEL_UARCH=slg47910 and installed under
	# that name, since oss-cad-suite has a nextpnr-himbaechel without the slg47910 architecture

	if [[ -z ${NEXTPNR_BIN:-} ]]; then
		NEXTPNR_BIN=$REPO/build/native/bin
		[[ ! -d $NEXTPNR_BIN || $(cat "$REPO/build/native/source.rev" 2>/dev/null) == "$(get_toolchain_hash)" ]] ||
			echo "native: nextpnr or db changed since ./install-native.sh last ran: run it again" >&2
	fi

	# Resolve the binary explicitly instead of prepending NEXTPNR_BIN to PATH: on Windows, a bundled
	# nextpnr-forgefpga ships its own C++ runtime DLLs next to the .exe, which would otherwise shadow
	# oss-cad-suite/lib's DLLs when yosys runs.
	NEXTPNR_EXE=
	for p in "$NEXTPNR_BIN/nextpnr-forgefpga.exe" "$NEXTPNR_BIN/nextpnr-forgefpga"; do
		if [[ -f $p && -x $p ]]; then
			NEXTPNR_EXE=$(host_tool_path "$p")
			break
		fi
	done
	if [[ -z $NEXTPNR_EXE ]]; then
		if p=$(command -v nextpnr-forgefpga 2>/dev/null); then
			NEXTPNR_EXE=$(host_tool_path "$p")
		else
			echo "native: nextpnr-forgefpga not found: run ./install-native.sh (or set NEXTPNR_BIN)" >&2
			[[ -x $NEXTPNR_BIN/nextpnr-himbaechel ]] &&
				echo "native: $NEXTPNR_BIN has the older name nextpnr-himbaechel: it is renamed nextpnr-forgefpga, run ./install-native.sh again" >&2
			exit 1
		fi
	fi
	export NEXTPNR_EXE

	command -v yosys >/dev/null || {
		echo "native: yosys not found" >&2
		exit 1
	}

	# On Windows, Git Bash (Git\bin\bash.exe) prepends its own /mingw64/bin to PATH, whose DLLs
	# conflict with oss-cad-suite/lib's when yosys runs: put the suite's lib/ and bin/ first.
	if [[ $OSTYPE == msys* || $OSTYPE == cygwin* ]]; then
		yosys_bin=$(dirname "$(command -v yosys)")
		if [[ -d $yosys_bin/../lib ]]; then
			export PATH="$yosys_bin/../lib:$yosys_bin:$PATH"
		fi
	fi

	pick_python
	echo "native: Python: $FORGEFPGA_PYTHON" >&2

	if [[ ${#VHDL_SOURCES[@]} -gt 0 ]]; then
		command -v ghdl >/dev/null || {
			echo "native: ghdl not found (required for VHDL sources)" >&2
			exit 1
		}
	fi

	yver=$(yosys -V | sed -n 's/^Yosys 0\.\([0-9]*\).*/\1/p')
	[[ -z $yver || $yver -ge 70 ]] || {
		echo "native: Yosys 0.$yver is older than 0.70: the bitstream may differ from the tested one" >&2
	}

	(cd "$OUT" && "$BASH" "$REPO/steps.sh" "$PINS" "$TOP")
	echo "$OUT/bitstream_spi.bin"

	exit 0
fi

ensure_image

# The container sees this repo, the output directory, and the folders of the sources and the pin file.
dirs=("$(dirname "$PINS")")
for src in "${SOURCES[@]}"; do dirs+=("$(dirname "$src")"); done
container_run "$OUT" "${dirs[@]}" -- bash "$REPO/steps.sh" "$PINS" "$TOP"

echo "$OUT/bitstream_spi.bin"
