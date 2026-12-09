#!/usr/bin/env python3
"""Stand-ins for dorado/samtools/porechop/NanoFilt/pod5/nvidia-smi, used only to test the pipeline plumbing
(file naming, resume, counts). 'BAM' files here are plain text SAM-like records."""
import os, sys, random, math, re

tool = os.path.basename(sys.argv[0])
a = sys.argv[1:]


_COMP = str.maketrans("ACGTacgt", "TGCAtgca")
def rc(s): return s.translate(_COMP)[::-1]

def phred_mean(q):
    e = sum(10 ** (-(ord(c) - 33) / 10) for c in q) / max(len(q), 1)
    return -10 * math.log10(e)

def read_fastq(fh):
    while True:
        h = fh.readline()
        if not h: return
        s = fh.readline().rstrip("\n"); fh.readline(); q = fh.readline().rstrip("\n")
        yield h.rstrip("\n"), s, q

def sam_records(path):
    fh = sys.stdin if path in (None, "-") else open(path)
    for line in fh:
        yield line.rstrip("\n")

if "--version" in a or a[:1] == ["-version"] or a[:1] == ["version"] or (tool == "dorado" and a[:1] == ["--version"]):
    print(f"{tool} 0.0-mock"); sys.exit(0)

if tool == "nvidia-smi":
    print("GPU 0: Mock GPU (UUID: GPU-mock)"); sys.exit(0)
if tool == "dorado":
    sub = a[0]
    if sub in ("duplex", "basecaller"):
        # args: <model> <pod5 dir> [--kit-name KIT] ; pod5 "files" are text: read_id<TAB>barcode
        pdir = a[2]
        if sub == "duplex" and os.environ.get("MOCK_DUPLEX_ARGS"): open(os.environ["MOCK_DUPLEX_ARGS"], "a").write(" ".join(a) + "\n")
        crash = os.environ.get("MOCK_DUPLEX_CRASH")      # "<text in the pod5 path>"  or  "<text>:once" (only the first call crashes)
        if sub == "duplex" and crash:
            pat, _, mode = crash.partition(":")
            marker = os.environ.get("MOCK_DUPLEX_MARK", "/tmp/mock_duplex_crashed") + "." + re.sub(r"\W", "_", pat)
            if pat in pdir and not (mode == "once" and os.path.exists(marker)):
                open(marker, "w").write("x")
                if "--batchsize" in a and mode == "smallbatch": pass          # a smaller batch size 'fixes' it
                else:
                    sys.stderr.write("mock dorado: about to crash\n"); sys.stderr.flush()
                    import signal; os.kill(os.getpid(), signal.SIGSEGV)
        ids = []
        for root, _, fs in os.walk(pdir):
            for f in sorted(fs):
                if f.endswith(".pod5"):
                    ids += [l.rstrip("\n").split("\t") for l in open(os.path.join(root, f)) if l.strip()]
        print("@HD\tVN:1.6"); print("@RG\tID:mock")
        for rid, bc in ids:
            rng = random.Random(rid)
            L = rng.randint(300, 3000)
            qv = rng.randint(8, 34)
            seq = "".join(rng.choice("ACGT") for _ in range(L))
            qual = "".join(chr(33 + max(2, min(40, qv + rng.randint(-3, 3)))) for _ in range(L))
            tags = []
            if sub == "basecaller" and "--kit-name" in a: tags.append(f"BC:Z:barcode{bc}")
            if sub == "duplex": tags.append("dx:i:%d" % (-1 if bc == "05" else rng.choice([1, 1, 0, -1])))
            print("\t".join([rid, "4", "*", "0", "0", "*", "*", "0", "0", seq, qual] + tags))
        sys.exit(0)
    if sub == "demux":
        outdir = a[a.index("--output-dir") + 1]; src = a[-1]
        kit = a[a.index("--kit-name") + 1] if "--kit-name" in a else "SQK-MOCK"
        fq = "--emit-fastq" in a; ext = "fastq" if fq else "bam"
        classify_tags_only = "--no-classify" in a
        os.makedirs(outdir, exist_ok=True); outs = {}
        nested = os.environ.get("MOCK_DEMUX_NESTED") == "1"   # newer dorado: tree derived from the BAM's run info
        recs = []
        if src.endswith((".fastq", ".fq")):
            for h, sq, ql in read_fastq(open(src)): recs.append((h[1:].split()[0], sq, ql, ""))
        else:
            for line in open(src):
                if line.startswith("@"): continue
                f = line.rstrip("\n").split("\t"); recs.append((f[0], f[9], f[10], line))
        n = 0
        for rid, sq, ql, raw in recs:
            n += 1
            bc = [f for f in raw.split("\t") if f.startswith("BC:Z:")]
            if bc: b = bc[0][5:]
            elif not classify_tags_only and "-uuid-" in rid and rid.split("-")[0].isdigit(): b = "barcode" + rid.split("-")[0]
            else: b = "unclassified"
            if nested:                                        # two batch files per barcode
                d = os.path.join(outdir, "exp1", "sampleA", "20250101_1200_X1_PAA123_abcd1234", "bam_pass", b)
                os.makedirs(d, exist_ok=True)
                name = os.path.join(d, f"PAA123_pass_{b}_abcd1234_ef56_{n % 2}.{ext}")
            else:
                name = os.path.join(outdir, f"{kit}_{b}.{ext}" if b != "unclassified" else f"unclassified.{ext}")
            if name not in outs: outs[name] = open(name, "w")
            if fq: outs[name].write(f"@{rid}\n{sq}\n+\n{ql}\n")
            else: outs[name].write(raw)
        for f in outs.values(): f.close()
        sys.exit(0)
    if sub == "trim":
        if "--sequencing-kit" not in a or not a[a.index("--sequencing-kit") + 1].startswith("SQK-"):
            sys.exit("mock dorado trim: --sequencing-kit <kit> missing")
        if "--no-trim-primers" not in a: sys.exit("mock dorado trim: pipeline must pass --no-trim-primers")
        if a[-1].endswith((".fastq", ".fq")):               # FASTQ in -> FASTQ out
            sys.stdout.write(open(a[-1]).read()); sys.exit(0)
        if a[-1].endswith(".gz"):
            sys.exit("mock dorado trim: gz input not accepted (the pipeline must pass plain FASTQ)")
        for line in sam_records(a[-1]):
            if line.startswith("@"): continue
            f = line.split("\t"); print(f"@{f[0]}\n{f[9]}\n+\n{f[10]}")
        sys.exit(0)
    if sub == "summary":
        print("filename\tread_id\tsequence_length_template")
        for line in sam_records(a[-1]):
            if not line.startswith("@"): f = line.split("\t"); print(f"x\t{f[0]}\t{len(f[9])}")
        sys.exit(0)
    sys.exit(f"mock dorado: unsupported subcommand {sub}")

if tool == "samtools":
    if a[0] == "--version": print("samtools 0.0-mock"); sys.exit(0)
    if a[0] == "cat":                                   # samtools cat -o OUT in1 in2 ...
        out = a[a.index("-o") + 1]; ins = [x for x in a[1:] if x != "-o" and x != out]
        with open(out, "w") as fo:
            for f in ins:
                for line in open(f): fo.write(line)
        sys.exit(0)
    assert a[0] == "view"
    count = "-c" in a; out = None; files = []
    i = 1
    while i < len(a):
        if a[i] == "-h": i += 1; continue
        if a[i] in ("-@", "-O"): i += 2; continue
        if a[i] == "-o": out = a[i + 1]; i += 2; continue
        if a[i] == "-c": i += 1; continue
        files.append(a[i]); i += 1
    recs = [l for l in sam_records(files[0] if files else "-") if l and not l.startswith("@")]
    if count: print(len(recs)); sys.exit(0)
    data = "".join(r + "\n" for r in recs)
    (open(out, "w") if out else sys.stdout).write(data)
    sys.exit(0)

if tool == "porechop":
    src = a[a.index("-i") + 1]; dst = a[a.index("-o") + 1]
    open(dst, "w").write(open(src).read()); sys.exit(0)

if tool == "NanoFilt":
    g = lambda f, d=None: a[a.index(f) + 1] if f in a else d
    minl, minq = int(g("-l", 0)), float(g("-q", 0)); mingc, maxgc = float(g("--minGC", 0)), float(g("--maxGC", 1))
    src = [x for x in a if os.path.isfile(x)][-1]
    for h, s, q in read_fastq(open(src)):
        gc = (s.count("G") + s.count("C")) / max(len(s), 1)
        if len(s) >= minl and phred_mean(q) >= minq and mingc <= gc <= maxgc:
            print(f"{h}\n{s}\n+\n{q}")
    sys.exit(0)

if tool == "pod5":
    assert a[0] == "subset", a
    pdir = a[1]; csv = a[a.index("--csv") + 1]; outd = a[a.index("--output") + 1]
    want = {}
    for l in open(csv).read().splitlines()[1:]:
        fn, rid = l.split(","); want.setdefault(fn, set()).add(rid)
    have = {}
    for root, _, fs in os.walk(pdir):
        for f in fs:
            if f.endswith(".pod5"):
                for l in open(os.path.join(root, f)):
                    if l.strip(): rid, bc = l.rstrip("\n").split("\t"); have[rid] = bc
    os.makedirs(outd, exist_ok=True)
    for fn, ids in want.items():
        with open(os.path.join(outd, fn), "w") as fo:
            for rid in sorted(ids):
                if rid in have: fo.write(f"{rid}\t{have[rid]}\n")
    sys.exit(0)

if tool == "mocktool.py" and a[:1] == ["mkpod5"]:      # mocktool.py mkpod5 DIR  -> mock pod5 files
    d = a[1]; os.makedirs(d, exist_ok=True)
    spec = {"01": 60, "03": 40, "05": 6, "07": 25}     # barcode gap (02,04,06) + one barcode with only parent reads
    kit_less = len(a) > 2 and a[2] == "nobarcode"
    for i, (bc, n) in enumerate(spec.items()):
        with open(os.path.join(d, f"batch{i}.pod5"), "w") as fo:
            for j in range(n):
                fo.write(f"{bc}-uuid-{j:04d}\t{'00' if kit_less else bc}\n")
    sys.exit(0)

