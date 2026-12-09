#!/bin/bash

INPUT=$1
OUTPUT=$2
PREFIX=${3:-}  # Empty if not provided

if [ -z "$PREFIX" ]; then
PREFIX="ONTreads"
awk -v prefix="$PREFIX" '
    BEGIN {count=1}
    {
            if (NR % 4 == 1) {
                            old_name = $0;
                            new_name = "@" prefix "-" sprintf("%03d",count);
                            print new_name;
                            print old_name "\t" new_name >> (prefix "_old_new_name.txt");
                            count++;
                            } else {
                            print $0;
                                   }
                             }' "$INPUT" > "$OUTPUT"
else
    awk -v prefix="$PREFIX" '
    BEGIN {count="001"}
    {
            if (NR % 4 == 1) {
                            old_name = $0;
                            new_name = "@" prefix "-" sprintf("%03d",count);
                            print new_name;
                            print old_name "\t" new_name >> (prefix "_old_new_name.txt");
                            count++;
                            } else {
                            print $0;
                                   }
                             }' "$INPUT" > "$OUTPUT"
fi
