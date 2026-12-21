#!/usr/bin/env bash
# Exercise check-claude-md-lines.sh on fixtures and on a re-joined copy of CLAUDE.md.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
check="$here/check-claude-md-lines.sh"
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT

failures=0
locale=""
# expect <want-exit> <name> [<text the output must contain>]: runs the check on
# $fixture/<name>.md, under $locale when that is set.
expect() {
    local want=$1 name=$2 needle=${3:-} out got=0
    if [[ -n "$locale" ]]; then
        out=$(LC_ALL=$locale bash "$check" "$fixture/$name.md" 2>&1) || got=$?
    else
        out=$(bash "$check" "$fixture/$name.md" 2>&1) || got=$?
    fi
    if [[ "$got" -ne "$want" ]]; then
        echo "FAIL $name: exit $got, expected $want" >&2
        printf '%s\n' "$out" >&2
        failures=$((failures + 1))
    elif [[ -n "$needle" && "$out" != *"$needle"* ]]; then
        echo "FAIL $name: output does not mention '$needle'" >&2
        printf '%s\n' "$out" >&2
        failures=$((failures + 1))
    else
        echo "ok   $name"
    fi
}

long=$(printf '%2000s' '' | tr ' ' x)
begin='<!-- BEGIN LOOM ORCHESTRATION -->'
end='<!-- END LOOM ORCHESTRATION -->'

printf '%s\n' '# Notes' '' '- One sentence.' '  Another sentence.' \
    > "$fixture/short.md"
expect 0 short

printf '%s\n' '# Notes' '' "- $long" '- Short.' > "$fixture/long.md"
expect 1 long "long.md:3:"

# A managed block is the installer's text, not ours to cap.
printf '%s\n' '- Short.' "$begin" "$long" "$end" > "$fixture/managed.md"
expect 0 managed

# The first marker shares a line with the last hand-written bullet, as in the
# real file: only the hand-written part of that line counts.
printf '%s\n' '- Short.' "- Last bullet.$begin$long" "$end" \
    > "$fixture/marker-line-short.md"
expect 0 marker-line-short

printf '%s\n' '- Short.' "- $long$begin" 'managed' "$end" \
    > "$fixture/marker-line-long.md"
expect 1 marker-line-long "marker-line-long.md:2:"

printf '%s\n' '- Short.' "$begin" 'managed' "$end" '' "- $long" \
    > "$fixture/after-managed.md"
expect 1 after-managed "after-managed.md:6:"

# The cap is in bytes whatever the caller's locale: 400 em dashes are 400
# characters but 1200 bytes.
dashes=$(printf '%400s' '' | sed 's/ /—/g')
printf '%s\n' "- $dashes" > "$fixture/multibyte.md"
for locale in C C.UTF-8 en_US.UTF-8; do
    cp "$fixture/multibyte.md" "$fixture/multibyte-$locale.md"
    expect 1 "multibyte-$locale" "1202 bytes"
done
locale=""

expect 2 does-not-exist

# The real file, with every entry joined back into the single line it was
# before the one-sentence-per-line reflow, must be refused.
awk '
    function flush() { if (have) print buf; have = 0 }
    /^ *```/ { flush(); print; fence = !fence; next }
    fence { print; next }
    have && /^ +[^ ]/ && !/^ *[-*+] / { sub(/^ +/, ""); buf = buf " " $0; next }
    { flush(); buf = $0; have = 1 }
    END { flush() }
' "$here/../CLAUDE.md" > "$fixture/joined.md"
expect 1 joined "joined.md:"

if [[ "$failures" -ne 0 ]]; then
    echo "$failures check(s) failed" >&2
    exit 1
fi
echo "all checks passed"
