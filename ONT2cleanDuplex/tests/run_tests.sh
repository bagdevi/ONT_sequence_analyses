#!/usr/bin/env bash
# Plumbing test for ONT2cleanDuplex WITHOUT a GPU, real data or the real tools.
# Uses tiny stand-in programs (tests/mock_bin) that imitate dorado, pod5, samtools, porechop and NanoFilt,
# then checks file naming, resume behaviour, the workflow, crash handling and the tool-path logic.
# It does NOT test the real tools - run `ONT2cleanDuplex check` and a small real dataset for that.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
B="$HERE/../bin/ONT2cleanDuplex"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
python3 "$HERE/mock_bin/mocktool.py" mkpod5 "$T/pod5"                  # barcoded run: barcodes 01 03 05 07
python3 "$HERE/mock_bin/mocktool.py" mkpod5 "$T/pod5_plain" nobarcode  # same reads, no barcodes
cat > "$T/test.conf" <<CONF
ENV_BIN=$HERE/mock_bin
THREADS=2
CONF
fail=0; ok() { echo "  ok    $*"; }; bad() { echo "  FAIL  $*"; fail=1; }
t() { local d="$1"; shift; if "$@" >"$T/last.log" 2>&1; then ok "$d"; else bad "$d"; sed 's/^/        /' "$T/last.log" | tail -15; fi; }
has() { [ -s "$1" ] && ok "exists: ${1#"$T"/}" || bad "missing: ${1#"$T"/}"; }
C="-c $T/test.conf"; K="--kit SQK-NBD114-24"

t "check passes (everything)"        "$B" check $K $C
t "check one module"                 "$B" check cleanreads $K $C
t "check without a kit only warns"   "$B" check $C
[ "$("$B" workflows | wc -l)" = 1 ] && [ "$("$B" workflows)" = basecalling-cleanreads ] && ok "one workflow listed" || bad "workflows list"
[ "$("$B" version)" = "ONT2cleanDuplex $(cat "$HERE/../VERSION")" ] && ok "version" || bad "version"

echo "-- workflow basecalling-cleanreads, multiplexing kit"
t "dry run"                          "$B" basecalling-cleanreads -i "$T/pod5" -o "$T/dry" $K $C --dry-run
t "full run"                         "$B" basecalling-cleanreads -i "$T/pod5" -o "$T/w1" -n demo $K $C
O="$T/w1"
for b in 01 03 05 07; do has "$O/01_basecalling/duplex/barcode$b.duplex.bam"; done
[ ! -e "$O/01_basecalling/duplex/unclassified.duplex.bam" ] && ok "unclassified left out of duplex" || bad "unclassified duplex"
has "$O/01_basecalling/counts/duplex_counts.tsv"
awk -F'\t' 'NR>1 && $2==$3+$4+$5+$6 {n++} END{exit !(n==4)}' "$O/01_basecalling/counts/duplex_counts.tsv" && ok "counts add up (4 barcodes)" || bad "counts do not add up"
grep -q "^barcode05	6	0	6	0" "$O/01_basecalling/counts/duplex_counts.tsv" && ok "barcode05: only simplex parents counted" || bad "barcode05 counts"
[ ! -d "$O/01_basecalling/intermediate" ] && ok "simplex/demux/pod5-subset intermediates removed" || bad "intermediates kept"
for f in fastq/barcode01.clean.fastq fastq/barcode03.clean.fastq fastq/barcode07.clean.fastq fasta/BC01.fasta fasta/BC03.fasta fasta/BC07.fasta \
         cleanreads_report.tsv cleanreads_report.html sample_map.tsv; do has "$O/02_cleanreads/$f"; done
[ ! -e "$O/02_cleanreads/fasta/BC05.fasta" ] && grep -q barcode05 "$O/02_cleanreads/skipped_samples.txt" && ok "barcode05 (only parents) skipped and listed" || bad "barcode05 handling"
grep -q "dorado demux --kit-name SQK-NBD114-24" "$O/logs/cleanreads.log" && ok "multiplexed: dorado demux run again per barcode" || bad "no re-demux"
for st in input remove_simplex_parents trim_adapters_barcodes porechop min_avg_Q_20 min_length_1000 GC_0.01_0.99; do
  grep -q "^barcode01	$st	" "$O/02_cleanreads/cleanreads_report.tsv" && ok "  report step: $st" || bad "  report lacks step $st"
done
awk -F'\t' '$1=="barcode01"{r[$2]=$3} END{exit !(r["input"]>=r["remove_simplex_parents"] && r["remove_simplex_parents"]>=r["min_avg_Q_20"] && r["min_avg_Q_20"]>=r["min_length_1000"])}' "$O/02_cleanreads/cleanreads_report.tsv" && ok "  read numbers shrink step by step" || bad "  report numbers"
[ ! -d "$O/03_blastNxml" ] && ok "workflow stops after cleanreads" || bad "ran too much"
t "rerun skips finished modules"     "$B" basecalling-cleanreads -i "$T/pod5" -o "$O" -n demo $K $C
grep -q "cleanreads already completed" "$T/last.log" && ok "  (both skipped)" || bad "rerun did not skip"
rm -f "$O"/.done_*
t "rerun inside modules resumes"     "$B" basecalling-cleanreads -i "$T/pod5" -o "$O" -n demo $K $C
grep -q "already present in .* skipping basecalling" "$T/last.log" && ok "  (basecalling not repeated)" || bad "basecalling repeated"
t "'all' is an alias of the workflow" "$B" all -i "$T/pod5" -o "$O" -n demo $K $C
t "--min-q / --min-len reach NanoFilt" "$B" cleanreads -i "$O/01_basecalling/duplex" -o "$T/mq" $K --min-q 10 --min-len 500 $C
grep -q "min_avg_Q_10" "$T/mq/02_cleanreads/cleanreads_report.tsv" && grep -q "min_length_500" "$T/mq/02_cleanreads/cleanreads_report.tsv" && ok "  report shows Q 10 and length 500" || bad "min-q/min-len not applied"
t "--set USE_PORECHOP=0"             "$B" cleanreads -i "$O/01_basecalling/duplex" -o "$T/np" $K --set USE_PORECHOP=0 $C
grep -q "	porechop	" "$T/np/02_cleanreads/cleanreads_report.tsv" && bad "porechop step present although switched off" || ok "  no porechop step"

echo "-- workflow 1 with a NON-multiplexing kit (duplex on the whole run)"
t "run"                              "$B" basecalling-cleanreads -i "$T/pod5_plain" -o "$T/w1b" -n plain --kit SQK-LSK114 $C
P="$T/w1b"
has "$P/01_basecalling/duplex/plain.duplex.bam"; has "$P/01_basecalling/counts/duplex_counts.tsv"
[ "$(ls "$P/01_basecalling/duplex" | wc -l)" = 1 ] && ok "one duplex BAM for the whole run" || bad "expected one duplex BAM"
grep -q "dorado trim --sequencing-kit SQK-LSK114 --no-trim-primers" "$P/logs/cleanreads.log" && ok "dorado trim --no-trim-primers used" || bad "no dorado trim"
! grep -q "dorado demux" "$P/logs/cleanreads.log" && ok "no demux for a non-multiplexing kit" || bad "demux ran"
has "$P/02_cleanreads/fasta/plain.fasta"


echo "-- cleanreads on its own: every kind of input"
t "duplex BAM folder (-i = folder)"  "$B" cleanreads -i "$O/01_basecalling/duplex" -o "$T/c1x" $K $C
has "$T/c1x/02_cleanreads/fasta/BC03.fasta"
t "ONE BAM file"                     "$B" cleanreads -i "$O/01_basecalling/duplex/barcode01.duplex.bam" -o "$T/c1y" $K $C
has "$T/c1y/02_cleanreads/fasta/BC01.fasta"
R="$T/tree"; mkdir -p "$R/runA/barcode01" "$R/runA/barcode03" "$R/runA/unclassified" "$R/runA/bam_fail/barcode01"
cp "$O/01_basecalling/duplex/barcode01.duplex.bam" "$R/runA/barcode01/"; cp "$O/01_basecalling/duplex/barcode03.duplex.bam" "$R/runA/barcode03/"
cp "$O/01_basecalling/duplex/barcode01.duplex.bam" "$R/runA/unclassified/"; cp "$O/01_basecalling/duplex/barcode01.duplex.bam" "$R/runA/bam_fail/barcode01/"
t "nested folders of BAMs"           "$B" cleanreads -i "$R" -o "$T/c1z" $K $C
[ "$(ls "$T/c1z/02_cleanreads/fasta" | wc -l)" = 2 ] && ok "  one sample per barcode folder; unclassified and *_fail left out" || bad "nested samples: $(ls "$T/c1z/02_cleanreads/fasta")"
mkdir -p "$T/fq"; cp "$P/02_cleanreads/fastq/plain.clean.fastq" "$T/fq/sampleX.fastq"; gzip -c "$P/02_cleanreads/fastq/plain.clean.fastq" > "$T/fq/sampleY.fastq.gz"
t "FASTQ files (plain + .gz), non-multiplexing kit" "$B" cleanreads -i "$T/fq" -o "$T/c1q" --kit SQK-LSK114 $C
has "$T/c1q/02_cleanreads/fasta/sampleX.fasta"; has "$T/c1q/02_cleanreads/fasta/sampleY.fasta"
grep -q "dorado trim --sequencing-kit SQK-LSK114" "$T/c1q/logs/cleanreads.log" && ok "  dorado trim applied to FASTQ" || bad "FASTQ not trimmed"

echo "-- modules on their own"
S="$T/solo"
t "basecalling"                      "$B" basecalling -i "$T/pod5" -o "$S" -n solo $K $C
[ -s "$S/01_basecalling/duplex/barcode01.duplex.bam" ] && [ ! -d "$S/02_cleanreads" ] && ok "  only basecalling output created" || bad "basecalling alone"
t "cleanreads (input found in outdir)" "$B" cleanreads -o "$S" -n solo $K $C
has "$S/02_cleanreads/fasta/BC01.fasta"

echo "-- kit handling and errors"
if "$B" basecalling -i "$T/pod5" -o "$T/e1" $C </dev/null >"$T/last.log" 2>&1; then bad "no kit should fail"; else grep -q "no sequencing kit" "$T/last.log" && ok "missing kit -> clear message" || bad "kit message"; fi
if "$B" basecalling -i "$T/pod5" -o "$T/e2" --kit SQK-XYZ999 $C </dev/null >"$T/last.log" 2>&1; then bad "unknown kit should fail non-interactively"; else grep -q "unknown kit.*--multiplexed" "$T/last.log" && ok "unknown kit -> asks for --multiplexed yes|no" || bad "unknown kit message"; fi
t "unknown kit + --multiplexed yes"  "$B" basecalling -i "$T/pod5" -o "$T/e3" --kit SQK-XYZ999 --multiplexed yes $C
has "$T/e3/01_basecalling/duplex/barcode01.duplex.bam"
t "--keep-intermediate keeps simplex/demux/pod5 subsets" "$B" basecalling -i "$T/pod5" -o "$T/e4" --kit SQK-NBD114-24 --keep-intermediate $C
[ -s "$T/e4/01_basecalling/intermediate/simplex/calls.bam" ] && ok "  intermediates kept" || bad "keep-intermediate"
t "--include-unclassified"           "$B" basecalling -i "$T/pod5" -o "$T/e5" --kit SQK-NBD114-24 --include-unclassified $C
echo "-- dorado duplex crashes (e.g. segmentation fault)"
export MOCK_DUPLEX_ARGS="$T/duplex_args.txt" MOCK_DUPLEX_MARK="$T/mockmark"; : > "$MOCK_DUPLEX_ARGS"
MOCK_DUPLEX_CRASH="barcode03:smallbatch" "$B" basecalling -i "$T/pod5" -o "$T/c1" $K $C >"$T/last.log" 2>&1 && ok "a crash that a smaller batch size cures: run completes" || { bad "retry run"; tail -8 "$T/last.log"; }
has "$T/c1/01_basecalling/duplex/barcode03.duplex.bam"
grep -q "\[barcode03\] dorado duplex crashed (exit 139) - trying once more with: --batchsize 64" "$T/last.log" && ok "  crash reported (exit 139) and retried with --batchsize 64" || bad "retry message: $(grep -i crash "$T/last.log")"
grep -q -- "--batchsize 64" "$MOCK_DUPLEX_ARGS" && [ "$(grep -c -- "--batchsize" "$MOCK_DUPLEX_ARGS")" = 1 ] && ok "  only the retry carries --batchsize" || bad "duplex args: $(cat "$MOCK_DUPLEX_ARGS")"
has "$T/c1/01_basecalling/logs/dorado_duplex_barcode03.log"
ls "$T"/c1/01_basecalling/duplex/*.part >/dev/null 2>&1 && bad ".part file left behind" || ok "  no half-written .part files"
rm -f "$T"/mockmark.*
if MOCK_DUPLEX_CRASH="barcode03" "$B" basecalling -i "$T/pod5" -o "$T/c2" $K $C >"$T/last.log" 2>&1; then bad "a barcode that always crashes should end with an error"; else ok "a barcode that always crashes -> non-zero exit"; fi
grep -q "dorado duplex did not work for: barcode03" "$T/last.log" && ok "  the failed barcode is named" || bad "failed barcode not named: $(tail -5 "$T/last.log")"
has "$T/c2/01_basecalling/duplex/barcode01.duplex.bam"; has "$T/c2/01_basecalling/duplex/barcode07.duplex.bam"
[ ! -e "$T/c2/01_basecalling/duplex/barcode03.duplex.bam" ] && ok "  the other barcodes finished, the failed one has no BAM" || bad "failed barcode has a BAM"
grep -q "about to crash" "$T/c2/01_basecalling/logs/dorado_duplex_barcode03.log" && ok "  dorado's messages are in logs/dorado_duplex_barcode03.log" || bad "dorado log"
[ -d "$T/c2/01_basecalling/intermediate/pod5_by_barcode/barcode03" ] && ok "  pod5 subset of the failed barcode kept for debugging" || bad "pod5 subset removed"
rm -f "$T"/mockmark.*
"$B" basecalling -i "$T/pod5" -o "$T/c2" $K $C >"$T/last.log" 2>&1 && has "$T/c2/01_basecalling/duplex/barcode03.duplex.bam" && ok "  rerun of the same command finishes only the failed barcode" || { bad "rerun after crash"; tail -6 "$T/last.log"; }
grep -q "barcode01\] duplex BAM already exists - keeping" "$T/last.log" && [ ! -d "$T/c2/01_basecalling/intermediate" ] && ok "  finished barcodes kept; intermediates removed after success" || bad "rerun details"
rm -f "$T"/mockmark.*
if MOCK_DUPLEX_CRASH="plain" "$B" basecalling -i "$T/pod5_plain" -o "$T/c3" --kit SQK-LSK114 $C >"$T/last.log" 2>&1; then bad "non-multiplexed crash should fail"; else grep -q "dorado duplex failed for the whole run" "$T/last.log" && ok "non-multiplexed run: crash -> clear error with the log name" || bad "non-multiplexed crash message"; fi
rm -f "$T"/mockmark.*
MOCK_DUPLEX_CRASH="barcode03:once" "$B" basecalling -i "$T/pod5" -o "$T/c4" $K --set DORADO_DUPLEX_RETRY_EXTRA= $C >"$T/last.log" 2>&1 && bad "retry switched off: crash should fail" || ok "DORADO_DUPLEX_RETRY_EXTRA empty -> no retry"
unset MOCK_DUPLEX_ARGS MOCK_DUPLEX_MARK; rm -f "$T"/mockmark.*


echo "-- explicit tool paths (SAMTOOLS_BIN, ... in the config) and missing-tool messages"
mkdir -p "$T/own" "$T/emptyenv"
printf '#!/usr/bin/env bash\necho "own-samtools 9.9"\n' > "$T/own/samtools"; chmod +x "$T/own/samtools"
printf '%s\n' "ENV_BIN=$HERE/mock_bin" "THREADS=2" "SAMTOOLS_BIN=$T/own/samtools" > "$T/own.conf"
"$B" check basecalling $K -c "$T/own.conf" >"$T/last.log" 2>&1 || true
grep -q "own-samtools 9.9" "$T/last.log" && grep -q "$T/own/samtools" "$T/last.log" && ok "SAMTOOLS_BIN beats the samtools of ENV_BIN" || { bad "SAMTOOLS_BIN not used"; head -20 "$T/last.log"; }
grep -q "$HERE/mock_bin/dorado" "$T/last.log" && ok "  the other tools still come from ENV_BIN" || bad "other tools not from ENV_BIN"
printf '%s\n' "ENV_BIN=$HERE/mock_bin" "NANOFILT_BIN=$T/own/does_not_exist" > "$T/own2.conf"
"$B" check cleanreads $K -c "$T/own2.conf" >"$T/last.log" 2>&1 || true
grep -q "NANOFILT_BIN=.*not an executable file" "$T/last.log" && ok "a NANOFILT_BIN that is not executable gives a warning" || bad "no warning for a bad NANOFILT_BIN"
grep -q "$HERE/mock_bin/NanoFilt" "$T/last.log" && ok "  and the tool is looked up in PATH instead" || bad "no fallback to PATH"
printf '%s\n' "ENV_BIN=$T/emptyenv" > "$T/own3.conf"
if ! PATH="/usr/bin:/bin" command -v NanoFilt >/dev/null 2>&1; then
  if PATH="/usr/bin:/bin" "$B" check cleanreads $K -c "$T/own3.conf" >"$T/last.log" 2>&1; then bad "check should fail without NanoFilt"; else ok "check fails when a tool is missing"; fi
  grep -q "NANOFILT_BIN=/path/to/NanoFilt" "$T/last.log" && grep -q "install.sh" "$T/last.log" && ok "  the message says how to fix it (install.sh or NANOFILT_BIN)" || bad "missing-tool hint: $(grep -i nanofilt "$T/last.log")"
fi

if "$B" cleanreads -o "$T/empty" $K $C >"$T/last.log" 2>&1; then bad "cleanreads with no input should fail"; else grep -q "needs duplex BAM" "$T/last.log" && ok "cleanreads without input -> clear message" || bad "cleanreads message"; fi
if "$B" basecalling -i "$T/nonexistent" -o "$T/e6" $K $C >"$T/last.log" 2>&1; then bad "missing pod5 should fail"; else ok "missing input rejected"; fi
if "$B" nonsense >"$T/last.log" 2>&1; then bad "unknown command should fail"; else ok "unknown command rejected"; fi
for gone in blastNxml MEGANise flye blastNphy; do
  if "$B" $gone -o "$T/x" >"$T/last.log" 2>&1; then bad "$gone should not exist here"; else :; fi
done; ok "modules of the big ONT2cleanDuplex are not part of this package"

echo; [ "$fail" = 0 ] && echo "ALL TESTS PASSED" || { echo "SOME TESTS FAILED"; exit 1; }
