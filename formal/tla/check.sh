#!/bin/sh
# Run TLC on every configuration of this directory, or on the ones named, and compare
# each result with the `\* expect:` line of the configuration:
#
#   pass             TLC finds no error.
#   violate NAME     TLC reports exactly that invariant or property violated.
#   witness          each listed invariant, checked in a run of its own, is violated,
#                    which shows that the states it negates are reachable.
#
# TLC is the command that runs TLC, for example
#   TLC="java -XX:+UseParallelGC -cp /path/to/tla2tools.jar tlc2.TLC" ./check.sh
# Logs go to $LOGS (default: ./logs). Exits 1 when a result differs from its expectation.
set -u
cd "$(dirname "$0")" || exit 1
: "${TLC:?set TLC to the command that runs tlc2.TLC}"
LOGS=${LOGS:-logs}
mkdir -p "$LOGS" || exit 1
status=0

run() { # config module log
    $TLC -workers auto -deadlock -metadir "${3%.log}.states" -config "$1" "$2.tla" > "$3" 2>&1
    code=$?
    rm -rf "${3%.log}.states"
    case $code in
        0)  if grep -q '^Model checking completed[.] No error has been found[.]' "$3"; then
                echo pass
                return
            fi ;;
        12) name=$(sed -n 's/^Error: Invariant \([A-Za-z_][A-Za-z_0-9]*\) is violated[.].*/\1/p;
                           s/^Error: Invariant \([A-Za-z_][A-Za-z_0-9]*\) is violated by the initial state:.*/\1/p' "$3")
            if [ -n "$name" ]; then echo "violate $name"; return; fi ;;
        13) name=$(sed -n 's/^Error: Action property \([A-Za-z_][A-Za-z_0-9]*\) is violated[.].*/\1/p;
                           s/^Error: Temporal properties were violated[.].*/temporal/p' "$3")
            if [ -n "$name" ]; then echo "violate $name"; return; fi ;;
    esac
    echo "unexpected TLC result (exit $code, log $3)"
}

witness_configs() { # config output-prefix
    # Parse the whole list before emitting any single-invariant configs. Preserve
    # the other TLC directives, including those after an invariant section.
    awk -v prefix="$2" '
        function invalid() { rejected = 1; exit 1 }
        {
            original = $0
            sub(/\\\*.*/, "")
            sub(/[[:space:]]+$/, "")
            first = 1
            if ($0 ~ /\(\*/ || $0 ~ /\*\)/) invalid()
            if ($1 == "INVARIANT" || $1 == "INVARIANTS") {
                inside = 1
                first = 2
            } else if ($0 ~ /(^|[^[:alnum:]_])INVARIANTS?([^[:alnum:]_]|$)/) {
                invalid()
            } else if ($1 ~ /^(CONSTANTS?|CONSTRAINTS?|ACTION_CONSTRAINTS?|INIT|NEXT|VIEW|SYMMETRY|SPECIFICATION|PROPERTY|PROPERTIES|TYPE|TYPE_CONSTRAINT|CHECK_DEADLOCK)$/) {
                inside = 0
            }
            if (!inside) {
                body = body original "\n"
                next
            }
            for (i = first; i <= NF; i++) {
                if ($i !~ /^W_[[:alnum:]_]+$/ || seen[$i]++) invalid()
                names[++n] = $i
            }
        }
        END {
            if (rejected || !n) exit 1
            for (i = 1; i <= n; i++) {
                cfg = prefix "-" names[i] ".cfg"
                printf "%sINVARIANT %s\n", body, names[i] > cfg
                close(cfg)
                print names[i]
            }
        }
    ' "$1"
}

report() { # label expected actual
    if [ "$2" = "$3" ]; then echo "ok    $1 ($3)"; else echo "FAIL  $1: expected $2, got $3"; status=1; fi
}

if [ $# -eq 0 ]; then set -- *.cfg; fi
for config in "$@"; do
    file=${config##*/}
    base=${file%.cfg}
    module=${base%%_*}
    expect=$(sed -n '/^\\\* expect: /{s/^\\\* expect: //;s/[[:space:]]*$//;p;}' "$config")
    if [ "$expect" = witness ]; then
        if ! names=$(witness_configs "$config" "$LOGS/$base"); then
            echo "FAIL  $base: invalid or empty witness list"
            status=1
            continue
        fi
        for invariant in $names; do
            single="$LOGS/$base-$invariant.cfg"
            report "$base $invariant" "violate $invariant" "$(run "$single" "$module" "$LOGS/$base-$invariant.log")"
        done
    else
        case $expect in
            pass|violate\ *) report "$base" "$expect" "$(run "$config" "$module" "$LOGS/$base.log")" ;;
            *) echo "FAIL  $base: invalid or missing expectation"; status=1 ;;
        esac
    fi
done
exit $status
