#!/bin/bash
set -e
set -o pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/utils/logging.sh"
source "$SCRIPT_DIR/utils/planning.sh"

ROOT_DIR="${MLBC_ROOT_DIR:-/work/cmcc/jd19424/ML/MLBC}"
LOG_ROOT="$ROOT_DIR/logs"
INTERVAL=20
WATCH=0 TASKS=0 LATEST=0
SELECTOR= FOLLOW_STAGE= FOLLOW_INDEX=
TASK_FILTER=all
FOLLOW_LINES=+1
LINES_SET=0
declare -a WORKFLOWS=() STAGES=()
declare -A COUNT IDS DEP STATE HOST QUEUE SUBMITTED
# Epoch seconds; missing entries indicate unavailable timing data.
declare -A SUBMIT_TIME START_TIME FINISH_TIME WAIT_TIME RUN_TIME

usage() {
    cat <<'USAGE'
Usage: ./monitor.sh [workflow_directory | job_id | --latest] [options]
  No selector              List recent workflows
  --watch                  Refresh continuously (Ctrl+C only stops monitoring)
  --interval SECONDS       Refresh interval (default 20)
  --tasks                  Show individual task statuses and timings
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
# Timing helpers
# ==========================================================

format_duration() {
    local seconds=${1:-} precision=${2:-minute}
    if [[ ! "$seconds" =~ ^[0-9]+$ ]]; then
        printf -- '-'
        return
    fi
    if [[ "$precision" == minute ]]; then
        seconds=$(( (seconds+30)/60*60 ))
        printf '%02dh %02dm' "$((seconds/3600))" "$((seconds%3600/60))"
        return
    fi
    printf '%02dh %02dm %02ds' "$((seconds/3600))" "$((seconds%3600/60))" "$((seconds%60))"
}

# LSF short timestamps may omit the year. Resolve them relative to the
# snapshot and roll back one year if the resulting date is in the future.
parse_timestamp() {
    local value=$1 epoch year
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
    # LSF appends a marker such as L to finish_time. GNU date otherwise
    # interprets L as a military timezone (UTC+11).
    if [[ "$value" =~ ^(.*[0-9])[[:space:]]+[LE]$ ]]; then
        value=${BASH_REMATCH[1]}
    fi
    case "$value" in ''|-|N/A|n/a|Unknown|unknown) return 1 ;; esac
    if [[ "$value" =~ ^([A-Za-z]{3}[[:space:]]+[0-9]{1,2}[[:space:]]+[0-9]{2}:[0-9]{2}(:[0-9]{2})?)$ ]]; then
        year=$(date -d "@$NOW" +%Y)
        epoch=$(LC_ALL=C date -d "$value $year" +%s 2>/dev/null) || return 1
        if (( epoch > NOW )); then
            epoch=$(LC_ALL=C date -d "$value $((year-1))" +%s 2>/dev/null) || return 1
        fi
    elif [[ "$value" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}[T[:space:]] ]]; then
        epoch=$(LC_ALL=C date -d "$value" +%s 2>/dev/null) || return 1
    else
        return 1
    fi
    (( epoch > 0 && epoch <= NOW )) || return 1
    printf '%s' "$epoch"
}

read_workflow_time() {
    local name=${DIR##*/}
    WORKFLOW_START=
    # submit.sh creates workflow directories with YYYYMMDD-HHMMSS prefixes.
    if [[ "$name" =~ ^([0-9]{4})([0-9]{2})([0-9]{2})-([0-9]{2})([0-9]{2})([0-9]{2})_ ]]; then
        WORKFLOW_START=$(parse_timestamp "${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]} ${BASH_REMATCH[4]}:${BASH_REMATCH[5]}:${BASH_REMATCH[6]}") || WORKFLOW_START=
    fi
}

record_timing() {
    local key=$1 stat=$2 submitted=$3 started=$4 finished=$5
    local sub start end
    sub=$(parse_timestamp "$submitted") || sub=
    start=$(parse_timestamp "$started") || start=
    end=
    if [[ "$stat" == DONE || "$stat" == EXIT ]]; then
        end=$(parse_timestamp "$finished") || end=
    fi

    # Scheduler times are rounded to the minute. Do not shift the first
    # start or submission before the known workflow creation time.
    if [[ -n "$WORKFLOW_START" ]]; then
        if [[ -n "$sub" ]] && (( sub < WORKFLOW_START && WORKFLOW_START-sub < 60 )); then sub=$WORKFLOW_START; fi
        if [[ -n "$start" ]] && (( start < WORKFLOW_START && WORKFLOW_START-start < 60 )); then start=$WORKFLOW_START; fi
        if [[ -n "$end" && -n "$start" ]] && (( end < start && start-end < 60 )); then end=$start; fi
    fi

    if [[ -n "$sub" ]]; then SUBMIT_TIME[$key]=$sub; fi
    if [[ -n "$start" ]]; then START_TIME[$key]=$start; fi
    if [[ "$stat" == DONE || "$stat" == EXIT ]]; then
        if [[ -n "$end" ]]; then FINISH_TIME[$key]=$end; fi
    else
        end=$NOW
    fi

    if [[ -n "$start" && -n "$sub" ]] && (( start >= sub )); then
        WAIT_TIME[$key]=$((start-sub))
    elif [[ -z "$start" && -n "$sub" && -n "$end" ]] && (( end >= sub )); then
        case "$stat" in
            PEND|WAIT|PROV|PSUSP) WAIT_TIME[$key]=$((end-sub)) ;;
        esac
    fi
    if [[ -n "$start" && -n "$end" ]] && (( end >= start )); then
        case "$stat" in
            RUN|USUSP|SSUSP|DONE|EXIT) RUN_TIME[$key]=$((end-start)) ;;
        esac
    fi
    return 0
}

# ==========================================================
# Scheduler status and dependency diagnosis
# ==========================================================

# Never infer success from absent scheduler rows.
query_stage() {
    local stage=$1 id=${IDS[$1]:-}
    local raw rc=0 jid idx stat queue host submitted started finished extra
    [[ -n "$id" && "${SUBMITTED[$stage]}" != none ]] || return 0
    raw=$(LC_ALL=C bjobs -a -noheader -o "jobid jobindex stat queue exec_host submit_time start_time finish_time delimiter='|'" "$id" 2>&1) || rc=$?
    if (( rc != 0 )); then
        printf 'Warning: %s (%s): timing query failed: %s\n' "$stage" "$id" "$raw" >&2
        # Preserve status monitoring on LSF versions without timing fields.
        rc=0
        raw=$(LC_ALL=C bjobs -a -noheader -o "jobid jobindex stat queue exec_host delimiter='|'" "$id" 2>&1) || rc=$?
        if (( rc != 0 )); then
            printf 'Warning: %s (%s): %s\n' "$stage" "$id" "$raw" >&2
            return 0
        fi
    fi
    while IFS='|' read -r jid idx stat queue host submitted started finished extra; do
        jid=${jid//[[:space:]]/}
        idx=${idx//[[:space:]]/}
        stat=${stat//[[:space:]]/}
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
        record_timing "$stage,$idx" "$stat" "$submitted" "$started" "$finished"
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
    SUBMIT_TIME=() START_TIME=() FINISH_TIME=() WAIT_TIME=() RUN_TIME=()
    NOW=$(date +%s)
    read_workflow_time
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
# Workflow and stage timing summaries
# ==========================================================

show_workflow_timing() {
    local stage i key stat end=0 active=0 incomplete=0 submitted=0 elapsed= precision=minute
    if [[ -z "$WORKFLOW_START" ]]; then
        printf 'Elapsed:   - (submission timestamp unavailable)\n'
        return
    fi
    printf '%sSubmitted:%s %s\n' "$BOLD" "$RESET" "$(date -d "@$WORKFLOW_START" -Is)"
    for stage in "${STAGES[@]}"; do
        for ((i=1; i<=COUNT[$stage]; i++)); do
            key=$stage,$i
            stat=${STATE[$key]:-UNKNOWN}
            case "$stat" in
                REUSED) continue ;;
                DONE|EXIT)
                    if [[ -n "${FINISH_TIME[$key]:-}" ]]; then
                        if (( FINISH_TIME[$key] > end )); then end=${FINISH_TIME[$key]}; fi
                    else
                        incomplete=1
                    fi ;;
                UNKNOWN|UNKWN|ZOMBI) incomplete=1 ;;
                *) active=1 ;;
            esac
            submitted=$((submitted+1))
        done
    done
    if (( active )); then
        precision=second
        end=$NOW
    elif (( incomplete )); then
        printf '%sElapsed:%s   - (incomplete scheduler records)\n' "$BOLD" "$RESET"
        return
    elif (( submitted == 0 )); then
        printf '%sElapsed:%s   - (all groups reused)\n' "$BOLD" "$RESET"
        return
    fi
    if (( end >= WORKFLOW_START )); then elapsed=$((end-WORKFLOW_START)); fi
    printf '%sElapsed:%s   %s\n' "$BOLD" "$RESET" "$(format_duration "$elapsed" "$precision")"
}

# Estimate remaining wall time by filling the currently observed running
# slots with pending tasks. No estimate when progress or timings are unknown.
# A running task exceeding the mean is assumed to need another mean runtime.
estimate_stage_eta() {
    local stage=$1 mean=$2 i key stat runtime remaining pending=0 slots=0 j min_slot
    local -a loads=()
    for ((i=1; i<=COUNT[$stage]; i++)); do
        key=$stage,$i
        stat=${STATE[$key]:-UNKNOWN}
        case "$stat" in
            DONE|REUSED) ;;
            PEND|WAIT|PROV) pending=$((pending+1)) ;;
            RUN)
                runtime=${RUN_TIME[$key]:-}
                [[ -n "$runtime" && -n "$mean" ]] || return 1
                remaining=$((mean-runtime))
                if (( remaining <= 0 )); then remaining=$mean; fi
                loads+=("$remaining")
                slots=$((slots+1)) ;;
            *) return 1 ;;
        esac
    done
    if (( slots == 0 )); then
        if (( pending == 0 )); then printf '0'; return 0; fi
        return 1
    fi
    [[ -n "$mean" ]] && (( mean > 0 )) || return 1
    # Greedy scheduling on currently occupied slots (not the configured cap).
    for ((i=0; i<pending; i++)); do
        min_slot=0
        for ((j=1; j<slots; j++)); do
            if (( loads[j] < loads[min_slot] )); then min_slot=$j; fi
        done
        loads[min_slot]=$((loads[min_slot]+mean))
    done
    remaining=0
    for runtime in "${loads[@]}"; do
        if (( runtime > remaining )); then remaining=$runtime; fi
    done
    printf '%s' "$remaining"
}

show_stage_timing() {
    local stage i key stat first last start runtime elapsed mean total coverage
    local completed known expected active incomplete done_expected eta
    printf '\n%s%-12s %15s %15s %15s %15s %12s%s\n' "$BOLD" STAGE ELAPSED MEAN_DONE CPU/GPU_TIME ETA COVERAGE "$RESET"
    for stage in "${STAGES[@]}"; do
        first=0 last=0 total=0 completed=0 known=0 expected=0
        active=0 incomplete=0 done_expected=0
        local done_total=0 done_known=0
        elapsed= mean=
        for ((i=1; i<=COUNT[$stage]; i++)); do
            key=$stage,$i
            stat=${STATE[$key]:-UNKNOWN}
            [[ "$stat" != REUSED ]] || continue
            start=${START_TIME[$key]:-}
            runtime=${RUN_TIME[$key]:-}
            # Count started tasks and tasks whose start cannot be ruled out.
            # Pending, blocked and reused tasks do not reduce coverage.
            case "$stat" in
                PEND|WAIT|PROV|PSUSP|BLOCKED)
                    if [[ -n "$start" ]]; then expected=$((expected+1)); fi ;;
                *) expected=$((expected+1)) ;;
            esac
            if [[ -n "$start" ]] && (( first == 0 || start < first )); then first=$start; fi
            if [[ -n "$runtime" ]]; then
                total=$((total+runtime))
                known=$((known+1))
            fi
            case "$stat" in
                DONE|EXIT)
                    completed=$((completed+1))
                    if [[ -n "${FINISH_TIME[$key]:-}" ]]; then
                        if (( FINISH_TIME[$key] > last )); then last=${FINISH_TIME[$key]}; fi
                    else
                        incomplete=1
                    fi
                    if [[ "$stat" == DONE ]]; then
                        done_expected=$((done_expected+1))
                        if [[ -n "$runtime" ]]; then
                            done_total=$((done_total+runtime))
                            done_known=$((done_known+1))
                        fi
                    fi ;;
                UNKNOWN|UNKWN|ZOMBI) incomplete=1 ;;
                *) active=1 ;;
            esac
            case "$stat" in
                RUN|DONE|USUSP|SSUSP) [[ -n "$start" ]] || incomplete=1 ;;
            esac
        done
        if (( active )); then last=$NOW; fi
        if (( first > 0 && last >= first && incomplete == 0 )); then elapsed=$((last-first)); fi
        if (( done_known > 0 )); then mean=$((done_total/done_known)); fi
        if (( known == 0 )); then total=; fi
        coverage=-
        if (( expected > 0 )); then coverage="$known/$expected"; fi
        eta=$(estimate_stage_eta "$stage" "$mean") || eta=
        printf '%-12s %15s %15s %15s %15s %12s\n' "$stage" \
            "$(format_duration "$elapsed")" \
            "$(format_duration "$mean")" \
            "$(format_duration "$total")" \
            "$(format_duration "$eta")" \
            "$coverage"
        if (( done_known < done_expected )); then
            printf '%s  Mean based on %d/%d successful tasks with timing data.%s\n' "$DIM" "$done_known" "$done_expected" "$RESET"
        fi
    done
    printf '%sElapsed: first start to last finish (or now). Mean: successful tasks only.\nCPU/GPU time: sum of known job wall times (not CPU-core hours or device utilization).\nETA: estimated remaining stage time at current running concurrency; excludes extra queue/dependency delays.\nETA unavailable without completed timing samples or running jobs, or with failed/unknown/suspended tasks.\nCoverage: runtime data / started or potentially started tasks; totals may be partial.\nScheduler timings are approximate (minute precision).%s\n' "$DIM" "$RESET"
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
    printf '%s%-12s %6s %-20s %-12s %-15s %15s %15s %s%s\n' "$BOLD" STAGE GROUP JOB STATUS QUEUE WAIT RUNTIME HOST "$RESET"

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
            printf ' %-15s %15s %15s %s\n' "${QUEUE[$stage,$i]:--}" \
                "$(format_duration "${WAIT_TIME[$stage,$i]:-}")" \
                "$(format_duration "${RUN_TIME[$stage,$i]:-}")" \
                "${HOST[$stage,$i]:--}"
            shown=$((shown+1))
        done
    done
    if (( shown == 0 )); then printf '%sNo matching tasks.%s\n' "$DIM" "$RESET"; fi
    printf '%s%d tasks shown. Wait includes dependencies; runtime includes suspension time.%s\n' "$DIM" "$shown" "$RESET"
}

snapshot() {
    refresh_status
    printf '%sWorkflow:%s %s\n%sUpdated:%s  %s\n' "$BOLD" "$RESET" "$DIR" "$BOLD" "$RESET" "$(date -d "@$NOW" -Is)"
    show_workflow_timing
    printf '\n'
    show_summary
    show_stage_timing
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
