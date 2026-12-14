#!/bin/sh
# Exercise enumeration and exit/message matching without launching the model checker.
set -eu
here=$(dirname "$0")
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
cp "$here/check.sh" "$work/"
cd "$work"
TLC='sh fake-tlc.sh'
LOGS=logs
export TLC LOGS
cat > fake-tlc.sh <<'EOF'
while [ "$1" != -config ]; do shift; done
cfg=$2
echo "$cfg" >> calls
case $cfg in
    *-W_*.cfg)
        # Each invocation has exactly one invariant and the trailing directive.
        name=$(awk '$1 == "INVARIANT" { print $2 }' "$cfg")
        grep -qx 'CHECK_DEADLOCK FALSE' "$cfg" || exit 151
        echo "Error: Invariant $name is violated."
        exit 12 ;;
    *)
        echo "$MESSAGE"
        exit "$CODE" ;;
esac
EOF
cat > Model_Witness.cfg <<'EOF'
\* expect: witness
  INVARIANTS W_A
	W_B2   \* also reachable
  W_C
CHECK_DEADLOCK FALSE
EOF
sh check.sh
cat > expected <<'EOF'
logs/Model_Witness-W_A.cfg
logs/Model_Witness-W_B2.cfg
logs/Model_Witness-W_C.cfg
EOF
diff expected calls

reject() {
    if sh check.sh "$1"; then echo "unexpected success for $1" >&2; exit 1; fi
}
for list in 'INVARIANTS' 'INVARIANTS W_A NotAWitness' 'INVARIANTS W_A W_A'; do
    printf '%s\n' '\* expect: witness' "$list" > Model_Invalid.cfg
    reject Model_Invalid.cfg
done
diff expected calls  # An invalid list must never launch a partial set of runs.
printf '%s\n' '\* expect: pass' > Model_Pass.cfg
printf '%s\n' '\* expect: violate Actual2' > Model_Violate.cfg
MESSAGE='Model checking completed. No error has been found.'
CODE=0
export MESSAGE CODE
sh check.sh Model_Pass.cfg
CODE=75
reject Model_Pass.cfg
MESSAGE='Error: Invariant Actual2 is violated.'
CODE=12
sh check.sh Model_Violate.cfg
CODE=255
reject Model_Violate.cfg
CODE=12
MESSAGE='Error: Invariant Other is violated.'
reject Model_Violate.cfg
MESSAGE='Error: Action property Actual2 is violated.'
CODE=13
sh check.sh Model_Violate.cfg
printf '%s\n' '\* expect: violate temporal' > Model_Temporal.cfg
MESSAGE='Error: Temporal properties were violated.'
sh check.sh Model_Temporal.cfg
TLC=missing-tlc-command-for-check-test
reject Model_Pass.cfg
