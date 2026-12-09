#!/usr/bin/env bash
# MODULE cleanreads - duplex reads (BAM or FASTQ) -> clean FASTQ + FASTA + a report of what each step removed
#
# in : CLEAN_IN   ONE file (.bam .fastq .fq .fastq.gz .fq.gz) = one sample, or
#                 a folder:  - files directly inside it            -> one sample per file
#                            - sub-folders (also nested, any depth) -> one sample per sub-folder
#                              (all reads files of that folder are joined)
#                 unclassified*, *_fail and *_skip are ignored
#      KIT_NAME, MULTIPLEXED (yes|no)
# out: $CLEAN_DIR/fastq/<sample>.clean.fastq      clean reads, headers renamed <sample>-001, -002 ...
#      $CLEAN_DIR/fasta/<BCnn|sample>.fasta        ALL clean reads as FASTA (e.g. for BLAST, Flye, ... afterwards)
#      $CLEAN_DIR/cleanreads_report.tsv / .html    reads and bases left after every step
#      $CLEAN_DIR/sample_map.tsv, skipped_samples.txt, work/
#
# steps, per sample:
#   1. remove the simplex reads that contributed to a duplex read   (dx:i:-1)
#   2. multiplexed data:  dorado demux --kit-name KIT  again on this barcode's reads (trims barcodes + adapters)
#      other data:        dorado trim --sequencing-kit KIT --no-trim-primers        (trims adapters, no primers)
#   3. porechop (adapter clean-up, can be switched off: USE_PORECHOP=0)
#   4. NanoFilt: minimum average Q  ->  minimum length  ->  GC window
#   5. rename the read headers, write FASTQ and FASTA, write the report
set -euo pipefail
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"
set_defaults

: "${CLEAN_IN:?CLEAN_IN is not set}"
: "${CLEAN_DIR:?CLEAN_DIR is not set}"
: "${NAME:?NAME is not set}"
case "${MULTIPLEXED,,}" in yes|y|1|true) MUX=1;; no|n|0|false) MUX=0;; *) die "MULTIPLEXED must be yes or no here (the launcher decides it from the kit name)";; esac

log "CLEANREADS: remove simplex parents, trim, filter   (sample set: $NAME)"
log "  input  : $CLEAN_IN"
log "  output : $CLEAN_DIR"
log "  kit    : $KIT_NAME ($([ "$MUX" = 1 ] && echo multiplexed || echo 'not multiplexed'))"
log "  filter : porechop=$([ "$USE_PORECHOP" = 1 ] && echo on || echo off), min avg Q $MIN_Q, min length $MIN_LEN, GC $MIN_GC-$MAX_GC | FASTA: all clean reads"

if is_dry; then
  log "(dry run) for every sample in the input:"
  log '    1. remove simplex reads that contributed to duplex reads (dx:i:-1)'
  if [ "$MUX" = 1 ]; then
    log "    2. dorado demux --kit-name $KIT_NAME --emit-fastq   (again, on this barcode's reads: trims barcodes and adapters)"
  else
    log "    2. dorado trim --sequencing-kit $KIT_NAME --no-trim-primers --emit-fastq"
  fi
  [ "$USE_PORECHOP" = 1 ] && log "    3. porechop"
  log "    4. NanoFilt -q $MIN_Q  ->  NanoFilt -l $MIN_LEN  ->  NanoFilt --minGC $MIN_GC --maxGC $MAX_GC"
  log "    5. rename_fastq_header.sh -> fastq/<sample>.clean.fastq ; FASTA copy of all clean reads -> fasta/ ; report"
  exit 0
fi

[ -e "$CLEAN_IN" ] || die "cleanreads input not found: $CLEAN_IN"
need_tool "$DORADO_BIN"; need_tool NanoFilt
if [ "$USE_PORECHOP" = 1 ]; then
  need_tool porechop
  porechop --version >/dev/null 2>&1 || die "porechop is installed but does not start (typically: ModuleNotFoundError: No module named 'pkg_resources').
  Fix:  ./install.sh --skip-env --skip-dorado    (downloads and builds Porechop 0.2.4 into tools/; needs g++)
  Or skip this optional adapter clean-up:  --set USE_PORECHOP=0"
fi

# ---- find the samples in the input --------------------------------------------------
# A "sample" is
#   * a single file given as input                                       (one BAM / FASTQ file)
#   * every reads file lying directly in the input folder                (one sample per file;
#                                                                         CLEAN_POOL=1 -> all of them = one sample)
#   * every sub-folder (at any depth) that holds reads files             (all its files = one sample,
#                                                                         named after the folder, e.g. barcode01/)
# Folders/files called unclassified* and *_fail / *_skip folders are left out.
shopt -s nullglob
is_reads_file() { case "$1" in *.bam|*.fastq|*.fq|*.fastq.gz|*.fq.gz) return 0;; esac; return 1; }
skipped_name()  { case "$1" in unclassified*|exExSimplex_*|*_fail|*_skip|.*) return 0;; esac; return 1; }
safe() { local x="${1//[^A-Za-z0-9_-]/_}"; printf '%s' "${x:-sample}"; }

S_LABEL=(); S_SRC=(); S_FILES=()          # parallel arrays; S_FILES holds newline-separated absolute paths
declare -A label_seen=()
add_sample() {  # add_sample <label> <source-description> <file>...
  local lab="$1" src="$2" n=1; shift 2
  local base="$lab"
  while [ -n "${label_seen[$lab]:-}" ]; do n=$((n + 1)); lab="${base}_$n"; done
  label_seen[$lab]=1
  S_LABEL+=("$lab"); S_SRC+=("$src"); S_FILES+=("$(printf '%s\n' "$@")")
}

IN_ABS="$(cd "$(dirname "$CLEAN_IN")" && pwd)/$(basename "$CLEAN_IN")"
if [ -f "$IN_ABS" ]; then
  is_reads_file "$IN_ABS" || die "unsupported input file '$IN_ABS' (need .bam, .fastq, .fq, .fastq.gz or .fq.gz)"
  add_sample "$(label_of "$IN_ABS")" "$(basename "$IN_ABS")" "$IN_ABS"
else
  loose=()
  for f in "$IN_ABS"/*; do
    [ -f "$f" ] && is_reads_file "$f" && ! skipped_name "$(basename "$f")" && loose+=("$f")
  done
  if [ ${#loose[@]} -gt 0 ]; then
    if [ "${CLEAN_POOL:-0}" = 1 ]; then add_sample "$(safe "$(basename "$IN_ABS")")" "$(basename "$IN_ABS")/ (${#loose[@]} files)" "${loose[@]}"
    else for f in "${loose[@]}"; do add_sample "$(label_of "$f")" "$(basename "$f")" "$f"; done; fi
  fi
  while IFS= read -r -d '' d; do
    rel="${d#"$IN_ABS"/}"
    skip=0; IFS=/ read -r -a parts <<< "$rel"
    for p in "${parts[@]}"; do if skipped_name "$p"; then skip=1; break; fi; done
    [ "$skip" = 0 ] || continue
    files=()
    for f in "$d"/*; do [ -f "$f" ] && is_reads_file "$f" && ! skipped_name "$(basename "$f")" && files+=("$f"); done
    [ ${#files[@]} -gt 0 ] || continue
    lab="$(safe "$(basename "$d")")"
    if [ -n "${label_seen[$lab]:-}" ] && [ "$(dirname "$rel")" != . ]; then lab="$(safe "$(basename "$(dirname "$rel")")_$(basename "$d")")"; fi
    add_sample "$lab" "$rel/ (${#files[@]} file$([ ${#files[@]} -gt 1 ] && echo s))" "${files[@]}"
  done < <(find "$IN_ABS" -mindepth 1 -type d -print0 | sort -z)
fi
[ ${#S_LABEL[@]} -gt 0 ] || die "no samples found in $CLEAN_IN - expected .bam/.fastq/.fq(.gz) files, or folders (also nested) that contain them; unclassified*, *_fail and *_skip are ignored"
log "found ${#S_LABEL[@]} sample(s):"
for i in "${!S_LABEL[@]}"; do log "    ${S_LABEL[$i]}  <-  ${S_SRC[$i]}"; done


any_bam=0
for fl in "${S_FILES[@]}"; do case "$fl" in *.bam*) any_bam=1;; esac; done
if [ "$any_bam" = 1 ]; then need_tool samtools; fi

WORK="$CLEAN_DIR/work"; FASTQ_OUT="$CLEAN_DIR/fastq"; FASTA_OUT="$CLEAN_DIR/fasta"
mkdir -p "$WORK" "$FASTQ_OUT" "$FASTA_OUT"
cd "$WORK"
: > ../skipped_samples.txt
printf 'name\tsample\tsource\tclean_reads\n' > ../sample_map.tsv
declare -A used_names=()
n_ok=0

# reads / bases of a BAM or a FASTQ file
count_bam() { samtools view "$1" | awk '{n++; b+=length($10)} END{print n+0, b+0}'; }
count_fq()  { awk 'NR%4==2{n++; b+=length($0)} END{print n+0, b+0}' "$1"; }
bc_num()    { printf '%s' "$1" | sed -n 's/.*barcode0*\([0-9][0-9]*\).*/\1/p' | head -1; }
STEPS=""
step() {  # step <name> <file>      records reads/bases of the file after this step
  local r b
  case "$2" in *.bam) read -r r b < <(count_bam "$2");; *) read -r r b < <(count_fq "$2");; esac
  printf '%s\t%s\t%s\t%s\n' "$S_CUR" "$1" "$r" "$b" >> "$STEPS"
  printf '%s' "$r"
}

# demultiplex the reads of one sample again: trims barcodes + adapters; keep this sample's barcode only
trim_multiplexed() {  # trim_multiplexed <input bam|fastq> <output fastq>
  local in="$1" out="$2" raw="$WORK/$S_CUR.demux_raw" dm="$WORK/$S_CUR.demux" want d n
  want="$(bc_num "$S_CUR")"
  rm -rf "$raw" "$dm"
  # shellcheck disable=SC2086
  if ! "$DORADO_BIN" demux --kit-name "$KIT_NAME" --emit-fastq --output-dir "$raw" $DORADO_DEMUX_EXTRA "$in"; then
    warn "[$S_CUR] dorado demux could not process $(basename "$in") - using dorado trim --no-trim-primers instead"
    "$DORADO_BIN" trim --sequencing-kit "$KIT_NAME" --no-trim-primers --emit-fastq "$in" > "$out"; return 0
  fi
  flatten_demux_tree "$raw" "$dm" || { : > "$out"; return 0; }
  : > "$out.tmp"
  for d in "$dm"/*/; do
    n="$(basename "$d")"
    case "$n" in unclassified*) continue;; esac
    if [ -n "$want" ] && [ "$(bc_num "$n")" != "$want" ]; then continue; fi
    gzip -dcf "$d"* >> "$out.tmp" 2>/dev/null || true
  done
  mv "$out.tmp" "$out"
  rm -rf "$dm"
}

process_sample() {  # process_sample <label> <source-description> <file list, newline separated>
  local S="$1" desc="$2" F final nclean nsel in1 cur k kind r0 r1 src
  local files=(); mapfile -t files <<< "$3"
  S_CUR="$S"; STEPS="$WORK/$S.steps.tsv"
  F="$(fasta_name_of "$S")"
  if [ -n "${used_names[$F]:-}" ]; then F="$S"; fi          # two samples with the same barcode number
  used_names[$F]=1
  final="$FASTQ_OUT/$S.clean.fastq"

  if [ -s "$final" ] && [ "$FORCE" != 1 ]; then
    log "[$S] already cleaned - keeping"
  else
    rm -f "$final" "$STEPS"
    kind=""
    for f in "${files[@]}"; do
      case "$f" in *.bam) k=bam;; *) k=fastq;; esac
      if [ -n "$kind" ] && [ "$kind" != "$k" ]; then
        warn "[$S] mixes BAM and FASTQ files ($desc) - skipping this sample; keep them in separate folders"
        echo "$S" >> ../skipped_samples.txt; return 0
      fi
      kind="$k"
    done

    # ---- 1. remove the simplex reads that contributed to duplex reads ---------------------
    if [ "$kind" = bam ]; then
      if [ ${#files[@]} -gt 1 ]; then
        log "[$S] merging ${#files[@]} BAM files"
        samtools cat -o "$S.merged.bam" "${files[@]}"; src="$S.merged.bam"
      else src="${files[0]}"; fi
      r0=$(step input "$src")
      log "[$S] removing simplex reads that contributed to duplex reads (dx:i:-1)"
      samtools view -h -@ "$THREADS" "$src" | { grep -v 'dx:i:-1' || true; } \
        | samtools view -O BAM -@ "$THREADS" -o "$S.noparent.bam" -
      rm -f "$S.merged.bam"
      r1=$(step remove_simplex_parents "$S.noparent.bam")
      cur="$S.noparent.bam"
    else
      if [ ${#files[@]} -eq 1 ] && [[ "${files[0]}" != *.gz ]]; then src="${files[0]}"
      else [ ${#files[@]} -eq 1 ] || log "[$S] joining ${#files[@]} FASTQ files"
           gzip -dcf "${files[@]}" > "$S.input.fastq"; src="$S.input.fastq"; fi
      r0=$(step input "$src")
      if grep -q -m1 'dx:i:' "$src"; then
        log "[$S] removing simplex reads that contributed to duplex reads (dx:i:-1)"
        awk 'NR%4==1{keep = ($0 !~ /dx:i:-1/)} keep' "$src" > "$S.noparent.fastq"
        cur="$S.noparent.fastq"
      else
        warn "[$S] FASTQ headers carry no dx tag - simplex reads that contributed to duplex reads cannot be identified; use the duplex BAM to remove them"
        cur="$src"
      fi
      r1=$(step remove_simplex_parents "$cur")
    fi
    if [ "$r1" -eq 0 ]; then
      warn "[$S] no reads left after removing the simplex parents - skipping sample"
      echo "$S" >> ../skipped_samples.txt; return 0
    fi

    # ---- 2. trim barcodes/adapters (multiplexed: dorado demux again; otherwise dorado trim, no primers) ----
    if [ "$MUX" = 1 ]; then
      log "[$S] dorado demux --kit-name $KIT_NAME (trims barcodes and adapters)"
      trim_multiplexed "$cur" "$S.trimmed.fastq"
    else
      log "[$S] dorado trim --sequencing-kit $KIT_NAME --no-trim-primers"
      "$DORADO_BIN" trim --sequencing-kit "$KIT_NAME" --no-trim-primers --emit-fastq "$cur" > "$S.trimmed.fastq"
    fi
    r1=$(step trim_adapters_barcodes "$S.trimmed.fastq"); cur="$S.trimmed.fastq"
    rm -f "$S.noparent.bam" "$S.noparent.fastq" "$S.input.fastq"

    # ---- 3. porechop -------------------------------------------------------------------------
    if [ "$USE_PORECHOP" = 1 ] && [ "$r1" -gt 0 ]; then
      log "[$S] porechop"
      porechop -t "$THREADS" -i "$cur" -o "$S.porechop.fastq"; cur="$S.porechop.fastq"
      r1=$(step porechop "$cur")
    fi

    # ---- 4. NanoFilt: average Q -> length -> GC ----------------------------------------------------
    if [ "$r1" -gt 0 ]; then
      log "[$S] filtering: average Q >= $MIN_Q, length >= $MIN_LEN, GC $MIN_GC-$MAX_GC"
      NanoFilt -q "$MIN_Q" "$cur" > "$S.q.fastq";           r1=$(step min_avg_Q_$MIN_Q "$S.q.fastq")
      NanoFilt -l "$MIN_LEN" "$S.q.fastq" > "$S.ql.fastq";   r1=$(step min_length_$MIN_LEN "$S.ql.fastq")
      NanoFilt --minGC "$MIN_GC" --maxGC "$MAX_GC" "$S.ql.fastq" > "$S.qlgc.fastq"; r1=$(step GC_${MIN_GC}_${MAX_GC} "$S.qlgc.fastq")
      cur="$S.qlgc.fastq"
    fi
    if [ "$r1" -eq 0 ]; then
      warn "[$S] no reads passed the filters - skipping sample"; echo "$S" >> ../skipped_samples.txt
      rm -f "$S.q.fastq" "$S.ql.fastq" "$S.qlgc.fastq" "$S.trimmed.fastq" "$S.porechop.fastq"; return 0
    fi

    # ---- 5. rename headers -> clean FASTQ -----------------------------------------------------------
    log "[$S] renaming read headers"
    rm -f "${S}_old_new_name.txt"                       # the rename script appends; keep reruns clean
    bash "$LIB/rename_fastq_header.sh" "$cur" "$final.part" "$S"
    mv "$final.part" "$final"
    rm -f "$S.q.fastq" "$S.ql.fastq" "$S.qlgc.fastq" "$S.trimmed.fastq" "$S.porechop.fastq"
  fi

  nclean=$(( $(wc -l < "$final") / 4 ))
  if [ "$nclean" -eq 0 ]; then
    warn "[$S] clean FASTQ is empty - skipping sample"; echo "$S" >> ../skipped_samples.txt; return 0
  fi
  n_ok=$((n_ok + 1))

  # ---- FASTA: all clean reads (for any analysis that needs FASTA) -------------------------
  if [ -s "$FASTA_OUT/$F.fasta" ] && [ "$FORCE" != 1 ]; then
    log "[$S] fasta/$F.fasta already exists - keeping"
  else
    log "[$S] clean FASTQ -> fasta/$F.fasta (all reads)"
    awk 'NR%4==1{print ">" substr($0,2)} NR%4==2{print}' "$final" > "$FASTA_OUT/$F.fasta.part"
    mv "$FASTA_OUT/$F.fasta.part" "$FASTA_OUT/$F.fasta"
  fi
  printf '%s\t%s\t%s\t%s\n' "$F" "$S" "$desc" "$nclean" >> ../sample_map.tsv
}

for i in "${!S_LABEL[@]}"; do process_sample "${S_LABEL[$i]}" "${S_SRC[$i]}" "${S_FILES[$i]}"; done

[ "$n_ok" -gt 0 ] || die "no reads survived cleaning in any sample (see $CLEAN_DIR/skipped_samples.txt) - try lower --min-q / --min-len"

# ---- report ----------------------------------------------------------------------------------------
cd "$CLEAN_DIR"
: > work/all_steps.tsv
for l in "${S_LABEL[@]}"; do [ -f "work/$l.steps.tsv" ] && cat "work/$l.steps.tsv" >> work/all_steps.tsv; done
awk 'BEGIN{FS=OFS="\t"
    print "sample","step","reads","bases","pct_reads_of_input","pct_reads_of_previous_step","pct_bases_of_input","mean_read_length"}
  { if($1!=cur){cur=$1; r0=$3; b0=$4; pr=$3; pb=$4}
    pri=(r0>0)?sprintf("%.2f",100*$3/r0):"NA"; prp=(pr>0)?sprintf("%.2f",100*$3/pr):"NA"; pbi=(b0>0)?sprintf("%.2f",100*$4/b0):"NA"
    ml=($3>0)?sprintf("%.0f",$4/$3):"NA"
    print $1,$2,$3,$4,pri,prp,pbi,ml; pr=$3; pb=$4 }' work/all_steps.tsv > cleanreads_report.tsv
awk -F'\t' 'BEGIN{
    print "<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>ONT2cleanDuplex cleanreads report</title>"
    print "<style>body{font-family:sans-serif;margin:2em}table{border-collapse:collapse}td,th{border:1px solid #bbb;padding:3px 9px;text-align:right}th{background:#eee}td:first-child,td:nth-child(2),th:first-child,th:nth-child(2){text-align:left}tr.in td{border-top:2px solid #444}</style></head><body>"
    print "<h2>cleanreads report</h2><p>Reads and bases left after every step, per sample.</p><table>"}
  NR==1{ print "<tr>"; for(i=1;i<=NF;i++) print "<th>" $i "</th>"; print "</tr>"; next }
  { cls=($2=="input")?" class=\"in\"":""; print "<tr" cls ">"; for(i=1;i<=NF;i++) print "<td>" $i "</td>"; print "</tr>" }
  END{ print "</table></body></html>" }' cleanreads_report.tsv > cleanreads_report.html

n_skipped=$(wc -l < skipped_samples.txt | tr -d ' ')
log "CLEANREADS finished: $n_ok sample(s) with clean reads, $n_skipped skipped"
log "  clean FASTQ : $CLEAN_DIR/fastq/"
log "  FASTA       : $CLEAN_DIR/fasta/   (map: sample_map.tsv)"
log "  report      : $CLEAN_DIR/cleanreads_report.tsv / .html"
