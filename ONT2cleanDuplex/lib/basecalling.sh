#!/usr/bin/env bash
# MODULE basecalling - pod5 -> duplex BAM(s) + a table of how many duplex reads were produced
#
# in : POD5_DIR (folder with .pod5 files), KIT_NAME, MULTIPLEXED (yes|no)
# out: $BASECALL_DIR/duplex/<barcode>.duplex.bam    one per barcode (multiplexing kit)
#      $BASECALL_DIR/duplex/<NAME>.duplex.bam       one for the whole run (non-multiplexing kit)
#      $BASECALL_DIR/counts/duplex_counts.tsv
#
# multiplexing kit:
#   1. dorado basecaller <model> pod5 --kit-name KIT > simplex calls.bam      (reads get a barcode tag)
#   2. dorado demux --no-classify -> one BAM per barcode (+ unclassified)
#   3. per barcode: read IDs -> pod5 subset -> dorado duplex <model> on that subset
#   4. counts table
#   The simplex calls and the demultiplexed BAMs are only needed to find out which reads belong to which
#   barcode (duplex starts again from the pod5 data), so they are deleted afterwards (KEEP_INTERMEDIATE=1 keeps them).
# non-multiplexing kit:
#   dorado duplex <model> pod5 > <NAME>.duplex.bam, then the counts table.
set -euo pipefail
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"
set_defaults

: "${POD5_DIR:?POD5_DIR is not set}"
: "${BASECALL_DIR:?BASECALL_DIR is not set}"
: "${NAME:?NAME is not set}"
case "${MULTIPLEXED,,}" in yes|y|1|true) MUX=1;; no|n|0|false) MUX=0;; *) die "MULTIPLEXED must be yes or no here (the launcher decides it from the kit name)";; esac

DUPLEX_DIR="$BASECALL_DIR/duplex"; COUNTS_DIR="$BASECALL_DIR/counts"; TMP="$BASECALL_DIR/intermediate"
COUNTS="$COUNTS_DIR/duplex_counts.tsv"

log "BASECALLING (sample: $NAME)"
log "  pod5 folder : $POD5_DIR"
log "  output      : $BASECALL_DIR"
log "  kit         : $KIT_NAME  ->  $([ "$MUX" = 1 ] && echo 'multiplexed: basecall + demux, then duplex per barcode' || echo 'not multiplexed: dorado duplex on the whole run')"
log "  model       : $DORADO_MODEL"

if is_dry; then
  if [ "$MUX" = 1 ]; then
    log_cmd "$DORADO_BIN" basecaller "$DORADO_MODEL" "$POD5_DIR" --kit-name "$KIT_NAME" $DORADO_EXTRA ">" "$TMP/simplex/calls.bam"
    log_cmd "$DORADO_BIN" demux --no-classify --output-dir "$TMP/demux_raw" $DORADO_DEMUX_EXTRA "$TMP/simplex/calls.bam"
    log "  for every barcode (unclassified left out unless INCLUDE_UNCLASSIFIED=1):"
    log "    samtools view | cut -f1 -> read-ID csv;  pod5 subset --csv ... --missing-ok --force-overwrite"
    log_cmd "$DORADO_BIN" duplex "$DORADO_MODEL" "<pod5 subset of the barcode>" $DORADO_EXTRA ">" "$DUPLEX_DIR/<barcode>.duplex.bam"
    log "  then the duplex counts table, then the simplex/demux/pod5-subset intermediates are removed"
  else
    log_cmd "$DORADO_BIN" duplex "$DORADO_MODEL" "$POD5_DIR" $DORADO_EXTRA ">" "$DUPLEX_DIR/$NAME.duplex.bam"
    log "  then the duplex counts table"
  fi
  exit 0
fi

[ -d "$POD5_DIR" ] || die "pod5 folder not found: $POD5_DIR"
[ -n "$(find "$POD5_DIR" -name '*.pod5' -print -quit)" ] || die "no .pod5 files found in $POD5_DIR"
need_tool "$DORADO_BIN"; need_tool samtools
[ "$MUX" = 0 ] || need_tool "$POD5_BIN"
mkdir -p "$DUPLEX_DIR" "$COUNTS_DIR"
shopt -s nullglob

# ---- dorado duplex with a log, a crash check and one retry --------------------------------------
# dorado's own messages go to  $BASECALL_DIR/logs/dorado_duplex_<sample>.log  (and to the screen). If dorado crashes
# (e.g. exit 139 = segmentation fault) the call is repeated once with DORADO_DUPLEX_RETRY_EXTRA (default: --batchsize 64).
LOGS_DIR="$BASECALL_DIR/logs"
dorado_duplex() {   # dorado_duplex <pod5 folder> <output bam> <sample label>
  local in="$1" out="$2" label="$3" lg rc=0 attempt extra
  lg="$LOGS_DIR/dorado_duplex_$label.log"; mkdir -p "$LOGS_DIR"; : > "$lg"
  for attempt in 1 2; do
    extra="$DORADO_DUPLEX_EXTRA"
    if [ "$attempt" = 2 ]; then
      [ -n "$DORADO_DUPLEX_RETRY_EXTRA" ] || break
      extra="$extra $DORADO_DUPLEX_RETRY_EXTRA"
      warn "[$label] dorado duplex crashed (exit $rc) - trying once more with: $DORADO_DUPLEX_RETRY_EXTRA"
    fi
    # shellcheck disable=SC2086
    log_cmd "$DORADO_BIN" duplex "$DORADO_MODEL" "$in" $DORADO_EXTRA $extra
    set +e   # stdout -> the BAM, stderr -> screen and log; rc = dorado's own exit status
    # shellcheck disable=SC2086
    "$DORADO_BIN" duplex "$DORADO_MODEL" "$in" $DORADO_EXTRA $extra 2>&1 >"$out.part" | tee -a "$lg" >&2
    rc=${PIPESTATUS[0]}
    set -e
    if [ "$rc" = 0 ]; then mv "$out.part" "$out"; return 0; fi
    rm -f "$out.part"
  done
  warn "[$label] dorado duplex failed (exit $rc$([ "$rc" = 139 ] && echo ', segmentation fault'; [ "$rc" = 137 ] && echo ', killed - out of memory?')); log: $lg"
  tail -n 5 "$lg" | sed 's/^/        /' >&2
  return "$rc"
}

# ---- counts ------------------------------------------------------------------------------
write_counts() {
  local b s
  printf 'sample\ttotal_reads\tduplex_reads_dx1\tsimplex_with_duplex_offspring_dx-1\tsimplex_without_duplex_dx0\tno_dx_tag\tpct_duplex\tpct_simplex_with_offspring\tpct_simplex_without_duplex\n' > "$COUNTS"
  for b in "$DUPLEX_DIR"/*.duplex.bam; do
    s="$(basename "$b" .duplex.bam)"
    samtools view "$b" | awk -v s="$s" 'BEGIN{OFS="\t"}
      function pct(x,t){ return t>0 ? sprintf("%.2f", 100*x/t) : "0.00" }
      { n++; d="x"; for(i=12;i<=NF;i++) if($i ~ /^dx:i:/) d=substr($i,6)
        if(d=="1") a++; else if(d=="-1") p++; else if(d=="0") z++; else u++ }
      END{ print s, n+0, a+0, p+0, z+0, u+0, pct(a,n), pct(p,n), pct(z,n) }' >> "$COUNTS"
  done
  log "duplex counts ($COUNTS):"
  column -t -s $'\t' "$COUNTS" 2>/dev/null | sed 's/^/    /' >&2 || sed 's/^/    /' "$COUNTS" >&2
}

finished() { [ ${#duplex_done[@]} -gt 0 ]; }
duplex_done=( "$DUPLEX_DIR"/*.duplex.bam )
if finished && [ ! -d "$TMP" ] && [ "$FORCE" != 1 ]; then
  log "duplex BAM file(s) already present in $DUPLEX_DIR - skipping basecalling (use --force to redo)"
  write_counts; exit 0
fi
if [ "$FORCE" = 1 ]; then rm -rf "$DUPLEX_DIR" "$TMP"; mkdir -p "$DUPLEX_DIR"; fi

# ---- not multiplexed ------------------------------------------------------------------
if [ "$MUX" = 0 ]; then
  out="$DUPLEX_DIR/$NAME.duplex.bam"
  dorado_duplex "$POD5_DIR" "$out" "$NAME" || die "dorado duplex failed for the whole run (see $LOGS_DIR/dorado_duplex_$NAME.log)"
  write_counts
  log "BASECALLING finished: $out"
  exit 0
fi

# ---- multiplexed ------------------------------------------------------------------------
mkdir -p "$TMP/simplex"
CALLS="$TMP/simplex/calls.bam"
if [ -s "$CALLS" ]; then log "simplex calls already present - reusing $CALLS"
else
  log "[1/4] simplex basecalling with barcode kit tagging"
  log_cmd "$DORADO_BIN" basecaller "$DORADO_MODEL" "$POD5_DIR" --kit-name "$KIT_NAME" $DORADO_EXTRA
  # shellcheck disable=SC2086
  "$DORADO_BIN" basecaller "$DORADO_MODEL" "$POD5_DIR" --kit-name "$KIT_NAME" $DORADO_EXTRA > "$CALLS.part"
  mv "$CALLS.part" "$CALLS"
fi

DEMUX="$TMP/demux"
if [ -n "$(find "$DEMUX" -name '*.bam' -print -quit 2>/dev/null)" ]; then log "demultiplexed BAMs already present - reusing $DEMUX"
else
  log "[2/4] splitting the reads by barcode (dorado demux --no-classify)"
  rm -rf "$DEMUX" "$TMP/demux_raw"
  # shellcheck disable=SC2086
  run "$DORADO_BIN" demux --no-classify --output-dir "$TMP/demux_raw" $DORADO_DEMUX_EXTRA "$CALLS"
  flatten_demux_tree "$TMP/demux_raw" "$DEMUX" || die "dorado demux produced no BAM files"
fi

log "[3/4] duplex basecalling for each barcode"
RECURSIVE=""; [ -n "$(find "$POD5_DIR" -mindepth 1 -type d -print -quit)" ] && RECURSIVE="--recursive"
nbar=0; failed=()
for d in "$DEMUX"/*/; do
  sample="$(basename "$d")"
  if [ "$sample" = unclassified ] && [ "$INCLUDE_UNCLASSIFIED" != 1 ]; then log "[$sample] left out (INCLUDE_UNCLASSIFIED=1 to include it)"; continue; fi
  out="$DUPLEX_DIR/$sample.duplex.bam"
  nbar=$((nbar + 1))
  if [ -s "$out" ]; then log "[$sample] duplex BAM already exists - keeping"; continue; fi
  bams=( "$d"*.bam )
  [ ${#bams[@]} -gt 0 ] || continue
  sample_pod5="$TMP/pod5_by_barcode/$sample"; mapping="$TMP/pod5_by_barcode/$sample.mapping.csv"
  rm -rf "$sample_pod5"; mkdir -p "$sample_pod5"
  # read_id -> output POD5 filename mapping for pod5 subset
  printf 'filename,read_id\n' > "$mapping"
  for b in "${bams[@]}"; do samtools view "$b" | cut -f1; done | sort -u \
    | awk -v out="$sample.pod5" 'BEGIN{OFS=","} {print out, $1}' >> "$mapping"
  nreads=$(( $(wc -l < "$mapping") - 1 ))
  if [ "$nreads" -le 0 ]; then warn "[$sample] no reads - skipped"; continue; fi
  log "[$sample] $nreads simplex reads -> pod5 subset -> dorado duplex"
  # shellcheck disable=SC2086
  "$POD5_BIN" subset "$POD5_DIR" --csv "$mapping" --output "$sample_pod5" --missing-ok --force-overwrite $RECURSIVE
  if [ -z "$(find "$sample_pod5" -name '*.pod5' -size +0c -print -quit 2>/dev/null)" ]; then
    warn "[$sample] pod5 subset is empty (none of the $nreads read IDs was found in $POD5_DIR) - skipped"; failed+=( "$sample(empty pod5 subset)" ); continue
  fi
  # a crash in one barcode does not stop the others; the failed ones are listed at the end and their pod5 subset is kept
  if dorado_duplex "$sample_pod5" "$out" "$sample"; then
    [ "$KEEP_INTERMEDIATE" = 1 ] || rm -rf "$sample_pod5"
  else
    failed+=( "$sample" )
  fi
done
[ "$nbar" -gt 0 ] || die "no barcodes found after demultiplexing (is KIT_NAME=$KIT_NAME right for this run?)"

log "[4/4] counting duplex reads"
write_counts

if [ ${#failed[@]} -gt 0 ]; then
  warn "dorado duplex did not work for: ${failed[*]}"
  warn "the other barcodes are done and kept. Their pod5 subsets and the demux BAMs stay in $TMP; fix the cause (see $LOGS_DIR/dorado_duplex_<barcode>.log) and rerun the same command: finished barcodes are skipped."
  exit 1
fi

if [ "$KEEP_INTERMEDIATE" = 1 ]; then log "keeping the intermediate files in $TMP"
else rm -rf "$TMP"; log "removed the simplex calls, demultiplexed BAMs and pod5 subsets (duplex was run from the pod5 data)"; fi
log "BASECALLING finished: $(ls "$DUPLEX_DIR"/*.duplex.bam | wc -l | tr -d ' ') duplex BAM file(s) in $DUPLEX_DIR"
