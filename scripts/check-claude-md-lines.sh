#!/usr/bin/env bash
# Fail when a hand-written line of CLAUDE.md is longer than the cap.
#
# CLAUDE.md is written one sentence per line. Git merges by line, so an entry
# kept as one long paragraph line conflicts whenever two PRs each change a
# sentence of it; the cap catches an entry that was joined back together.
#
# Usage: check-claude-md-lines.sh [file]    (default: the repo's CLAUDE.md)
# Exit:  0 no line over the cap, 1 at least one, 2 the file cannot be read.
set -euo pipefail

# Bytes, not characters, so the count is the same in every locale. Set just
# above the longest sentence in the file (838 bytes when the cap was added).
max_bytes=900
LC_ALL=C

file="${1:-$(cd "$(dirname "$0")/.." && pwd)/CLAUDE.md}"
if [[ ! -r "$file" ]]; then
    echo "check-claude-md-lines: cannot read $file" >&2
    exit 2
fi

# Text between a "<!-- BEGIN X -->" and the next "<!-- END X -->" is an
# installer's managed block, not ours to cap. The first marker shares a line
# with the last hand-written bullet, so a line is measured by what it holds
# outside the blocks.
begin='<!-- BEGIN '
end='<!-- END '
close='-->'

managed=0 number=0 over=0
while IFS= read -r line || [[ -n "$line" ]]; do
    number=$((number + 1))
    ours=""
    while :; do
        if ((managed)); then
            [[ "$line" == *"$end"*"$close"* ]] || break
            line="${line#*"$end"}"
            line="${line#*"$close"}"
            managed=0
        elif [[ "$line" == *"$begin"* ]]; then
            ours+="${line%%"$begin"*}"
            line="${line#*"$begin"}"
            managed=1
        else
            ours+="$line"
            break
        fi
    done
    if ((${#ours} > max_bytes)); then
        echo "$file:$number: ${#ours} bytes, over the $max_bytes-byte cap" >&2
        over=$((over + 1))
    fi
done < "$file"

if ((over)); then
    echo "CLAUDE.md is written one sentence per line: break each line above after a sentence and indent the rest to the list item's text." >&2
    exit 1
fi
echo "$file: no hand-written line over $max_bytes bytes"
