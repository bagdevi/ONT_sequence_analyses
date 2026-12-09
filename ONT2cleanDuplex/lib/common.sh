#!/usr/bin/env bash
# Shared helpers for ONT2cleanDuplex. Sourced by bin/ONT2cleanDuplex and by the module scripts.

ONT2CLEANDUPLEX_HOME="${ONT2CLEANDUPLEX_HOME:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
LIB="$ONT2CLEANDUPLEX_HOME/lib"

_ts()  { date '+%Y-%m-%d %H:%M:%S'; }
log()  { printf '[%s] %s\n' "$(_ts)" "$*" >&2; }
warn() { printf '[%s] WARNING: %s\n' "$(_ts)" "$*" >&2; }
die()  { printf '[%s] ERROR: %s\n' "$(_ts)" "$*" >&2; exit 1; }

is_dry() { [ "${DRY_RUN:-0}" = 1 ]; }

# print a command the way a shell would need it typed
log_cmd() { local s="" a; for a in "$@"; do s+=" $(printf '%q' "$a")"; done; log "\$${s}"; }

# run a command, honouring --dry-run
run() { log_cmd "$@"; is_dry && return 0; "$@"; }

# Tools that can be given as an explicit executable (VAR=/path/to/exe in the config file, written by install.sh).
# An explicit path beats everything else on PATH. Format: VAR:command
TOOL_VARS="SAMTOOLS_BIN:samtools NANOFILT_BIN:NanoFilt PORECHOP_BIN:porechop"

# config variable that sets the executable of a command ("" if there is none)
tool_var() { local p; for p in $TOOL_VARS; do [ "${p#*:}" = "$1" ] && { printf '%s' "${p%%:*}"; return 0; }; done; case "$1" in pod5) printf POD5_BIN;; dorado) printf DORADO_BIN;; esac; }

tool_hint() {  # how to fix a missing tool
  local v; v="$(tool_var "$1")"
  printf 'run ./install.sh (it downloads and installs it)'
  [ -n "$v" ] && printf ', or point to an existing one: %s=/path/to/%s in config/ONT2cleanDuplex.conf' "$v" "$1"
}

need_tool() {
  command -v "$1" >/dev/null 2>&1 || die "required tool not found: $1  -  $(tool_hint "$(basename "$1")")  (ONT2cleanDuplex check shows what is missing)"
}

# ---- configuration ------------------------------------------------------------
# precedence: built-in defaults < config file < command-line (--set / flags)
load_config() {
  local c
  CONFIG_USED=""
  for c in "${CONFIG:-}" "${ONT2CLEANDUPLEX_CONFIG:-}" "./ONT2cleanDuplex.conf" \
           "$HOME/.config/ONT2cleanDuplex/ONT2cleanDuplex.conf" "$ONT2CLEANDUPLEX_HOME/config/ONT2cleanDuplex.conf"; do
    if [ -n "$c" ] && [ -f "$c" ]; then
      # shellcheck disable=SC1090
      . "$c"
      CONFIG_USED="$c"
      return 0
    fi
  done
  return 0
}

set_defaults() {
  # --- general
  : "${THREADS:=$(nproc 2>/dev/null || echo 4)}"
  : "${FORCE:=0}"
  # --- basecalling
  : "${DORADO_BIN:=dorado}"
  : "${POD5_BIN:=pod5}"
  : "${DORADO_MODEL:=sup}"
  : "${DORADO_EXTRA:=}"                 # extra options for dorado basecaller / duplex
  : "${DORADO_DUPLEX_EXTRA:=}"          # extra options for dorado duplex only
  : "${DORADO_DUPLEX_RETRY_EXTRA=--batchsize 64}"   # if dorado duplex crashes (e.g. segmentation fault) it is run once more with these options added; empty = no retry
  : "${DORADO_DEMUX_EXTRA:=}"           # extra options for dorado demux
  : "${KIT_NAME:=}"                     # sequencing / barcoding kit of the run (e.g. SQK-NBD114-24)
  : "${MULTIPLEXED:=auto}"              # yes | no | auto (decided from the kit name)
  : "${INCLUDE_UNCLASSIFIED:=0}"        # also run duplex on the unclassified reads
  : "${KEEP_INTERMEDIATE:=0}"           # keep simplex calls, demux BAMs and pod5 subsets
  # --- cleanreads
  : "${USE_PORECHOP:=1}"
  : "${MIN_Q:=20}"                      # minimum average read Q   (NanoFilt -q)
  : "${MIN_LEN:=1000}"                  # minimum read length      (NanoFilt -l)
  : "${MIN_GC:=0.01}"                   # GC filter                (NanoFilt --minGC / --maxGC)
  : "${MAX_GC:=0.99}"
  : "${CLEAN_POOL:=0}"
  export THREADS FORCE DORADO_BIN POD5_BIN DORADO_MODEL DORADO_EXTRA DORADO_DUPLEX_EXTRA DORADO_DUPLEX_RETRY_EXTRA DORADO_DEMUX_EXTRA KIT_NAME MULTIPLEXED \
         INCLUDE_UNCLASSIFIED KEEP_INTERMEDIATE USE_PORECHOP MIN_Q MIN_LEN MIN_GC MAX_GC CLEAN_POOL
}

# put the installer-managed tools first on PATH (set by install.sh in the config file)
setup_path() {
  [ -n "${ENV_BIN:-}" ]    && [ -d "$ENV_BIN" ]       && PATH="$ENV_BIN:$PATH"
  [ -n "${DORADO_DIR:-}" ] && [ -d "$DORADO_DIR/bin" ] && PATH="$DORADO_DIR/bin:$PATH"
  # every tool the installer unpacked into <bundle>/tools/<name>/ (bin/ folder, or the folder itself)
  local t
  for t in "$ONT2CLEANDUPLEX_HOME"/tools/*/; do
    [ -d "$t" ] || continue
    if [ -d "${t}bin" ]; then PATH="${t}bin:$PATH"; else PATH="${t%/}:$PATH"; fi
  done
  # explicit executables from the config (SAMTOOLS_BIN, NANOFILT_BIN, PORECHOP_BIN): a private folder of links that comes FIRST on PATH,
  # so exactly the chosen program is used and nothing else from its folder (e.g. /usr/bin) shadows the conda env
  local pair var cmd val
  for pair in $TOOL_VARS; do
    var="${pair%%:*}"; cmd="${pair#*:}"; val="${!var:-}"
    [ -n "$val" ] || continue
    case "$val" in */*) ;; *) continue;; esac          # a bare command name is looked up in PATH as usual
    if [ ! -x "$val" ]; then warn "$var=$val is not an executable file - ignored (PATH is searched for $cmd instead)"; continue; fi
    if [ -z "${ONT_SHIM_DIR:-}" ]; then
      ONT_SHIM_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ONT2cleanDuplex_bin.XXXXXX")" || { warn "cannot create a temporary folder - $var ignored"; continue; }
      trap 'rm -rf "$ONT_SHIM_DIR"' EXIT
    fi
    ln -sf "$val" "$ONT_SHIM_DIR/$cmd"
  done
  [ -z "${ONT_SHIM_DIR:-}" ] || PATH="$ONT_SHIM_DIR:$PATH"
  export PATH
}

# ---- sample naming helpers (used by cleanreads) -------------------------------------
# label_of FILE      SQK-NBD114-24_barcode01.bam -> SQK-NBD114-24_barcode01   (unsafe characters -> _)
label_of() {
  local b; b="$(basename "$1")"
  b="${b%.gz}"; b="${b%.bam}"; b="${b%.fastq}"; b="${b%.fq}"; b="${b%.duplex}"
  printf '%s' "${b//[^A-Za-z0-9_-]/_}"
}
# fasta_name_of LABEL   ...barcode03 -> BC03 ; anything else keeps its label
fasta_name_of() {
  local l="$1" n
  n="$(printf '%s\n' "$l" | sed -n 's/.*barcode\([0-9][0-9]*\).*/\1/p' | head -1)"
  if [ -n "$n" ]; then printf 'BC%s' "$n"; else printf '%s' "$l"; fi
}

# ---- kits ---------------------------------------------------------------------------
# kit_multiplexed KIT   prints yes | no | unknown
kit_multiplexed() {
  local k="${1^^}"
  case "$k" in
    *NBD*|*RBK*|*RAB*|*16S*|*PCB*|*MAB*|*PBK*|*PBC*|*LWB*|*RLB*|*RPB*|*BCS*) echo yes;;
    *LSK*|*RAD*|*ULK*|*DCS*|*PCS*|*RNA*|*APK*|*LRK*|*CS9*) echo no;;
    *) echo unknown;;
  esac
}

# ---- demultiplexing output -----------------------------------------------------------
# Newer Dorado versions write demultiplexed reads into a nested tree derived from the run information
# (experiment/sample/run/bam_pass/barcodeNN/...). flatten_demux_tree RAW OUT moves every BAM/FASTQ into
# OUT/<barcode>/ (one folder per barcode, directly under OUT) and removes RAW. Old flat output gives the same.
flatten_demux_tree() {
  local raw="$1" out="$2" f base parent name dest n moved=0
  mkdir -p "$out"
  while IFS= read -r -d '' f; do
    base="$(basename "$f")"; parent="$(basename "$(dirname "$f")")"
    case "$parent" in
      "$(basename "$raw")"|bam_pass|bam_fail|bam_skip|bam|fastq_pass|fastq_fail|fastq|pass|fail) name="";;
      *) name="$parent";;
    esac
    if [ -z "$name" ]; then
      case "$base" in
        unclassified*) name=unclassified;;
        *) name="$(printf '%s' "$base" | sed -n 's/.*\(barcode[0-9][0-9]*\).*/\1/p' | head -1)"
           [ -n "$name" ] || name="${base%%.*}";;
      esac
    fi
    name="${name//[^A-Za-z0-9_-]/_}"
    mkdir -p "$out/$name"
    dest="$out/$name/$base"; n=1
    while [ -e "$dest" ]; do dest="$out/$name/${base%%.*}.$n.${base#*.}"; n=$((n + 1)); done
    mv "$f" "$dest"; moved=$((moved + 1))
  done < <(find "$raw" -type f \( -name '*.bam' -o -name '*.fastq' -o -name '*.fastq.gz' -o -name '*.fq' -o -name '*.fq.gz' \) -print0 | sort -z)
  rm -rf "$raw"
  [ "$moved" -gt 0 ]
}

