#!/bin/bash
# Read-only monitoring of workflows submitted by submit.sh

set -e
set -o pipefail

ROOT_DIR="${MLBC_ROOT_DIR:-/work/cmcc/jd19424/ML/MLBC}"
LOG_ROOT="$ROOT_DIR/logs"
INTERVAL=5
WATCH=0 TASKS=0 LATEST=0
SELECTOR= FOLLOW_STAGE= FOLLOW_INDEX=

usage() {
    cat <<'USAGE'
Usage: ./monitor.sh [workflow_directory | job_id | --latest] [options]
  No selector              List recent workflows
  --watch                  Refresh continuously (Ctrl+C only stops monitoring)
  --interval SECONDS       Refresh interval (default 5)
  --tasks                  Show individual task statuses
  --follow STAGE [INDEX]   Follow one ANSI log; index required for arrays
  -h, --help               Show help
Environment: MLBC_ROOT_DIR (same project root as submit.sh).
USAGE
}
fail() { printf 'Error: %s\n' "$*" >&2; exit 1; }
positive() { [[ "$1" =~ ^[1-9][0-9]{0,5}$ ]]; }
while (( $# )); do
    case "$1" in
        --latest) LATEST=1; shift ;;
        --watch) WATCH=1; shift ;;
        --tasks) TASKS=1; shift ;;
        --interval) [[ $# -ge 2 ]] && positive "$2" || fail 'Invalid refresh interval'; INTERVAL=$2; shift 2 ;;
        --follow)
            [[ $# -ge 2 ]] || fail 'Specify train, test or consolidate'
            FOLLOW_STAGE=$2; shift 2
            if [[ "${1:-}" =~ ^[0-9]+$ ]]; then FOLLOW_INDEX=$1; shift; fi ;;
        -h|--help) usage; exit 0 ;;
        -*) fail "Unknown option: $1" ;;
        *) [[ -z "$SELECTOR" ]] || fail 'Specify only one workflow'; SELECTOR=$1; shift ;;
    esac
done
[[ -z "$SELECTOR" || "$LATEST" == 0 ]] || fail 'Use either a workflow selector or --latest'
[[ -d "$LOG_ROOT" ]] || fail "Log root not found: $LOG_ROOT"

# submit.sh names directories with a sortable timestamp; no scheduler query
# is needed to discover workflows. Restrict discovery to the expected depth.
discover() {
    find "$LOG_ROOT" -mindepth 3 -maxdepth 3 -type f -name jobs.tsv -print0 |
        while IFS= read -r -d '' file; do
            dir=${file%/jobs.tsv}
            printf '%s\t%s\n' "${dir##*/}" "$dir"
        done | LC_ALL=C sort -r | cut -f2-
}
mapfile -t WORKFLOWS < <(discover)
if [[ -z "$SELECTOR" && "$LATEST" == 0 ]]; then
    (( WATCH == 0 && TASKS == 0 )) && [[ -z "$FOLLOW_STAGE" ]] || fail 'Select a workflow or --latest'
    printf '%-45s %s\n' WORKFLOW JOB_IDS
    for dir in "${WORKFLOWS[@]:0:20}"; do
        ids=$(awk -F '\t' 'NR>1 && $2 ~ /^[0-9]+$/ {printf "%s%s:%s", sep,$1,$2; sep=" "}' "$dir/jobs.tsv")
        printf '%-45s %s\n' "${dir#"$LOG_ROOT/"}" "${ids:-not submitted}"
    done
    if (( ${#WORKFLOWS[@]} == 0 )); then echo 'No workflows found.'; fi
    exit 0
fi
if (( LATEST )); then
    (( ${#WORKFLOWS[@]} )) || fail 'No workflows found'
    DIR=${WORKFLOWS[0]}
elif [[ -d "$SELECTOR" && -f "$SELECTOR/jobs.tsv" ]]; then
    DIR=$(cd "$SELECTOR" && pwd -P)
elif [[ -d "$LOG_ROOT/$SELECTOR" && -f "$LOG_ROOT/$SELECTOR/jobs.tsv" ]]; then
    DIR=$(cd "$LOG_ROOT/$SELECTOR" && pwd -P)
elif [[ "$SELECTOR" =~ ^[1-9][0-9]*$ ]]; then
    matches=()
    for dir in "${WORKFLOWS[@]}"; do
        if awk -F '\t' -v id="$SELECTOR" 'NR>1 && $2==id {found=1} END{exit !found}' "$dir/jobs.tsv"; then matches+=("$dir"); fi
    done
    (( ${#matches[@]} == 1 )) || fail "Expected one workflow for job $SELECTOR; found ${#matches[@]}"
    DIR=${matches[0]}
else
    fail "Workflow not found: $SELECTOR"
fi

# Read plans as well as jobs.tsv so partially submitted workflows remain visible.
declare -a STAGES=()
declare -A COUNT IDS DEP STATE HOST QUEUE
for stage in train test consolidate; do
    [[ -f "$DIR/$stage/plan.log" ]] || continue
    count=$(awk -F '\t' '$1=="MLBC_PLAN" {print $4}' "$DIR/$stage/plan.log")
    positive "$count" || fail "Invalid task count in $stage/plan.log"
    STAGES+=("$stage"); COUNT[$stage]=$count
done
(( ${#STAGES[@]} )) || fail 'No stage plans found'

read_jobs() {
    IDS=(); DEP=()
    while IFS=$'\t' read -r stage id dep; do
        [[ "$stage" == stage ]] && continue
        [[ "$stage" =~ ^(train|test|consolidate)$ && "$id" =~ ^[1-9][0-9]*$ ]] || continue
        [[ -n "${COUNT[$stage]:-}" ]] || continue
        IDS[$stage]=$id; DEP[$stage]=$dep
    done < "$DIR/jobs.tsv"
}
read_jobs

if [[ -n "$FOLLOW_STAGE" ]]; then
    (( WATCH == 0 && TASKS == 0 )) || fail 'Use --follow separately from --watch or --tasks'
    [[ "$FOLLOW_STAGE" =~ ^(train|test|consolidate)$ ]] || fail 'Invalid stage'
    [[ -n "${COUNT[$FOLLOW_STAGE]:-}" ]] || fail 'Stage not in workflow'
    id=${IDS[$FOLLOW_STAGE]:-}; [[ -n "$id" ]] || fail 'Stage has no recorded job ID'
    count=${COUNT[$FOLLOW_STAGE]}
    suffix=
    if (( count > 1 )); then
        positive "$FOLLOW_INDEX" && (( FOLLOW_INDEX <= count )) || fail "Specify an array index from 1 to $count"
        suffix="_$FOLLOW_INDEX"
    else
        [[ -z "$FOLLOW_INDEX" || "$FOLLOW_INDEX" == 1 || "$FOLLOW_INDEX" == 0 ]] || fail 'Single job has no array index'
    fi
    file="$DIR/$FOLLOW_STAGE/job_${id}${suffix}.ansi"
    printf 'Following %s (Ctrl+C detaches; jobs continue).\n' "$file"
    exec tail -n +1 -F -- "$file"
fi

command -v bjobs >/dev/null || fail 'bjobs is not available on this host'

# Query each stage once per refresh. Never infer success from absent rows or
# from worker logs: completed jobs may have aged out of bjobs history.
query_stage() {
    local stage=$1 id=${IDS[$1]:-} raw rc=0 jid idx stat queue host extra
    [[ -n "$id" ]] || return 0
    raw=$(LC_ALL=C bjobs -a -noheader -o 'jobid jobindex stat queue exec_host' "$id" 2>&1) || rc=$?
    if (( rc != 0 )); then
        printf 'Warning: %s (%s): %s\n' "$stage" "$id" "$raw" >&2
    fi
    while read -r jid idx stat queue host extra; do
        [[ "$jid" == "$id" || "$jid" =~ ^${id}\[[0-9]+\]$ ]] || continue
        [[ "$stat" =~ ^(PEND|RUN|DONE|EXIT|PSUSP|USUSP|SSUSP|WAIT|UNKWN|ZOMBI|PROV)$ ]] || continue
        if (( COUNT[$stage] == 1 )); then idx=1
        else positive "$idx" && (( idx <= COUNT[$stage] )) || continue; fi
        STATE[$stage,$idx]=$stat; QUEUE[$stage,$idx]=${queue:--}; HOST[$stage,$idx]=${host:--}
    done <<< "$raw"
    return 0
}

# BLOCKED is a derived diagnosis, not an LSF status. Only mark a pending
# task when a recorded success dependency has a confirmed terminal failure.
blocked() {
    local stage=$1 idx=$2 dep=${DEP[$1]:-} upstream= other i
    [[ "${STATE[$stage,$idx]:-}" == PEND && -n "$dep" ]] || return 1
    for other in "${STAGES[@]}"; do
        [[ -n "${IDS[$other]:-}" ]] || continue
        if [[ "$dep" == "done(${IDS[$other]}[*])" ]]; then
            [[ "${STATE[$other,$idx]:-}" == EXIT ]] && return 0
        elif [[ "$dep" == "done(${IDS[$other]})" || "$dep" == "numdone(${IDS[$other]}, *)" ]]; then
            for ((i=1;i<=COUNT[$other];i++)); do
                [[ "${STATE[$other,$i]:-}" == EXIT || "${STATE[$other,$i]:-}" == BLOCKED ]] && return 0
            done
        fi
    done
    return 1
}

snapshot() {
    local stage i stat done run pend failed susp block unknown unsubmitted total=0 completed=0 active=0
    read_jobs
    STATE=(); HOST=(); QUEUE=()
    printf 'Workflow: %s\nUpdated:  %s\n\n' "$DIR" "$(date -Is)"
    for stage in "${STAGES[@]}"; do query_stage "$stage"; done
    printf '%-12s %-12s %6s %6s %6s %6s %6s %6s %7s %7s\n' STAGE JOB_ID TOTAL DONE RUN PEND EXIT SUSP BLOCKED UNKNOWN
    for stage in "${STAGES[@]}"; do
        done=0 run=0 pend=0 failed=0 susp=0 block=0 unknown=0
        for ((i=1;i<=COUNT[$stage];i++)); do
            if blocked "$stage" "$i"; then STATE[$stage,$i]=BLOCKED; fi
            stat=${STATE[$stage,$i]:-UNKNOWN}
            case "$stat" in
                DONE) done=$((done+1));; RUN) run=$((run+1));;
                PEND|WAIT|PROV) pend=$((pend+1));; EXIT) failed=$((failed+1));;
                PSUSP|USUSP|SSUSP) susp=$((susp+1));; BLOCKED) block=$((block+1));;
                *) unknown=$((unknown+1));;
            esac
        done
        printf '%-12s %-12s %6d %6d %6d %6d %6d %6d %7d %7d\n' "$stage" "${IDS[$stage]:-NOT_SUBMITTED}" "${COUNT[$stage]}" "$done" "$run" "$pend" "$failed" "$susp" "$block" "$unknown"
        total=$((total+COUNT[$stage])); completed=$((completed+done))
        if [[ "$stage" != consolidate ]]; then active=$((active+run)); fi
    done
    printf '\nCompleted: %d/%d (%d%%) | Running GPU jobs: %d\n' "$completed" "$total" "$((100*completed/total))" "$active"
    printf 'UNKNOWN includes unavailable/expired scheduler records and unsubmitted tasks. BLOCKED is inferred from upstream failures.\n'
    if (( TASKS )); then
        printf '\n%-12s %-20s %-12s %-15s %s\n' STAGE JOB STATUS QUEUE HOST
        for stage in "${STAGES[@]}"; do
            for ((i=1;i<=COUNT[$stage];i++)); do
                id=${IDS[$stage]:--}
                if (( COUNT[$stage] > 1 )); then id="$id[$i]"; fi
                printf '%-12s %-20s %-12s %-15s %s\n' "$stage" "$id" "${STATE[$stage,$i]:-UNKNOWN}" "${QUEUE[$stage,$i]:--}" "${HOST[$stage,$i]:--}"
            done
        done
    fi
}

if (( WATCH )); then
    trap 'exit 0' INT TERM
    while true; do
        if [[ -t 1 ]]; then printf '\033[H\033[2J'; fi
        snapshot
        printf '\nRefreshing every %s seconds; Ctrl+C detaches.\n' "$INTERVAL"
        sleep "$INTERVAL"
    done
else
    snapshot
fi
