#!/usr/bin/env bash
# ONT2cleanDuplex installer - no root needed.
# For EVERY program the pipeline uses (Dorado, pod5, samtools, Porechop, NanoFilt):
#   1. you give the path of an existing executable (--dorado-path, --samtools-path, ... see --help)  -> it is used, nothing is installed
#   2. otherwise it is downloaded and installed here (conda env in tools/env for samtools + NanoFilt; pod5 with pip;
#      tools/<name>/ for Dorado and Porechop)
#   3. the path that ends up being used is written to config/ONT2cleanDuplex.conf (DORADO_BIN=..., SAMTOOLS_BIN=..., ...)
# ONT2cleanDuplex adds the conda env, Dorado's bin/ and every configured executable to PATH at run time - nothing to export by hand
set -euo pipefail

HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
PREFIX="$HERE/tools"
ENV_NAME=""
DORADO_VERSION="2.1.1"
PORECHOP_VERSION="0.2.4"
# version used when samtools has to be downloaded and built here (conda normally provides it; see "other tools" below)
SAMTOOLS_VERSION="1.21"
TOOL_KEYS=(samtools nanofilt pod5)
declare -A UPATH=() TPATH=() SKIP=()     # UPATH: executable given by the user   TPATH: executable that will be used (-> config file)
DO_ENV=1 DO_PORECHOP=1 DO_DORADO=1 LINK_BIN="" DRY=0 INSTALL_MINIFORGE=0
USER_DORADO="" USER_PORECHOP="" PORECHOP_TARBALL=""
CONF_WRITTEN=0 PROBLEMS=()

DORADO_URL_BASE="https://cdn.oxfordnanoportal.com/software/analysis"
MINIFORGE_URL="https://github.com/conda-forge/miniforge/releases/latest/download/Miniforge3-Linux-x86_64.sh"

usage() { cat <<EOF
Usage: ./install.sh [options]

Every program is either one you already have (give its path) or it is downloaded and installed here.

Use an existing program (no install; the path goes into config/ONT2cleanDuplex.conf):
  --dorado-path FILE      dorado                  --pod5-path FILE       pod5
  --samtools-path FILE    samtools                --nanofilt-path FILE   NanoFilt
  --porechop-path FILE    porechop
  --skip-tool NAME        do not install NAME at all (dorado pod5 samtools nanofilt porechop; repeatable)

Where things go:
  --prefix DIR            where downloaded tools are placed        (default: $PREFIX)
  --env-name NAME         use a NAMED conda environment instead of <prefix>/env
  --install-miniforge     install Miniforge (conda) into <prefix>/miniforge3 if no conda/mamba is found (or the conda found is too old)
  --skip-env              no conda at all: tools found in PATH are used, the rest is downloaded and built directly into <prefix>
  --link-bin DIR          symlink 'ONT2cleanDuplex' into DIR (e.g. ~/.local/bin)

Versions (used when a tool is downloaded):
  --dorado-version X.Y.Z   (default: $DORADO_VERSION)
  --porechop-version X.Y.Z (default: $PORECHOP_VERSION)      --porechop-tarball FILE  (offline: Porechop source saved from GitHub)
  --samtools-version X.Y   (default: $SAMTOOLS_VERSION; only used when conda cannot provide samtools)

  --skip-dorado | --skip-pod5 | --skip-porechop     (same as --skip-tool NAME)
  --dry-run               show what would be done
  -h, --help
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --prefix) PREFIX="$(readlink -m "${2:?}")"; shift 2;;
    --env-name) ENV_NAME="${2:?}"; shift 2;;
    --dorado-version) DORADO_VERSION="${2:?}"; shift 2;;
    --install-miniforge) INSTALL_MINIFORGE=1; shift;;
    --samtools-path) UPATH[samtools]="$(readlink -m "${2:?}")"; shift 2;;
    --nanofilt-path) UPATH[nanofilt]="$(readlink -m "${2:?}")"; shift 2;;
    --pod5-path)     UPATH[pod5]="$(readlink -m "${2:?}")"; shift 2;;
    --samtools-version) SAMTOOLS_VERSION="${2:?}"; shift 2;;
    --skip-tool)
      case "${2:?}" in
        samtools|nanofilt|pod5) SKIP["$2"]=1;;
        dorado) DO_DORADO=0;; porechop) DO_PORECHOP=0;;
        *) echo "--skip-tool: unknown tool '$2' (dorado pod5 samtools nanofilt porechop)" >&2; exit 1;;
      esac; shift 2;;
    --dorado-path) USER_DORADO="$(readlink -m "${2:?}")"; DO_DORADO=0; shift 2;;
    --porechop-version) PORECHOP_VERSION="${2:?}"; shift 2;;
    --porechop-tarball) PORECHOP_TARBALL="$(readlink -m "${2:?}")"; shift 2;;
    --porechop-path) USER_PORECHOP="$(readlink -m "${2:?}")"; DO_PORECHOP=0; shift 2;;
    --skip-porechop) DO_PORECHOP=0; shift;;
    --link-bin) LINK_BIN="${2:?}"; shift 2;;
    --skip-env) DO_ENV=0; shift;;
    --skip-dorado) DO_DORADO=0; shift;;
    --skip-pod5) SKIP[pod5]=1; shift;;
    --dry-run) DRY=1; shift;;
    -h|--help) usage; exit 0;;
    *) echo "unknown option: $1" >&2; usage; exit 1;;
  esac
done

say()  { printf '\n\033[1m== %s\033[0m\n' "$*"; }
info() { printf '   %s\n' "$*"; }
warn() { printf '   WARNING: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
do_it() { if [ "$DRY" = 1 ]; then printf '   (dry run) %s\n' "$*"; else "$@"; fi; }

fetch() {  # fetch URL DEST   (dies on failure - for things that are required)
  local url="$1" dest="$2"
  if command -v curl >/dev/null 2>&1; then do_it curl -fL --retry 3 -o "$dest" "$url"
  elif command -v wget >/dev/null 2>&1; then do_it wget -O "$dest" "$url"
  else die "need curl or wget to download $url"; fi
}
try_fetch() {  # try_fetch URL DEST   (returns non-zero on failure, resumes partial downloads)
  local url="$1" dest="$2"
  if [ "$DRY" = 1 ]; then printf '   (dry run) download %s\n' "$url"; return 0; fi
  if command -v curl >/dev/null 2>&1; then curl -fL --retry 3 -C - -o "$dest" "$url"
  elif command -v wget >/dev/null 2>&1; then wget -c -O "$dest" "$url"
  else return 1; fi
}
problem() { warn "$*"; PROBLEMS+=("$*"); }

ENV_PREFIX=""
DORADO_DIR=""
PORECHOP_DIR=""

# ------------------------------------------------------------------ config file writer
write_config() {
  [ "$CONF_WRITTEN" = 0 ] || return 0
  CONF_WRITTEN=1
  # find an existing dorado when the installer did not download one
  DORADO_BIN_PATH=""
  if [ -n "$DORADO_DIR" ] && [ -x "$DORADO_DIR/bin/dorado" ]; then DORADO_BIN_PATH="$DORADO_DIR/bin/dorado"
  elif [ -n "$USER_DORADO" ]; then DORADO_BIN_PATH="$USER_DORADO"
  elif command -v dorado >/dev/null 2>&1; then DORADO_BIN_PATH="$(command -v dorado)"; fi
  PORECHOP_BIN_PATH=""
  if [ -n "$PORECHOP_DIR" ] && [ -x "$PORECHOP_DIR/bin/porechop" ]; then PORECHOP_BIN_PATH="$PORECHOP_DIR/bin/porechop"
  elif [ -n "$USER_PORECHOP" ]; then PORECHOP_BIN_PATH="$USER_PORECHOP"; fi
  local CONF="$HERE/config/ONT2cleanDuplex.conf"
  local BEGIN="# >>> install.sh managed block (re-written on every install) >>>"
  local END="# <<< install.sh managed block <<<"
  local block="$BEGIN"$'\n'
  [ -n "$ENV_PREFIX" ]        && block+="ENV_BIN=$ENV_PREFIX/bin"$'\n'
  # one line per tool: the executable that will be used (yours, the conda env's, or the one installed here)
  local k v
  for k in samtools nanofilt pod5; do
    v="${TPATH[$k]:-}"; [ -n "$v" ] || continue
    case "$k" in
      samtools) block+="SAMTOOLS_BIN=$v"$'\n';;
      nanofilt) block+="NANOFILT_BIN=$v"$'\n';;
      pod5)     block+="POD5_BIN=$v"$'\n';;
    esac
  done
  [ -n "$DORADO_BIN_PATH" ]   && block+="DORADO_BIN=$DORADO_BIN_PATH"$'\n'
  [ -n "$PORECHOP_BIN_PATH" ] && block+="PORECHOP_BIN=$PORECHOP_BIN_PATH"$'\n'
  block+="$END"
  say "Writing config/ONT2cleanDuplex.conf"
  if [ "$DRY" = 1 ]; then
    info "(dry run) would write this block to $CONF:"; printf '%s\n' "$block" | sed 's/^/      /'; return 0
  fi
  mkdir -p "$HERE/config"
  if [ -f "$CONF" ]; then
    # keep the user's own settings, replace only the managed block
    awk -v b="$BEGIN" -v e="$END" '$0==b{skip=1} !skip{print} $0==e{skip=0}' "$CONF" > "$CONF.tmp"
    { printf '%s\n' "$block"; cat "$CONF.tmp"; } > "$CONF"; rm -f "$CONF.tmp"
  else
    { printf '%s\n\n' "$block"; cat "$HERE/config/ONT2cleanDuplex.conf.example"; } > "$CONF"
  fi
  info "wrote $CONF"
  for k in samtools nanofilt pod5; do
    [ -n "${SKIP[$k]:-}" ] && continue
    [ -n "${TPATH[$k]:-}" ] && info "  $(printf '%-9s' "$k"): ${TPATH[$k]}" || info "  $(printf '%-9s' "$k"): NOT installed - rerun ./install.sh, or set its *_BIN in the config (see README)"
  done
  [ -n "$DORADO_BIN_PATH" ]  && info "  dorado : $DORADO_BIN_PATH" || info "  dorado : not found - set DORADO_BIN=/path/to/dorado in the config"
  [ -n "$PORECHOP_BIN_PATH" ] && info "  porechop: $PORECHOP_BIN_PATH" || info "  porechop: not installed here - cleanreads will use any 'porechop' in PATH (or set PORECHOP_BIN / USE_PORECHOP=0)"
}
# whatever happens later (a failed download, an error), the config file gets written
trap 'write_config || true' EXIT


say "Pre-flight checks"
[ "$(uname -s)" = Linux ] || die "this installer is for Linux only"
ARCH="$(uname -m)"
[ "$ARCH" = x86_64 ] || warn "architecture is $ARCH - the Dorado download below is for x86_64; use --skip-dorado and install a matching build yourself"
command -v tar >/dev/null || die "tar not found"
if command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi -L >/dev/null 2>&1; then info "NVIDIA GPU: $(nvidia-smi -L | head -1)"
else warn "no NVIDIA GPU / driver detected - basecalling (module basecalling) needs one; cleanreads does not"; fi
mkdir -p "$PREFIX"
info "tools will be placed in: $PREFIX"

# ------------------------------------------------------------------ helpers for the tools
tool_cmd() { case "$1" in samtools) echo samtools;; nanofilt) echo NanoFilt;; pod5) echo pod5;; esac; }
want() { [ -z "${UPATH[$1]:-}" ] && [ -z "${SKIP[$1]:-}" ]; }   # does this tool still have to be installed?

# check the executables the user gave
for k in "${TOOL_KEYS[@]}"; do
  [ -n "${UPATH[$k]:-}" ] || continue
  [ -f "${UPATH[$k]}" ] && [ -x "${UPATH[$k]}" ] || die "--$k-path: not an executable file: ${UPATH[$k]}"
done

# ------------------------------------------------------------------ conda env
ENV_PREFIX=""
CONDA=""
if [ "$DO_ENV" = 1 ]; then
  say "Conda environment (python + pip, and samtools / NanoFilt unless you gave a path for them)"
  for c in mamba micromamba conda; do command -v "$c" >/dev/null 2>&1 && { CONDA="$(command -v "$c")"; break; }; done
  if [ -z "$CONDA" ] && [ -x "$PREFIX/miniforge3/bin/conda" ]; then CONDA="$PREFIX/miniforge3/bin/conda"; fi
  if [ -z "$CONDA" ]; then
    if [ "$INSTALL_MINIFORGE" = 1 ]; then
      info "no conda/mamba found - installing Miniforge into $PREFIX/miniforge3"
      fetch "$MINIFORGE_URL" "$PREFIX/miniforge.sh"
      do_it bash "$PREFIX/miniforge.sh" -b -p "$PREFIX/miniforge3"
      CONDA="$PREFIX/miniforge3/bin/conda"
    else
      problem "conda/mamba not found - skipping the conda step; the tools are downloaded and built directly instead (slower, needs make + g++). To use conda: install Miniforge (https://github.com/conda-forge/miniforge) or rerun with --install-miniforge"
    fi
  fi
fi
if [ "$DO_ENV" = 1 ] && [ -n "$CONDA" ]; then
  info "using: $CONDA"
  # The classic conda solver can sit on "Solving environment" for HOURS with bioconda + conda-forge.
  # mamba/micromamba and conda >= 23.10 use the fast libmamba solver; older conda only if the plugin is there.
  SOLVER_ARGS=()
  if [ "$DRY" = 0 ]; then
    case "$(basename "$CONDA")" in
      mamba|micromamba) : ;;
      *)
        cver="$("$CONDA" --version 2>/dev/null | awk '{print $2}' || true)"
        if [ -n "$cver" ] && [ "$(printf '%s\n23.10.0\n' "$cver" | sort -V | head -1)" = "23.10.0" ]; then
          info "conda $cver: libmamba solver (default)"
        else
          chelp="$("$CONDA" env create --help 2>&1 || true)"; clist="$("$CONDA" list -n base 2>/dev/null || true)"
          if printf '%s\n' "$chelp" | grep -q -- '--solver' && printf '%s\n' "$clist" | grep -q '^conda-libmamba-solver'; then
            SOLVER_ARGS=(--solver libmamba); info "conda ${cver:-?}: using --solver libmamba"
          elif [ "$INSTALL_MINIFORGE" = 1 ]; then
            # the person's conda is old (classic solver) - use a private Miniforge (fast solver) and leave theirs alone
            if [ ! -x "$PREFIX/miniforge3/bin/conda" ]; then
              info "conda ${cver:-?} has the slow classic solver - installing a private Miniforge into $PREFIX/miniforge3 instead (your conda is not touched)"
              fetch "$MINIFORGE_URL" "$PREFIX/miniforge.sh"
              bash "$PREFIX/miniforge.sh" -b -p "$PREFIX/miniforge3" || die "Miniforge install failed - see the messages above"
            fi
            CONDA="$PREFIX/miniforge3/bin/conda"; info "using: $CONDA"
          else
            warn "conda ${cver:-?} has the slow classic solver: 'Solving environment' can take hours. Press Ctrl-C and rerun with --install-miniforge (private conda in tools/), or install mamba / conda-libmamba-solver / update conda (>= 23.10)."
          fi
        fi;;
    esac
  fi
  export CONDA_CHANNEL_PRIORITY=strict      # faster, and avoids mixing conda-forge / bioconda builds

  # the environment holds python + pip (pod5 is installed with pip) and only the tools you did not supply yourself
  conda_pkgs=("python >=3.8" "pip" "curl")
  want samtools && conda_pkgs+=("samtools >=1.17")
  want nanofilt && conda_pkgs+=("nanofilt")
  ENVFILE="$PREFIX/environment.generated.yml"
  if [ "$DRY" = 0 ]; then
    { echo "name: ${ENV_NAME:-ONT2cleanDuplex}"; echo "channels:"; echo "  - conda-forge"; echo "  - bioconda"; echo "  - nodefaults"; echo "dependencies:"
      for p in "${conda_pkgs[@]}"; do echo "  - $p"; done; } > "$ENVFILE"
  fi
  info "packages: ${conda_pkgs[*]}"
  info "creating/updating the conda environment (solving takes a few minutes with a fast solver) ..."
  if [ -n "$ENV_NAME" ]; then ENV_ARGS=(-n "$ENV_NAME"); ENV_DIR=""; else ENV_DIR="$PREFIX/env"; ENV_ARGS=(-p "$ENV_DIR"); fi
  exists=0
  if [ -n "$ENV_DIR" ]; then
    if [ -x "$ENV_DIR/bin/python" ]; then exists=1; fi
  elif "$CONDA" env list 2>/dev/null | awk '{print $1}' | grep -qx "$ENV_NAME"; then exists=1; fi
  if [ "$exists" = 1 ]; then
    info "environment exists - updating"
    do_it "$CONDA" env update -y ${SOLVER_ARGS[@]+"${SOLVER_ARGS[@]}"} "${ENV_ARGS[@]}" -f "$ENVFILE" --prune \
      || problem "conda environment update failed (see above) - tools are taken from it where they exist, the rest is installed directly"
  else
    do_it "$CONDA" env create -y ${SOLVER_ARGS[@]+"${SOLVER_ARGS[@]}"} "${ENV_ARGS[@]}" -f "$ENVFILE" \
      || problem "conda environment creation failed (see above) - the tools are downloaded and installed directly instead"
  fi
  if [ "$DRY" = 0 ]; then
    if [ -n "$ENV_DIR" ]; then ENV_PREFIX="$ENV_DIR"
    else ENV_PREFIX="$("$CONDA" run -n "$ENV_NAME" bash -c 'echo "$CONDA_PREFIX"' 2>/dev/null | tail -1 || true)"; fi
    if [ -d "$ENV_PREFIX/bin" ] && [ -x "$ENV_PREFIX/bin/python" ]; then info "environment: $ENV_PREFIX"; else ENV_PREFIX=""; fi
  fi
fi

# ------------------------------------------------------------------ the other tools: yours, from conda, or downloaded
# order for every tool: 1. the executable you gave (--<tool>-path)   2. the conda environment above
#                       3. already in PATH (only with --skip-env)    4. downloaded and built / unpacked into <prefix> (best effort)
need_cc() {  # need_cc NAME : make + a C/C++ compiler
  command -v make >/dev/null 2>&1 && command -v g++ >/dev/null 2>&1 && command -v gcc >/dev/null 2>&1 && return 0
  problem "$1 has to be built from source and needs make + gcc/g++ (apt install build-essential / yum groupinstall 'Development Tools'). Or install $1 yourself and give --$2-path"
  return 1
}
unpack() { mkdir -p "$2" && tar -xf "$1" -C "$2" --strip-components=1; }   # unpack TARBALL DIR
py_for_pip() {   # a python that pip can install into: the conda env's, else a private venv in <prefix>/pyenv
  if [ -n "$ENV_PREFIX" ] && [ -x "$ENV_PREFIX/bin/python" ]; then echo "$ENV_PREFIX/bin/python"; return 0; fi
  if [ ! -x "$PREFIX/pyenv/bin/python" ]; then python3 -m venv "$PREFIX/pyenv" >&2 || return 1; fi
  echo "$PREFIX/pyenv/bin/python"
}
fb_pip() {       # fb_pip KEY PIP-PACKAGE COMMAND
  local py; py="$(py_for_pip)" || { problem "$3: python3 with venv/pip is needed to install it - install python3-venv, or give --$1-path"; return 1; }
  if "$py" -m pip install --upgrade "$2" >&2 && [ -x "$(dirname "$py")/$3" ]; then TPATH[$1]="$(dirname "$py")/$3"
  else problem "$3: 'pip install $2' failed (see above) - give --$1-path /path/to/$3"; return 1; fi
}
fb_pod5()     { fb_pip pod5 pod5 pod5; }
fb_nanofilt() { fb_pip nanofilt NanoFilt NanoFilt; }
fb_samtools() {
  local d="$PREFIX/samtools-$SAMTOOLS_VERSION" tb="$PREFIX/samtools-$SAMTOOLS_VERSION.tar.bz2" src
  if [ ! -x "$d/bin/samtools" ]; then
    need_cc samtools samtools || return 1
    try_fetch "https://github.com/samtools/samtools/releases/download/$SAMTOOLS_VERSION/samtools-$SAMTOOLS_VERSION.tar.bz2" "$tb" \
      || { problem "samtools download failed - give --samtools-path"; return 1; }
    src="$d.src"; rm -rf "$src" "$d"; unpack "$tb" "$src" || { problem "samtools unpack failed"; return 1; }
    if ( cd "$src" && { ./configure --prefix="$d" --without-curses || ./configure --prefix="$d" --without-curses --disable-bz2 --disable-lzma; } \
         && make -j"$(nproc 2>/dev/null || echo 2)" && make install ) >"$PREFIX/build_samtools.log" 2>&1; then rm -rf "$src" "$tb"
    else tail -5 "$PREFIX/build_samtools.log" >&2; problem "samtools build failed (log: $PREFIX/build_samtools.log; it needs the zlib development files: apt install zlib1g-dev / yum install zlib-devel) - or give --samtools-path"; return 1; fi
  fi
  TPATH[samtools]="$d/bin/samtools"
}
resolve_tool() {  # resolve_tool KEY  ->  TPATH[KEY]
  local k="$1" c; c="$(tool_cmd "$k")"
  if [ -n "${SKIP[$k]:-}" ]; then info "$c: skipped (--skip-tool $k)"; return 0; fi
  if [ -n "${UPATH[$k]:-}" ]; then TPATH[$k]="${UPATH[$k]}"; info "$c: your executable ${UPATH[$k]}"; return 0; fi
  if [ -n "$ENV_PREFIX" ] && [ -x "$ENV_PREFIX/bin/$c" ]; then TPATH[$k]="$ENV_PREFIX/bin/$c"; info "$c: $ENV_PREFIX/bin/$c (conda environment)"; return 0; fi
  if [ "$DO_ENV" = 0 ] && command -v "$c" >/dev/null 2>&1; then TPATH[$k]="$(command -v "$c")"; info "$c: found in PATH: ${TPATH[$k]}"; return 0; fi
  if [ "$DRY" = 1 ]; then info "(dry run) $c would be installed (conda environment, else downloaded into $PREFIX)"; return 0; fi
  info "$c: not provided by conda - downloading and installing it into $PREFIX"
  "fb_$k" || true
  [ -z "${TPATH[$k]:-}" ] || info "$c: ${TPATH[$k]}"
}

say "Tools: samtools, NanoFilt, pod5"
for k in "${TOOL_KEYS[@]}"; do resolve_tool "$k"; done

# ------------------------------------------------------------------ Dorado
DORADO_DIR=""
if [ "$DO_DORADO" = 1 ]; then
  say "Dorado $DORADO_VERSION (Oxford Nanopore Technologies)"
  info "Dorado is distributed by Oxford Nanopore under the ONT Public License; it is downloaded from the official ONT site, not bundled."
  D="dorado-${DORADO_VERSION}-linux-x64"
  if [ -x "$PREFIX/$D/bin/dorado" ]; then info "already installed: $PREFIX/$D"
  else
    if try_fetch "$DORADO_URL_BASE/$D.tar.gz" "$PREFIX/$D.tar.gz" && { [ "$DRY" = 1 ] || tar -xzf "$PREFIX/$D.tar.gz" -C "$PREFIX"; }; then
      rm -f "$PREFIX/$D.tar.gz"
    else
      problem "Dorado download/extract failed - continuing. Install dorado yourself and set DORADO_BIN in the config (or rerun with --dorado-path /path/to/dorado)."
    fi
  fi
  DORADO_DIR="$PREFIX/$D"
  [ "$DRY" = 1 ] || [ -x "$DORADO_DIR/bin/dorado" ] || { DORADO_DIR=""; problem "dorado not found after install - check --dorado-version (releases: https://github.com/nanoporetech/dorado/releases)"; }
fi

# ------------------------------------------------------------------ Porechop (downloaded and built here, NOT from conda)
PORECHOP_DIR=""
if [ "$DO_PORECHOP" = 1 ]; then
  say "Porechop $PORECHOP_VERSION (rrwick/Porechop, built from source into $PREFIX)"
  D="Porechop-$PORECHOP_VERSION"; PD="$PREFIX/$D"
  if [ -x "$PD/bin/porechop" ] && "$PD/bin/porechop" --version >/dev/null 2>&1; then info "already installed: $PD"
  else
    mkdir -p "$PREFIX"
    tb="$PREFIX/$D.tar.gz"; got=0
    if [ -n "$PORECHOP_TARBALL" ]; then [ -s "$PORECHOP_TARBALL" ] && { tb="$PORECHOP_TARBALL"; got=1; } || problem "--porechop-tarball $PORECHOP_TARBALL not found"
    else
      for u in "https://github.com/rrwick/Porechop/archive/refs/tags/v$PORECHOP_VERSION.tar.gz" "https://github.com/rrwick/Porechop/archive/v$PORECHOP_VERSION.tar.gz"; do
        if try_fetch "$u" "$tb"; then got=1; break; fi
      done
      [ "$got" = 1 ] || problem "Porechop download failed - continuing. Save https://github.com/rrwick/Porechop/releases/tag/v$PORECHOP_VERSION (source code .tar.gz) and rerun with --porechop-tarball FILE --skip-env --skip-dorado"
    fi
    if [ "$got" = 1 ]; then
      if [ "$DRY" = 1 ]; then info "(dry run) unpack, make, create $PD/bin/porechop"
      elif ! command -v g++ >/dev/null 2>&1; then
        problem "Porechop needs a C++ compiler (g++ >= 4.9.1) to build and none was found. Install one (e.g. apt install g++ / yum install gcc-c++ / conda install -c conda-forge gxx_linux-64), then rerun with --skip-env --skip-dorado"
      else
        rm -rf "$PD"; mkdir -p "$PD"
        if tar -xzf "$tb" -C "$PD" --strip-components=1 && ( cd "$PD" && make ); then
          mkdir -p "$PD/bin"
          # a launcher that runs Porechop straight from its folder (no pip / setuptools / pkg_resources involved)
          printf '#!/usr/bin/env bash\nexec "${PORECHOP_PYTHON:-python3}" "%s/porechop-runner.py" "$@"\n' "$PD" > "$PD/bin/porechop"
          chmod +x "$PD/bin/porechop"
        else problem "Porechop unpack/build failed - see the messages above. You need g++ with C++14 support; or rerun with --porechop-path /path/to/porechop"; fi
      fi
      [ "$tb" != "$PREFIX/$D.tar.gz" ] || rm -f "$tb"
    fi
  fi
  PORECHOP_DIR="$PD"
  if [ "$DRY" = 1 ]; then :
  elif [ -x "$PD/bin/porechop" ] && PATH="${ENV_PREFIX:+$ENV_PREFIX/bin:}$PATH" "$PD/bin/porechop" --version >/dev/null 2>&1; then info "porechop works: $PD/bin/porechop"
  else PORECHOP_DIR=""; problem "porechop is not usable (see above). cleanreads can run without it:  --set USE_PORECHOP=0   (or fix and rerun ./install.sh --skip-env --skip-dorado)"; fi
fi

if [ -n "$LINK_BIN" ]; then
  mkdir -p "$LINK_BIN"; do_it ln -sf "$HERE/bin/ONT2cleanDuplex" "$LINK_BIN/ONT2cleanDuplex"
  info "linked: $LINK_BIN/ONT2cleanDuplex  (make sure $LINK_BIN is in your PATH)"
fi

write_config
if [ ${#PROBLEMS[@]} -gt 0 ]; then
  say "Installed, but with ${#PROBLEMS[@]} problem(s) to fix"
  for p in "${PROBLEMS[@]}"; do info "- $p"; done
else
  say "Done"
fi
say "Next steps"
CONF="$HERE/config/ONT2cleanDuplex.conf"
info "1. Check the installation:   $HERE/bin/ONT2cleanDuplex check --kit SQK-NBD114-24"
info "2. Run:                      $HERE/bin/ONT2cleanDuplex basecalling-cleanreads -i /path/to/pod5 -o /path/to/results --kit SQK-NBD114-24"
info "   (settings such as MIN_Q, MIN_LEN, DORADO_MODEL can be changed in $CONF)"
if [ "$DRY" = 0 ]; then "$HERE/bin/ONT2cleanDuplex" check || true; fi
