#!/bin/bash
set -e
set -o pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/utils/logging.sh"
source "$SCRIPT_DIR/utils/planning.sh"

ROOT_DIR="${MLBC_ROOT_DIR:-/work/cmcc/jd19424/ML/MLBC}"
LOG_ROOT="$ROOT_DIR/logs"
INTERVAL=5
WATCH=0 TASKS=0 LATEST=0
SELECTOR= FOLLOW_STAGE= FOLLOW_INDEX=
TASK_FILTER=all
FOLLOW_LINES=+1
LINES_SET=0
declare -a WORKFLOWS=() STAGES=()
declare -A COUNT IDS DEP STATE HOST QUEUE SUBMITTED

usage() {
    cat <<'USAGE'
Usage: ./monitor.sh [workflow_directory | job_id | --latest] [options]
  No selector              List recent workflows
  --watch                  Refresh continuously (Ctrl+C only stops monitoring)
  --interval SECONDS       Refresh interval (default 5)
  --tasks                  Show individual task statuses
  --active                 Show running, pending and suspended tasks
  --failed                 Show failed and blocked tasks
  --follow STAGE [INDEX]   Follow one job log; index required for arrays
  --lines N                Start following with last N lines (default: all)
  --no-color               Disable terminal colors
  -h, --help               Show help
Environment: MLBC_ROOT_DIR (same project root as submit.sh).
USAGE
}

fail() { printf 'Error: %s\n' "$*" >&2; exit 1; }
positive() { [[ "$1" =~ ^[1-9][0-9]{0,5}$ ]]; }

parse_args() {
    while (( $# )); do
        case "$1" in
            --latest) LATEST=1; shift ;;
            --watch) WATCH=1; shift ;;
            --tasks) TASKS=1; shift ;;
            --active|--failed)
                [[ "$TASK_FILTER" == all || "$TASK_FILTER" == "${1#--}" ]] || fail 'Use either --active or --failed'
                TASK_FILTER=${1#--}
                TASKS=1
                shift ;;
            --no-color) export NO_COLOR=1; shift ;;
            --lines)
                [[ $# -ge 2 && "$2" =~ ^(0|[1-9][0-9]{0,5})$ ]] || fail 'Invalid line count'
                FOLLOW_LINES=$2
                LINES_SET=1
                shift 2 ;;
            --interval)
                [[ $# -ge 2 ]] && positive "$2" || fail 'Invalid refresh interval'
                INTERVAL=$2; shift 2 ;;
            --follow)
                [[ $# -ge 2 && "$2" =~ ^(train|test|consolidate)$ ]] || fail 'Specify train, test or consolidate'
                FOLLOW_STAGE=$2; shift 2
                if [[ "${1:-}" =~ ^[0-9]+$ ]]; then FOLLOW_INDEX=$1; shift; fi ;;
            -h|--help) usage; exit 0 ;;
            -*) fail "Unknown option: $1" ;;
            *) [[ -z "$SELECTOR" ]] || fail 'Specify only one workflow'; SELECTOR=$1; shift ;;
        esac
    done
    [[ -z "$SELECTOR" || "$LATEST" == 0 ]] || fail 'Use either a workflow selector or --latest'
    [[ "$LINES_SET" == 0 || -n "$FOLLOW_STAGE" ]] || fail '--lines requires --follow'
}

# ==========================================================
# Workflow discovery and selection
# ==========================================================

discover() {
    local file dir
    find "$LOG_ROOT" -mindepth 3 -maxdepth 3 -type f -name jobs.tsv -print0 |
        while IFS= read -r -d '' file; do
            dir=${file%/jobs.tsv}
            printf '%s\t%s\n' "${dir##*/}" "$dir"
        done | LC_ALL=C sort -r | cut -f2-
}

list_workflows() {
    local dir ids
    printf '%s%-45s %s%s\n' "$BOLD" WORKFLOW JOB_IDS "$RESET"
    for dir in "${WORKFLOWS[@]:0:20}"; do
        ids=$(awk -F '\t' 'NR>1 && $2 ~ /^[0-9]+$/ {printf "%s%s:%s", sep,$1,$2; sep=" "}' "$dir/jobs.tsv")
        printf '%-45s %s\n' "${dir#"$LOG_ROOT/"}" "${ids:-not submitted}"
    done
    if (( ${#WORKFLOWS[@]} == 0 )); then echo 'No workflows found.'; fi
}

select_workflow() {
    local dir
    local -a matches=()
    if (( LATEST )); then
        (( ${#WORKFLOWS[@]} )) || fail 'No workflows found'
        DIR=${WORKFLOWS[0]}
    elif [[ -d "$SELECTOR" && -f "$SELECTOR/jobs.tsv" ]]; then
        DIR=$(cd "$SELECTOR" && pwd -P)
    elif [[ -d "$LOG_ROOT/$SELECTOR" && -f "$LOG_ROOT/$SELECTOR/jobs.tsv" ]]; then
        DIR=$(cd "$LOG_ROOT/$SELECTOR" && pwd -P)
    elif [[ "$SELECTOR" =~ ^[1-9][0-9]*$ ]]; then
        for dir in "${WORKFLOWS[@]}"; do
            if awk -F '\t' -v id="$SELECTOR" 'NR>1 && $2==id {found=1} END{exit !found}' "$dir/jobs.tsv"; then matches+=("$dir"); fi
        done
        (( ${#matches[@]} == 1 )) || fail "Expected one workflow for job $SELECTOR; found ${#matches[@]}"
        DIR=${matches[0]}
    else
        fail "Workflow not found: $SELECTOR"
    fi
}

# Read the effective submitted indices, not MLBC_PENDING (which --submit-all can override).
read_plans() {
    local stage count indices file
    for stage in train test consolidate; do
        [[ -f "$DIR/$stage/plan.log" ]] || continue
        count=$(awk -F '\t' '$1=="MLBC_PLAN" {print $4}' "$DIR/$stage/plan.log")
        positive "$count" || fail "Invalid task count in $stage/plan.log"
        file="$DIR/$stage/submitted_indices"
        [[ -f "$file" ]] || fail "Missing submitted indices: $file"
        indices=$(cat "$file")
        validate_pending_indices "$indices" "$count" || fail "Invalid submitted indices for $stage"
        STAGES+=("$stage")
        COUNT[$stage]=$count
        SUBMITTED[$stage]=$indices
    done
    (( ${#STAGES[@]} )) || fail 'No stage plans found'
}

read_jobs() {
    local stage id dep
    IDS=() DEP=()
    while IFS=$'\t' read -r stage id dep; do
        [[ "$stage" =~ ^(train|test|consolidate)$ && "$id" =~ ^[1-9][0-9]*$ ]] || continue
        [[ -n "${COUNT[$stage]:-}" ]] || continue
        IDS[$stage]=$id
        DEP[$stage]=$dep
    done < "$DIR/jobs.tsv"
}

# ==========================================================
# Live log following
# ==========================================================

follow_log() {
    local id count suffix= file job_ref
    (( WATCH == 0 && TASKS == 0 )) || fail 'Use --follow separately from --watch or task filters'
    [[ -n "${COUNT[$FOLLOW_STAGE]:-}" ]] || fail 'Stage not in workflow'
    count=${COUNT[$FOLLOW_STAGE]}
    [[ "${SUBMITTED[$FOLLOW_STAGE]}" != none ]] || fail 'All groups were reused; no new job logs exist'
    if (( count > 1 )); then
        positive "$FOLLOW_INDEX" && (( FOLLOW_INDEX <= count )) || fail "Specify an array index from 1 to $count"
        contains_group_index "${SUBMITTED[$FOLLOW_STAGE]}" "$FOLLOW_INDEX" || fail "Group $FOLLOW_INDEX was reused; no new job log exists"
        suffix="_$FOLLOW_INDEX"
    else
        [[ -z "$FOLLOW_INDEX" || "$FOLLOW_INDEX" == 1 || "$FOLLOW_INDEX" == 0 ]] || fail 'Single job has no array index'
    fi
    id=${IDS[$FOLLOW_STAGE]:-}
    [[ -n "$id" ]] || fail 'Stage has no recorded job ID'
    job_ref=$id
    if (( count > 1 )); then job_ref="$id[$FOLLOW_INDEX]"; fi
    file="$DIR/$FOLLOW_STAGE/job_${id}${suffix}.log"

    printf '%sFollowing %s | %s%s\n' "$BOLD" "$FOLLOW_STAGE" "$job_ref" "$RESET"
    printf '%s%s%s\n' "$DIM" "$file" "$RESET"
    printf '%sCtrl+C detaches; jobs continue.%s\n\n' "$DIM" "$RESET"
    tail -n "$FOLLOW_LINES" -F -- "$file" | colorize_log
}

# ==========================================================
# Scheduler status and dependency diagnosis
# ==========================================================

# Never infer success from absent scheduler rows.
query_stage() {
    local stage=$1 id=${IDS[$1]:-}
    local raw rc=0 jid idx stat queue host extra
    [[ -n "$id" && "${SUBMITTED[$stage]}" != none ]] || return 0
    raw=$(LC_ALL=C bjobs -a -noheader -o 'jobid jobindex stat queue exec_host' "$id" 2>&1) || rc=$?
    if (( rc != 0 )); then printf 'Warning: %s (%s): %s\n' "$stage" "$id" "$raw" >&2; fi
    while read -r jid idx stat queue host extra; do
        [[ "$jid" == "$id" || "$jid" =~ ^${id}\[[0-9]+\]$ ]] || continue
        [[ "$stat" =~ ^(PEND|RUN|DONE|EXIT|PSUSP|USUSP|SSUSP|WAIT|UNKWN|ZOMBI|PROV)$ ]] || continue
        if (( COUNT[$stage] == 1 )); then
            idx=1
        else
            positive "$idx" && (( idx <= COUNT[$stage] )) || continue
        fi
        contains_group_index "${SUBMITTED[$stage]}" "$idx" || continue
        STATE[$stage,$idx]=$stat
        QUEUE[$stage,$idx]=${queue:--}
        HOST[$stage,$idx]=${host:--}
    done <<< "$raw"
    return 0
}

# BLOCKED is derived only from confirmed upstream failures.
failed_dependency() {
    local stage=$1 idx=$2 dep=${DEP[$1]:-}
    local other i
    [[ "${STATE[$stage,$idx]:-}" == PEND && -n "$dep" ]] || return 1
    for other in "${STAGES[@]}"; do
        [[ -n "${IDS[$other]:-}" ]] || continue
        if [[ "$dep" == "done(${IDS[$other]}[*])" ]]; then
            case "${STATE[$other,$idx]:-}" in EXIT|BLOCKED) return 0 ;; esac
        elif [[ "$dep" == "done(${IDS[$other]})" || "$dep" == "numdone(${IDS[$other]}, *)" ]]; then
            for ((i=1; i<=COUNT[$other]; i++)); do
                case "${STATE[$other,$i]:-}" in EXIT|BLOCKED) return 0 ;; esac
            done
        fi
    done
    return 1
}

refresh_status() {
    local stage i
    read_jobs
    STATE=() HOST=() QUEUE=()
    for stage in "${STAGES[@]}"; do
        for ((i=1; i<=COUNT[$stage]; i++)); do
            if ! contains_group_index "${SUBMITTED[$stage]}" "$i"; then STATE[$stage,$i]=REUSED; fi
        done
        query_stage "$stage"
    done
    for stage in "${STAGES[@]}"; do
        for ((i=1; i<=COUNT[$stage]; i++)); do
            if failed_dependency "$stage" "$i"; then STATE[$stage,$i]=BLOCKED; fi
        done
    done
}

# ==========================================================
# Display
# ==========================================================

show_summary() {
    local stage i stat reused done run pend failed susp block unknown job_label
    local total=0 completed=0 active=0 total_reused=0 total_running=0
    local -A stage_completed=() stage_running=()

    printf '%s%-12s %-14s %6s %6s %6s %6s %6s %6s %6s %7s %7s%s\n' \
        "$BOLD" STAGE JOB_ID TOTAL REUSED DONE RUN PEND EXIT SUSP BLOCKED UNKNOWN "$RESET"

    for stage in "${STAGES[@]}"; do
        reused=0 done=0 run=0 pend=0 failed=0 susp=0 block=0 unknown=0
        for ((i=1; i<=COUNT[$stage]; i++)); do
            stat=${STATE[$stage,$i]:-UNKNOWN}
            case "$stat" in
                REUSED) reused=$((reused+1)) ;;
                DONE) done=$((done+1)) ;;
                RUN) run=$((run+1)) ;;
                PEND|WAIT|PROV) pend=$((pend+1)) ;;
                EXIT) failed=$((failed+1)) ;;
                PSUSP|USUSP|SSUSP) susp=$((susp+1)) ;;
                BLOCKED) block=$((block+1)) ;;
                *) unknown=$((unknown+1)) ;;
            esac
        done
        if [[ "${SUBMITTED[$stage]}" == none ]]; then job_label=REUSED; else job_label=${IDS[$stage]:-NOT_SUBMITTED}; fi

        printf '%-12s %-14s %6d ' "$stage" "$job_label" "${COUNT[$stage]}"
        print_count REUSED "$reused"; printf ' '
        print_count DONE "$done"; printf ' '
        print_count RUN "$run"; printf ' '
        print_count PEND "$pend"; printf ' '
        print_count EXIT "$failed"; printf ' '
        print_count SUSP "$susp"; printf ' '
        print_count BLOCKED "$block" 7; printf ' '
        print_count UNKNOWN "$unknown" 7; printf '\n'

        stage_completed[$stage]=$((done+reused))
        stage_running[$stage]=$run
        total=$((total+COUNT[$stage]))
        completed=$((completed+done+reused))
        total_reused=$((total_reused+reused))
        total_running=$((total_running+run))
        if [[ "$stage" != consolidate ]]; then active=$((active+run)); fi
    done

    printf '\n'
    for stage in "${STAGES[@]}"; do
        print_progress "$stage" "${stage_completed[$stage]}" "${stage_running[$stage]}" "${COUNT[$stage]}"
    done
    print_progress Overall "$completed" "$total_running" "$total"
    printf '%s= completed/reused  + running  - other%s\n' "$DIM" "$RESET"

    printf '\nCompleted: %s%d/%d (%d%%)%s | Reused: %d | Running GPU jobs: %s%d%s\n' \
        "$GREEN" "$completed" "$total" "$((100*completed/total))" "$RESET" "$total_reused" "$BLUE" "$active" "$RESET"
    printf '%sREUSED indicates groups already complete at submission.\nUNKNOWN includes unavailable/expired scheduler records and unsubmitted tasks.\nBLOCKED is inferred from upstream failures.%s\n' "$DIM" "$RESET"
}

matches_task_filter() {
    case "$TASK_FILTER" in
        all) return 0 ;;
        active) [[ "$1" =~ ^(RUN|PEND|WAIT|PROV|PSUSP|USUSP|SSUSP)$ ]] ;;
        failed) [[ "$1" =~ ^(EXIT|BLOCKED)$ ]] ;;
    esac
}

show_tasks() {
    local stage i id stat shown=0
    printf '\n%sTasks (%s)%s\n' "$BOLD" "$TASK_FILTER" "$RESET"
    printf '%s%-12s %6s %-20s %-12s %-15s %s%s\n' "$BOLD" STAGE GROUP JOB STATUS QUEUE HOST "$RESET"

    for stage in "${STAGES[@]}"; do
        for ((i=1; i<=COUNT[$stage]; i++)); do
            stat=${STATE[$stage,$i]:-UNKNOWN}
            matches_task_filter "$stat" || continue
            if [[ "$stat" == REUSED ]]; then
                id=-
            else
                id=${IDS[$stage]:--}
                if (( COUNT[$stage] > 1 )) && [[ "$id" != - ]]; then id="$id[$i]"; fi
            fi
            printf '%-12s %6d %-20s ' "$stage" "$i" "$id"
            print_status "$stat" 12
            printf ' %-15s %s\n' "${QUEUE[$stage,$i]:--}" "${HOST[$stage,$i]:--}"
            shown=$((shown+1))
        done
    done
    if (( shown == 0 )); then printf '%sNo matching tasks.%s\n' "$DIM" "$RESET"; fi
    printf '%s%d tasks shown.%s\n' "$DIM" "$shown" "$RESET"
}

snapshot() {
    printf '%sWorkflow:%s %s\n%sUpdated:%s  %s\n\n' "$BOLD" "$RESET" "$DIR" "$BOLD" "$RESET" "$(date -Is)"
    refresh_status
    show_summary
    if (( TASKS )); then show_tasks; fi
}

main() {
    parse_args "$@"
    init_colors
    [[ -d "$LOG_ROOT" ]] || fail "Log root not found: $LOG_ROOT"
    local discovered
    discovered=$(discover) || fail 'Workflow discovery failed'
    if [[ -n "$discovered" ]]; then mapfile -t WORKFLOWS <<< "$discovered"; fi
    if [[ -z "$SELECTOR" && "$LATEST" == 0 ]]; then
        (( WATCH == 0 && TASKS == 0 )) && [[ -z "$FOLLOW_STAGE" ]] || fail 'Select a workflow or --latest'
        list_workflows
        return 0
    fi
    select_workflow
    read_plans
    if [[ -n "$FOLLOW_STAGE" ]]; then read_jobs; follow_log; return; fi
    command -v bjobs >/dev/null || fail 'bjobs is not available on this host'
    if (( WATCH )); then
        trap 'exit 0' INT TERM
        while true; do
            if [[ -t 1 && "${TERM:-}" != dumb ]]; then printf '\033[H\033[2J'; fi
            snapshot
            printf '\nRefreshing every %s seconds; Ctrl+C detaches.\n' "$INTERVAL"
            sleep "$INTERVAL"
        done
    else
        snapshot
    fi
}

main "$@"
