#!/usr/bin/env bash
set -uo pipefail
source "$(dirname "$0")/lib.sh"

SCENARIOS=(s1-baseline s2-online-reconfig s3-force-recovery s4-zookeeper-reload)
RESULTS_FILE="$REPO_DIR/results-$(date +%Y%m%d-%H%M%S).txt"

declare -A STATUS
declare -A NOTES

for s in "${SCENARIOS[@]}"; do
    blue ""
    blue "######################################################################"
    blue "#  $s"
    blue "######################################################################"
    blue ""

    # Fresh environment per scenario.
    bash "$(dirname "$0")/setup.sh"

    if bash "$(dirname "$0")/${s}.sh" 2>&1 | tee "$REPO_DIR/${s}.log"; then
        STATUS[$s]=PASS
    else
        STATUS[$s]=FAIL
    fi
done

{
    echo "Demo results - $(date)"
    echo
    printf "%-25s %s\n" "Scenario" "Result"
    printf "%-25s %s\n" "--------" "------"
    for s in "${SCENARIOS[@]}"; do
        printf "%-25s %s\n" "$s" "${STATUS[$s]}"
    done
} | tee "$RESULTS_FILE"

green ""
green "Results saved to $RESULTS_FILE"
