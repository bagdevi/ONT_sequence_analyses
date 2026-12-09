#!/usr/bin/env bash
# `ONT2cleanDuplex check`: verify tools, GPU and kit for the requested modules.
# Usage (sourced): run_checks "basecalling cleanreads"   -> returns 1 if any REQUIRED item is missing.

_CHK_FAIL=0
_ok()   { printf '  [ ok ]  %-26s %s\n' "$1" "${2:-}"; }
_bad()  { printf '  [FAIL]  %-26s %s\n' "$1" "${2:-}"; _CHK_FAIL=1; }
_warn() { printf '  [warn]  %-26s %s\n' "$1" "${2:-}"; }

_tool() {  # _tool <name> <version-cmd...>
  local name="$1"; shift
  local path; path="$(command -v "$name" 2>/dev/null || true)"
  if [ -z "$path" ]; then _bad "$name" "not found - $(tool_hint "$(basename "$name")")"; return; fi
  case "$path" in "${ONT_SHIM_DIR:-/nonexistent}"/*) path="$(readlink "$path")";; esac   # an explicit *_BIN from the config: show the real file
  local v=""; [ $# -gt 0 ] && v="$("$@" 2>&1 | head -1 | tr -d '\r')" || true
  _ok "$name" "$v  ($path)"
}

run_checks() {
  local steps=" $1 "
  _CHK_FAIL=0
  echo "Config file : ${CONFIG_USED:-<none - using built-in defaults>}"
  echo

  if [[ "$steps" == *" basecalling "* ]]; then
    echo "basecalling"
    _tool "$DORADO_BIN" "$DORADO_BIN" --version
    if command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi -L >/dev/null 2>&1; then
      _ok "NVIDIA GPU" "$(nvidia-smi -L | head -1)"
    else
      _bad "NVIDIA GPU" "nvidia-smi found no GPU (dorado basecaller / duplex needs one)"
    fi
    _tool samtools samtools --version
    if [ "${MULTIPLEXED,,}" = no ]; then _ok "$POD5_BIN" "(not needed: kit is not multiplexed)"
    else _tool "$POD5_BIN" "$POD5_BIN" --version; fi
    [ -n "$KIT_NAME" ] && _ok "kit" "$KIT_NAME (multiplexed: ${MULTIPLEXED})" || _warn "kit" "not set (every run needs --kit SQK-NBD114-24 or KIT_NAME in the config)"
    echo
  fi

  if [[ "$steps" == *" cleanreads "* ]]; then
    echo "cleanreads"
    _tool "$DORADO_BIN" "$DORADO_BIN" --version
    [ -n "$KIT_NAME" ] && _ok "kit" "$KIT_NAME (dorado demux --kit-name / dorado trim --sequencing-kit)" || _warn "kit" "not set (every run needs --kit SQK-NBD114-24 or KIT_NAME in the config)"
    if command -v samtools >/dev/null 2>&1; then _ok samtools "(BAM input)"
    else _warn samtools "not found - only needed when the input is BAM (not for FASTQ input)"; fi
    if [ "$USE_PORECHOP" = 1 ]; then
      if command -v porechop >/dev/null 2>&1 && ! porechop --version >/dev/null 2>&1; then
        _bad "porechop" "installed but does not start - run ./install.sh --skip-env --skip-dorado (builds Porechop 0.2.4 into tools/)"
      else _tool porechop porechop --version; fi
    fi
    _tool NanoFilt NanoFilt --version
    echo
  fi

  if [ "$_CHK_FAIL" = 1 ]; then echo "Some required items are missing (see [FAIL] above)."; return 1; fi
  echo "All required items found."
}
