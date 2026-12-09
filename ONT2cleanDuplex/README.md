# ONT2cleanDuplex

A standalone package for duplex basecalling of barcoded and non-barcoded ONT data and for the post-basecall cleaning and selection of the reads, starting from pod5 files.

Nanopore **pod5 → duplex reads → clean duplex reads (FASTQ + FASTA)**. It contains only the `basecalling` and `cleanreads` modules of ONTanalyzer, together with the five programs they need.

```
pod5 folder ──► basecalling ──► duplex BAM per barcode ──► cleanreads ──► clean FASTQ + FASTA per barcode + report
```

## Software needed (all of it is installed by `./install.sh`, or you point to your own copy)
| program | needed by | `install.sh` installs it from | use your own copy |
|---|---|---|---|
| **Dorado** (2.1.1) — `dorado` | basecalling, cleanreads | ONT download site → `tools/dorado-…/` | `--dorado-path FILE` · `DORADO_BIN` |
| **pod5** — `pod5` | basecalling (barcoded kits only) | pip → conda env (or a private venv) | `--pod5-path FILE` · `POD5_BIN` |
| **samtools** ≥ 1.17 | basecalling, cleanreads (BAM input) | conda; else built from source (`tools/samtools-…/`) | `--samtools-path FILE` · `SAMTOOLS_BIN` |
| **Porechop** 0.2.4 — `porechop` | cleanreads | GitHub source, built → `tools/Porechop-…/` | `--porechop-path FILE` · `PORECHOP_BIN` |
| **NanoFilt** | cleanreads | conda; else pip | `--nanofilt-path FILE` · `NANOFILT_BIN` |
| **NVIDIA GPU + driver** | basecalling | not installable by a user | — |

Nothing else is needed: no BLAST, MEGAN, Flye, MAFFT, … (those belong to the full ONTanalyzer pipelines).

For every program the rule is the same: a path you give (`--<tool>-path`, or `<TOOL>_BIN=` in the config) is used and nothing is installed for it; otherwise `install.sh` installs it and writes the path it used into `config/ONT2cleanDuplex.conf`. A path in the config always beats the same program found in `PATH`. `ONT2cleanDuplex check` lists what is found and where.

## Install
```bash
git clone https://github.com/bagdevi/ONT_sequence_analyses.git
cd ONT_sequence_analyses/ONT2cleanDuplex
./install.sh --install-miniforge --link-bin ~/.local/bin
```
Linux x86_64, no root. `install.sh`:
1. uses the executable you name for any program (`--dorado-path`, `--samtools-path`, …) and installs nothing for it;
2. creates one conda environment in `tools/env` (python, pip, and samtools / NanoFilt if you did not name them) and installs **pod5** into it with pip;
3. downloads **Dorado** from Oxford Nanopore and builds **Porechop 0.2.4** from GitHub (needs `g++`);
4. writes the path of every program into `config/ONT2cleanDuplex.conf` and runs `ONT2cleanDuplex check`.

If conda is missing or fails, samtools is built from source (needs `make` + `gcc`, `zlib` headers) and NanoFilt / pod5 come from pip. Download failures do not stop the installer: it lists them at the end, and the config is written even if you interrupt it. Examples:
```bash
./install.sh --install-miniforge                                       # install everything
./install.sh --dorado-path /opt/dorado/bin/dorado --samtools-path /usr/bin/samtools   # use these two
./install.sh --skip-env --dorado-path /opt/dorado/bin/dorado           # no conda: PATH tools are used, the rest is built into tools/
```
The conda step uses the fast libmamba solver (mamba/micromamba, conda ≥ 23.10, or conda-libmamba-solver). With an older conda that only has the classic solver, `--install-miniforge` makes the installer use a private Miniforge in `tools/` instead, because the classic solver can sit on "Solving environment" for hours. Options: `--prefix`, `--env-name NAME`, `--skip-env`, `--skip-tool NAME` (dorado pod5 samtools nanofilt porechop), `--<tool>-path`, `--dorado-version`, `--porechop-version`, `--porechop-tarball FILE` (offline), `--samtools-version`, `--link-bin DIR`, `--dry-run`.

Dorado is distributed by Oxford Nanopore under its own licence and is downloaded from ONT's site; it is not part of this repository.

## Run
```bash
ONT2cleanDuplex check --kit SQK-NBD114-24
ONT2cleanDuplex basecalling-cleanreads -i /data/run1/pod5 -o /data/results/run1 --kit SQK-NBD114-24
```
| command | what it does |
|---|---|
| `basecalling-cleanreads` (alias `all`) | both modules: pod5 folder → duplex BAMs → clean reads |
| `basecalling` | pod5 folder → `01_basecalling/duplex/*.duplex.bam` + `counts/duplex_counts.tsv` |
| `cleanreads` | duplex BAM/FASTQ → `02_cleanreads/` (use it alone on BAMs you already have) |
| `check [module]` | verify the tools, the GPU and the kit |
| `workflows`, `version` | |

Options: `-i INPUT`, `-o OUTDIR`, `-n NAME`, `-c CONFIG`, `-t THREADS`, `--kit NAME`, `--multiplexed yes|no`, `--min-q N`, `--min-len N`, `--model sup|hac|fast|PATH`, `--keep-intermediate`, `--include-unclassified`, `--set KEY=VALUE`, `--force`, `--dry-run`. `ONT2cleanDuplex --help` lists them all.

### What the modules do
| module | steps |
|---|---|
| `basecalling` | **Multiplexing kit:** `dorado basecaller --kit-name` → `dorado demux --no-classify` → per barcode: read IDs → `pod5 subset` → `dorado duplex`. **Other kits:** `dorado duplex` on the whole run. Then a table of how many duplex reads were made. Simplex calls, demux BAMs and pod5 subsets are deleted at the end (`--keep-intermediate` keeps them). |
| `cleanreads` | remove simplex reads that contributed to duplex reads (`dx:i:-1`) → trim adapters/barcodes (multiplexed: `dorado demux --kit-name` again per barcode; otherwise `dorado trim --sequencing-kit --no-trim-primers`; primers are never trimmed) → Porechop → NanoFilt: average Q ≥ 20 → length ≥ 1000 → GC 0.01–0.99 → rename reads (`<sample>-001`, `-002`, …) → FASTQ + FASTA + a report of reads/bases left after each step |

### Kits: multiplexed or not
`--kit NAME` (or `KIT_NAME` in the config) is required. The common kits are known: barcoded (`NBD`, `RBK`, `RAB`, `16S`, `PCB`, `MAB`, `PBK`, `PBC`, `LWB`, `RLB`, `RPB`, `BCS` in the name) and non-barcoded (`LSK`, `RAD`, `ULK`, `DCS`, `PCS`, `RNA`, `APK`, `LRK`, `CS9`). For any other kit the program **asks whether it is barcoded**; in a non-interactive run pass `--multiplexed yes|no`. `--multiplexed` also overrides the lookup for known kits.

### Input shapes for `cleanreads`
| input | what is cleaned |
|---|---|
| one `.bam` / `.fastq` / `.fq` (`.gz` ok) | that file, one sample |
| folder with read files | one sample per file (`--set CLEAN_POOL=1`: all files = one sample) |
| folder with sub-folders (any depth) | one sample per sub-folder, files joined |

`unclassified*`, `*_fail`, `*_skip` and hidden names are skipped. Directly after `basecalling`, each barcode is cleaned on its own (unclassified is never part of it). A label containing `barcodeNN` gives the FASTA name `BCNN`.

### Output layout
```
OUTDIR/
  01_basecalling/  duplex/<barcodeNN|NAME>.duplex.bam   counts/duplex_counts.tsv   logs/dorado_duplex_<barcode>.log
  02_cleanreads/   fastq/*.clean.fastq   fasta/BCnn.fasta   cleanreads_report.tsv/.html   sample_map.tsv   skipped_samples.txt
  logs/
```
`duplex_counts.tsv`: per sample total reads, duplex reads (`dx:1`), simplex reads that were parents of a duplex read (`dx:-1`), simplex without duplex (`dx:0`), reads without tag, and percentages. `cleanreads_report.tsv`: per sample and step — reads, bases, % of input, % of previous step, mean length.

### Settings (`config/ONT2cleanDuplex.conf`, see `config/ONT2cleanDuplex.conf.example`)
`DORADO_MODEL=sup`, `MIN_Q=20`, `MIN_LEN=1000`, `MIN_GC=0.01`, `MAX_GC=0.99`, `USE_PORECHOP=1`, `INCLUDE_UNCLASSIFIED=0`, `KEEP_INTERMEDIATE=0`, `DORADO_EXTRA`, `DORADO_DUPLEX_EXTRA`, `DORADO_DEMUX_EXTRA`, `DORADO_DUPLEX_RETRY_EXTRA`, `THREADS`. Precedence: built-in default < config file < command line (`--set KEY=VALUE`).

### Resume
Finished work is skipped on rerun (duplex BAMs, cleaned samples); the workflow skips completed modules (`.done_<module>`). `--force` redoes everything; `--dry-run` shows the plan.

### If dorado duplex crashes (segmentation fault)
`basecalling` writes dorado's own messages for every barcode to `01_basecalling/logs/dorado_duplex_<barcode>.log` and reports the exit code (139 = segmentation fault, 137 = killed, often out of memory). A crash is retried once with `DORADO_DUPLEX_RETRY_EXTRA` (default `--batchsize 64`; set it empty for no retry). A barcode that still fails does not stop the others: they are finished, the failed barcode is named, its pod5 subset and the demux BAMs are kept, and the run ends with an error. Rerun the same command after fixing the cause: finished barcodes are skipped. `DORADO_DUPLEX_EXTRA` (e.g. `--device cuda:0`) adds options to `dorado duplex` only.

## Tests
```bash
bash tests/run_tests.sh
```
Runs the whole workflow with small stand-in programs (`tests/mock_bin`) — no GPU, no data, no network. It checks file naming, counts, resume, crash handling and the tool-path logic, **not** the real tools; run `ONT2cleanDuplex check` and a small real dataset for that.

## Notes
* Read length / quality filtering uses NanoFilt, not Porechop — Porechop has no Q or length filter and is kept for adapter clean-up (`USE_PORECHOP=0` skips it).
* The clean FASTA/FASTQ files are the starting point for further analyses (BLAST/MEGAN, Flye, phylogeny). Those steps are in the full ONTanalyzer package.
