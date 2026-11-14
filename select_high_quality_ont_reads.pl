#!/usr/bin/env perl
use strict;
use warnings;
use Getopt::Long qw(GetOptions);
use List::Util qw(min max);
use POSIX qw(log10);
use threads;
use Thread::Queue;

my ($input, $output, $format, $percent, $thread_count);
$format = 'fastq';
$thread_count = 1;
if (!@ARGV) {
    usage();
    exit 0;
}
GetOptions(
    'input|i=s'   => \$input,
    'output|o=s'  => \$output,
    'format|f=s'  => \$format,
    'percent|p=f' => \$percent,
    'threads|t=i' => \$thread_count,
) or do { usage(); exit 2; };

my @missing;
push @missing, '--input' unless defined $input;
push @missing, '--output' unless defined $output;
push @missing, '--percent' unless defined $percent;
if (@missing) {
    print STDERR 'Missing required option(s): ', join(', ', @missing), "\n";
    usage();
    exit 2;
}
die "--percent must be between 0 and 100\n" if $percent < 0 || $percent > 100;
die "--threads must be a positive integer\n" if $thread_count < 1;
$format = lc $format;
die "--format must be fastq or fasta\n" unless $format eq 'fastq' || $format eq 'fasta';
die "Input and output must be different files\n" if $input eq $output;

open my $in, '<:raw', $input or die "Cannot open input '$input': $!\n";

# First pass: parse FASTQ in the main thread and calculate NanoFilt-style
# mean quality in worker threads. Only offsets and summary values are retained.
my @reads;
my $work_queue = Thread::Queue->new();
$work_queue->limit($thread_count * 4);
my $result_queue = Thread::Queue->new();
my @workers = map {
    threads->create(\&quality_worker, $work_queue, $result_queue)
} 1 .. $thread_count;
my @batch;
my $batch_size = 256;
while (my $record = read_fastq_record($in)) {
    my ($offset, $header, $sequence, $quality) = @$record;
    push @batch, [$offset, scalar(@reads) + @batch, length($sequence), $quality];
    if (@batch >= $batch_size) {
        collect_quality_batch(\@batch, $work_queue, $result_queue, \@reads);
        @batch = ();
    }
}
collect_quality_batch(\@batch, $work_queue, $result_queue, \@reads) if @batch;
$work_queue->end();
$_->join() for @workers;
close $in or die "Error closing input '$input': $!\n";

my $total = scalar @reads;
my $wanted = int($total * $percent / 100 + 0.5);
$wanted = $total if $wanted > $total;

# Rank all reads by mean quality, descending. Input order breaks ties.
my @ranked = sort {
    $b->{mean_quality} <=> $a->{mean_quality} || $a->{ordinal} <=> $b->{ordinal}
} @reads;
my @selected = @ranked[0 .. $wanted - 1] if $wanted;
@selected = () unless $wanted;
@selected = sort { $a->{offset} <=> $b->{offset} } @selected;

open my $out, '>:raw', $output or die "Cannot create output '$output': $!\n";
open $in, '<:raw', $input or die "Cannot reopen input '$input': $!\n";

my ($written, @lengths, @qualities) = (0);
for my $read (@selected) {
    seek($in, $read->{offset}, 0) or die "Cannot seek to read $read->{ordinal}: $!\n";
    my $record = read_fastq_record($in)
        or die "Could not reread input record $read->{ordinal}\n";
    my ($offset, $original_header, $sequence, $quality) = @$record;
    my $new_header = sprintf('%s length=%d avgQ=%.2f',
        $original_header, $read->{length}, $read->{mean_quality});

    if ($format eq 'fastq') {
        print {$out} "\@$new_header\n$sequence\n+\n$quality\n"
            or die "Error writing output '$output': $!\n";
    } else {
        print {$out} ">$new_header\n$sequence\n"
            or die "Error writing output '$output': $!\n";
    }
    push @lengths, $read->{length};
    push @qualities, $read->{mean_quality};
    $written++;
}

close $in or die "Error closing input '$input': $!\n";
close $out or die "Error closing output '$output': $!\n";

print "Reads in input: $total\n";
print "Requested percentage: $percent%\n";
print "Reads written: $written\n";
if ($written) {
    printf "Written read length range: %d-%d bp\n", min(@lengths), max(@lengths);
    printf "Written mean quality range: %.2f-%.2f\n", min(@qualities), max(@qualities);
} else {
    print "Written read length range: N/A\n";
    print "Written mean quality range: N/A\n";
}
print "Sequence output: $output\n";

sub read_fastq_record {
    my ($fh) = @_;
    my $offset = tell($fh);
    my $header_line = <$fh>;
    return unless defined $header_line;
    $header_line =~ s/[\r\n]+\z//;
    die "Malformed FASTQ: expected header beginning with \@ at byte $offset\n"
        unless $header_line =~ /^\@(.*)$/;
    my $header = $1;

    my $sequence = '';
    my $plus_seen = 0;
    while (my $line = <$fh>) {
        $line =~ s/[\r\n]+\z//;
        if ($line =~ /^\+/) {
            $plus_seen = 1;
            last;
        }
        $sequence .= $line;
    }
    die "Malformed FASTQ: missing '+' line for '$header'\n" unless $plus_seen;

    my $quality = '';
    while (length($quality) < length($sequence)) {
        my $line = <$fh>;
        die "Malformed FASTQ: truncated quality for '$header'\n" unless defined $line;
        $line =~ s/[\r\n]+\z//;
        $quality .= $line;
    }
    die "Malformed FASTQ: quality length differs from sequence length for '$header'\n"
        unless length($quality) == length($sequence);
    return [$offset, $header, $sequence, $quality];
}

sub usage {
    print STDERR <<'USAGE';
Usage: perl select_high_quality_ont_reads.pl --input reads.fastq --output selected.fastq \
  --percent 20 [--format fastq|fasta]

Selects the highest mean-quality reads up to the requested percentage.
Mean quality calculation: decode Phred+33, average per-base error
probabilities, then convert the average back to Phred. FASTQ input may have
wrapped sequence and quality lines. Use --threads N (or -t N) to set the
number of quality-calculation workers; the default is 1.
USAGE
}

sub collect_quality_batch {
    my ($batch, $work_queue, $result_queue, $reads) = @_;
    $work_queue->enqueue($_) for @$batch;
    for (1 .. scalar @$batch) {
        my $result = $result_queue->dequeue();
        push @$reads, {
            offset => $result->[0],
            ordinal => $result->[1],
            length => $result->[2],
            mean_quality => $result->[3],
        };
    }
}

sub quality_worker {
    my ($work_queue, $result_queue) = @_;
    while (my $job = $work_queue->dequeue()) {
        my ($offset, $ordinal, $length, $quality) = @$job;
        my $error_probability_sum = 0;
        for my $character (split //, $quality) {
            my $phred = ord($character) - 33;
            $error_probability_sum += 10 ** (-$phred / 10);
        }
        my $mean_quality = $length
            ? -10 * log10($error_probability_sum / $length)
            : 0;
        $result_queue->enqueue([$offset, $ordinal, $length, $mean_quality]);
    }
}
