# ONTanalyzer

Nanopore **pod5 → duplex reads → clean reads → BLAST → MEGAN, or → Flye assembly, or → BLAST best hits → alignment + tree** in six modules. Each module runs on its own; five ready-made workflows chain them.

## Software needed (all of it is installed by `./install.sh`, or you point to your own copy)
| program | needed by | `install.sh` installs it from | use your own copy |
|---|---|---|---|
| **Dorado** (2.1.1) — `dorado` | basecalling, cleanreads | ONT download site → `tools/dorado-…/` | `--dorado-path FILE` · `DORADO_BIN` |
| **pod5** — `pod5` | basecalling (barcoded kits) | pip → conda env | `--pod5-path FILE` · `POD5_BIN` |
| **samtools** ≥ 1.17 | basecalling, cleanreads | conda; else built from source (`tools/samtools-…/`) | `--samtools-path FILE` · `SAMTOOLS_BIN` |
| **Porechop** 0.2.4 — `porechop` | cleanreads | GitHub source, built → `tools/Porechop-…/` | `--porechop-path FILE` · `PORECHOP_BIN` |
| **NanoFilt** | cleanreads | conda; else pip | `--nanofilt-path FILE` · `NANOFILT_BIN` |
| **BLAST+** ≥ 2.14 — `blastn`, `blastdbcmd`, `update_blastdb.pl` | blastNxml, blastNphy, MEGANise | conda; else NCBI binaries (`tools/ncbi-blast-…/`) | `--blast-path FILE-or-DIR` · `BLASTN_BIN`, `BLASTDBCMD_BIN`, `UPDATE_BLASTDB_BIN` |
| **MEGAN Community Edition** (6.25.10) — `blast2rma`, `rma2info` | MEGANise | MEGAN download site → `tools/megan/` | `--megan-dir DIR` · `MEGAN_DIR` |
| **Flye** ≥ 2.9 | flye | conda; else GitHub source, built (`tools/Flye-…/`) | `--flye-path FILE` · `FLYE_BIN` |
| **MAFFT** — `mafft` | blastNphy | conda; else source build (`tools/mafft-…/`) | `--mafft-path FILE` · `MAFFT_BIN` |
| **FastME** — `fastme` | blastNphy | conda; else source build (best effort) | `--fastme-path FILE` · `FASTME_BIN` |
| **CD-HIT** — `cd-hit-est` | blastNphy | conda; else GitHub source, built (`tools/cd-hit-…/`) | `--cdhit-path FILE` · `CDHIT_BIN` |
| **Python** ≥ 3.8 + **matplotlib** | blastNphy (tree picture), helper scripts | conda env (`tools/env`) | any `python3` with matplotlib in PATH |
| **perl** with threads | cleanreads (read selection) | not installed — comes with Linux | — |
| **BLAST database** (e.g. NCBI NT) | blastNxml, blastNphy, MEGANise | only with `--with-nt DIR` (> 300 GB) | `--blast-db` · `BLAST_DB` |
| **NVIDIA GPU + driver** | basecalling | not installable by a user | — |

For every program the rule is the same: a path you give (`--<tool>-path`, or `<TOOL>_BIN=` in the config) is used and nothing is installed for it; otherwise `install.sh` installs it and writes the path it used into `config/ONTanalyzer.conf`. A path in the config always beats the same program found in `PATH`. `ONTanalyzer check` lists what is found and where.
## Modules

| module | input → output | what it does |
|---|---|---|
| `basecalling` | pod5 folder → `01_basecalling/duplex/*.duplex.bam`, `counts/duplex_counts.tsv` | **Multiplexing kit:** `dorado basecaller --kit-name` → `dorado demux --no-classify` → per barcode: read IDs → `pod5 subset` → `dorado duplex`. **Other kits:** `dorado duplex` on the whole run. Then a table of how many duplex reads were made. Simplex calls, demux BAMs and pod5 subsets are deleted at the end (`--keep-intermediate` keeps them). |
| `cleanreads` | duplex BAM/FASTQ (file, folder or nested folders) → `02_cleanreads/` | remove simplex reads that contributed to duplex reads (`dx:i:-1`) → trim adapters/barcodes (multiplexed: `dorado demux --kit-name` again per barcode; otherwise `dorado trim --sequencing-kit --no-trim-primers`; primers are never trimmed) → porechop → min. average Q → min. length → GC → rename reads → FASTQ + FASTA + a report of reads/bases left after each step |
| `blastNxml` | FASTA (or FASTQ, converted first) → `03_blastNxml/*.xml` | `blastn -outfmt 5` against your local database; `--blast-threads` (default 4), `--blast-db`. **All reads by default**; choose one subset with `--best-q-percent` (FASTQ only), `--longest-percent` or `--random-percent` |
| `MEGANise` | one or many BLAST XML → `04_MEGANise/*.rma6` | `blast2rma` import for MEGAN, with a read-count cross-check of every file |
| `blastNphy` | FASTA/FASTQ (file or folder) → `06_blastNphy/<sample>/` | for every read the **best hit** (highest bitscore) from NT or any database → the hit region is cut out (the whole query projected onto the subject, **+5 % of the query length on each side**, clipped to the subject) and **reverse-complemented if the hit is on the minus strand** → `intermediate_dataset.fasta` = all reads + all extracted hit sequences → identical and contained sequences removed (`cd-hit-est -c 1.0`, both strands) → **MAFFT** alignment `aligned.fasta` → **MSA cleaning**: columns outside the start/end of the first query sequence are cropped and sequences with more than 80 % gaps are removed (`aligned_clean.fasta`) → **FastME** tree `tree.nwk` from the cleaned MSA (TN93, 1000 bootstrap replicates shown as percent) + picture `tree.png` / `tree.svg`. Same read-subset options as `blastNxml`; all reads by default. |
| `flye` | FASTA/FASTQ → `flye_out/<sample>/assembly.fasta` | Flye assembly followed by **3 polishing iterations** (`-i 3`). `--meta` switches metagenome mode on (default off). Threads: `--flye-threads`, else your `-t`, else **12**. Read type `--nano-hq` (duplex/Q20+ reads; `--flye-reads nano-raw` for older data). Writes `flye_summary.tsv` (contigs, total length, N50, circular contigs per sample). |

## Workflows

| workflow | starts from |
|---|---|
| `basecalling-cleanreads` | pod5 folder — stops after the clean reads |
| `basecalling-cleanreads-blastNxml-MEGANise` | pod5 folder |
| `cleanreads-blastNxml-MEGANise` | duplex BAM/FASTQ |
| `blastNxml-MEGANise` | FASTA/FASTQ |
| `basecalling-cleanreads-flye` | pod5 folder — one assembly per barcode |
| `basecalling-cleanreads-BlastNply` | pod5 folder — one MSA and one Tree per barcode |

