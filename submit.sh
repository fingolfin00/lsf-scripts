#!/bin/bash
set -eo pipefail

ROOT_DIR="${MLBC_ROOT_DIR:-/work/cmcc/jd19424/ML/MLBC}"
JOB_DIR="$ROOT_DIR/jobs"
SCRIPT_DIR="$ROOT_DIR/scripts"
EARTHML_DIR="$ROOT_DIR/earthML"
VENV_DIR="${EARTHML_VENV:-$ROOT_DIR/.venv}"
PYTHON="$VENV_DIR/bin/python"

source "$JOB_DIR/utils/planning.sh"

# ==========================================================
# Defaults
# ==========================================================

MODE=train_test
PRESET=medium
MAX_CONCURRENT=2
DEPENDENCY=paired
CONSOLIDATE_MAX_CONCURRENT=2
CONSOLIDATE_QUEUE=p_medium
CONSOLIDATE_WALLTIME=01:00
CONSOLIDATE_CPUS=8
CONSOLIDATE_MEMORY=128G
QUEUE_OVERRIDE= WALLTIME_OVERRIDE= CPUS_OVERRIDE= MEMORY_OVERRIDE=
TRAIN_WALLTIME_OVERRIDE= TEST_WALLTIME_OVERRIDE=
DRY_RUN=0
SUBMIT_ALL=0

# ==========================================================
# Command-line interface
# ==========================================================

usage() {
    cat <<'USAGE'
Usage: ./submit.sh [train|test|train_test|test_only|consolidate] [options]
Default workflow: train_test. Default GPU preset: --medium.
  train          training only
  test           testing and consolidation
  train_test     training, testing and consolidation
  test_only      testing only
  consolidate    consolidation only
  --short | --medium | --long
  --queue QUEUE                GPU queue override (both stages)
  --walltime HH:MM             GPU walltime override (both stages)
  --train-walltime HH:MM       training-specific override
  --test-walltime HH:MM        testing-specific override
  --cpus N                     CPU slots per GPU job
  --memory SIZE                memory limit per GPU job (e.g. 128G)
  --max-concurrent N           maximum running elements PER ARRAY
  --dependency paired|all      training-to-testing dependency
  --consolidate-max-concurrent N maximum running consolidation jobs (default 2)
  --consolidate-queue QUEUE    default p_medium
  --consolidate-walltime HH:MM default 01:00
  --consolidate-cpus N         default 8 (s_* queues require one core)
  --consolidate-memory SIZE    default 128G
  --submit-all                 submit all groups, including completed groups
  --dry-run                    plan only; no scheduler submissions/log folders
  -h | --help
Environment: MLBC_ROOT_DIR, EARTHML_VENV.
Select machine, campaign and PARALLEL_BY in the scripts repository.
USAGE
}

fail() { printf 'Error: %s\n' "$*" >&2; exit 1; }

need_value() { [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || fail "Missing value for $1"; }

mode_seen=0
while (( $# )); do
    case "$1" in
        train|test|train_test|test_only|consolidate)
            (( mode_seen == 0 )) || fail 'Specify only one workflow mode'
            MODE=$1; mode_seen=1; shift ;;
        --short|--medium|--long) PRESET=${1#--}; shift ;;
        --submit-all) SUBMIT_ALL=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        -h|--help) usage; exit 0 ;;
        --queue|--walltime|--cpus|--memory|--train-walltime|--test-walltime|--max-concurrent|--dependency|--consolidate-max-concurrent|--consolidate-queue|--consolidate-walltime|--consolidate-cpus|--consolidate-memory)
            need_value "$@"
            case "$1" in
                --queue) QUEUE_OVERRIDE=$2 ;;
                --walltime) WALLTIME_OVERRIDE=$2 ;;
                --cpus) CPUS_OVERRIDE=$2 ;;
                --memory) MEMORY_OVERRIDE=$2 ;;
                --train-walltime) TRAIN_WALLTIME_OVERRIDE=$2 ;;
                --test-walltime) TEST_WALLTIME_OVERRIDE=$2 ;;
                --max-concurrent) MAX_CONCURRENT=$2 ;;
                --dependency) DEPENDENCY=$2 ;;
                --consolidate-max-concurrent) CONSOLIDATE_MAX_CONCURRENT=$2 ;;
                --consolidate-queue) CONSOLIDATE_QUEUE=$2 ;;
                --consolidate-walltime) CONSOLIDATE_WALLTIME=$2 ;;
                --consolidate-cpus) CONSOLIDATE_CPUS=$2 ;;
                --consolidate-memory) CONSOLIDATE_MEMORY=$2 ;;
            esac
            shift 2 ;;
        *) fail "Unknown argument: $1 (see --help)" ;;
    esac
done

# ==========================================================
# Resolve workflow and resources
# ==========================================================

case "$PRESET" in
    short) GPU_QUEUE=g_short; TRAIN_WALLTIME=00:30; TEST_WALLTIME=00:30; CPUS=4 ;;
    medium) GPU_QUEUE=g_medium; TRAIN_WALLTIME=05:00; TEST_WALLTIME=01:00; CPUS=8 ;;
    long) GPU_QUEUE=g_long; TRAIN_WALLTIME=24:00; TEST_WALLTIME=01:00; CPUS=8 ;;
esac

GPU_QUEUE=${QUEUE_OVERRIDE:-$GPU_QUEUE}
TRAIN_WALLTIME=${TRAIN_WALLTIME_OVERRIDE:-${WALLTIME_OVERRIDE:-$TRAIN_WALLTIME}}
TEST_WALLTIME=${TEST_WALLTIME_OVERRIDE:-${WALLTIME_OVERRIDE:-$TEST_WALLTIME}}
CPUS=${CPUS_OVERRIDE:-$CPUS}
MEMORY=${MEMORY_OVERRIDE:-128G}
case "$MODE" in
    train) STAGES=(train) ;;
    test) STAGES=(test consolidate) ;;
    train_test) STAGES=(train test consolidate) ;;
    test_only) STAGES=(test) ;;
    consolidate) STAGES=(consolidate) ;;
esac

# ==========================================================
# Validation
# ==========================================================

positive() { [[ "$1" =~ ^[1-9][0-9]{0,5}$ ]]; }
queue_name() { [[ "$1" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]]; }
walltime() { [[ "$1" =~ ^[0-9]{1,4}:[0-5][0-9]$ && "$1" =~ [1-9] ]]; }
memory() { [[ "$1" =~ ^[1-9][0-9]{0,8}[MG]$ ]]; }

positive "$MAX_CONCURRENT" || fail 'Invalid concurrency limit'
positive "$CONSOLIDATE_MAX_CONCURRENT" || fail 'Invalid consolidation concurrency limit'

[[ "$DEPENDENCY" == paired || "$DEPENDENCY" == all ]] || fail 'Dependency must be paired or all'

# Resolve stage resources once, for validation, display and submission.
declare -A QUEUES WALLTIMES CPU_SLOTS MEMORIES GPUS CONCURRENCY
for stage in train test consolidate; do
    if [[ "$stage" == consolidate ]]; then
        QUEUES[$stage]=$CONSOLIDATE_QUEUE
        WALLTIMES[$stage]=$CONSOLIDATE_WALLTIME
        CPU_SLOTS[$stage]=$CONSOLIDATE_CPUS
        MEMORIES[$stage]=$CONSOLIDATE_MEMORY
        GPUS[$stage]=0
        CONCURRENCY[$stage]=$CONSOLIDATE_MAX_CONCURRENT
    else
        QUEUES[$stage]=$GPU_QUEUE
        CPU_SLOTS[$stage]=$CPUS
        MEMORIES[$stage]=$MEMORY
        GPUS[$stage]=1
        CONCURRENCY[$stage]=$MAX_CONCURRENT
    fi
done
WALLTIMES[train]=$TRAIN_WALLTIME
WALLTIMES[test]=$TEST_WALLTIME

for stage in "${STAGES[@]}"; do
    queue_name "${QUEUES[$stage]}" || fail "Invalid $stage queue"
    walltime "${WALLTIMES[$stage]}" || fail "Invalid $stage walltime"
    positive "${CPU_SLOTS[$stage]}" || fail "Invalid $stage CPU count"
    memory "${MEMORIES[$stage]}" || fail "Invalid $stage memory limit"

    if [[ "$stage" == consolidate ]]; then
        [[ "${QUEUES[$stage]}" != g_* ]] || fail 'Use a CPU queue for consolidation'
        if [[ "${QUEUES[$stage]}" == s_* && "${CPU_SLOTS[$stage]}" != 1 ]]; then
            fail 'Juno serial queues require one CPU slot'
        fi
    else
        [[ "${QUEUES[$stage]}" != s_* && "${QUEUES[$stage]}" != p_* ]] ||
            fail 'Use a GPU queue for training/testing'
    fi
done

[[ "$ROOT_DIR" == /* && -d "$ROOT_DIR" ]] || fail "Invalid MLBC_ROOT_DIR: $ROOT_DIR"
[[ "$VENV_DIR" == /* && -x "$PYTHON" ]] || fail "Missing virtual environment: $VENV_DIR"
[[ -f "$JOB_DIR/run.lsf" && -f "$JOB_DIR/load_modules.sh" ]] || fail 'Missing worker or module script'
[[ -z "${MLBC_TASK_GROUP:-}" && "${MLBC_LIST_TASK_GROUPS:-0}" != 1 ]] || fail 'Unset task-group/planning overrides before submitting'

unset MLBC_TASK_GROUP MLBC_LIST_TASK_GROUPS MLBC_SUBMIT_PLAN MLBC_STAGE MLBC_PYTHON_SCRIPT MLBC_WORKFLOW

# ==========================================================
# Resolve task plans
# ==========================================================

TMP=$(mktemp -d)

trap 'rm -rf -- "$TMP"' EXIT

export MLBC_ROOT_DIR="$ROOT_DIR" EARTHML_VENV="$VENV_DIR"

declare -A COUNTS ASSIGNMENTS TASKS NAMES
declare -A PENDING SUBMIT_COUNTS PLANNED_PENDING

CAMPAIGN_NAME=

for stage in "${STAGES[@]}"; do
    script="run/${stage}.py"
    [[ -f "$SCRIPT_DIR/$script" ]] || fail "Missing entry point: $script"
    set +e

    (
        set -e
        cd "$ROOT_DIR"
        source "$JOB_DIR/load_modules.sh"
        export VIRTUAL_ENV="$VENV_DIR" PATH="$VENV_DIR/bin:$PATH"
        export PYTHONUNBUFFERED=1 PYTHONUTF8=1 PYTHONIOENCODING=utf-8 LANG=C.utf8 LC_ALL=C.utf8
        unset FORCE_COLOR
        export NO_COLOR=1
        cd "$SCRIPT_DIR"
        MLBC_LIST_TASK_GROUPS=1 \
            MLBC_SUBMIT_PLAN=1 \
            MLBC_WORKFLOW="$MODE" \
                "$PYTHON" -u "$script"
    ) > "$TMP/$stage.log" 2>&1

    rc=$?
    set -e
    printf '\n=== %s plan ===\n' "$stage"
    cat "$TMP/$stage.log"

    (( rc == 0 )) || fail "$stage planning failed (exit $rc); no jobs submitted"
    mapfile -t records < <(grep -E '^MLBC_PLAN[[:blank:]]' "$TMP/$stage.log" || true)
    mapfile -t signatures < <(grep -E '^MLBC_SIGNATURE[[:blank:]]' "$TMP/$stage.log" || true)
    mapfile -t pending_records < <(grep -E '^MLBC_PENDING[[:blank:]]' "$TMP/$stage.log" || true)

    (( ${#records[@]} == 1 &&
    ${#signatures[@]} == 1 &&
    ${#pending_records[@]} == 1 )) ||
        fail "Missing or ambiguous $stage planning records; update utils/task_planning.py"

    IFS=$'\t' read -r marker machine campaign count extra <<< "${records[0]}"
    [[ "$marker" == MLBC_PLAN && "$machine" == juno && -z "$extra" ]] || fail "Invalid plan or non-Juno machine: $machine"
    [[ "$campaign" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] && positive "$count" || fail 'Invalid campaign or group count'

    IFS=$'\t' read -r marker assignment tasks extra <<< "${signatures[0]}"
    [[ "$marker" == MLBC_SIGNATURE && "$assignment" =~ ^[0-9a-f]{64}$ && "$tasks" =~ ^[0-9a-f]{64}$ && -z "$extra" ]] || fail 'Invalid task signatures'

    IFS=$'\t' read -r marker pending extra <<< "${pending_records[0]}"
    [[ "$marker" == MLBC_PENDING && -z "$extra" ]] || fail "Invalid pending task record for $stage"
    validate_pending_indices "$pending" "$count" || fail "Invalid pending task indices for $stage: $pending"

    PLANNED_PENDING[$stage]=$pending
    if (( SUBMIT_ALL )); then
        pending=$(all_group_indices "$count")
    fi

    PENDING[$stage]=$pending
    SUBMIT_COUNTS[$stage]=$(pending_count "$pending")

    if [[ -z "$CAMPAIGN_NAME" ]]; then
        CAMPAIGN_NAME=$campaign
    fi
    [[ "$campaign" == "$CAMPAIGN_NAME" ]] || fail 'Stages select different campaigns'

    COUNTS[$stage]=$count
    ASSIGNMENTS[$stage]=$assignment
    TASKS[$stage]=$tasks

    name="MLBC_${campaign}_${stage}"
    submit_count=${SUBMIT_COUNTS[$stage]}

    if (( submit_count == 0 )); then
        NAMES[$stage]=REUSED
        continue
    fi

    if (( count > 1 )); then
        indices=$(compress_group_indices "${PENDING[$stage]}")

        cap=${CONCURRENCY[$stage]}

        if (( cap > submit_count )); then
            cap=$submit_count
        fi

        name+="[${indices}]%${cap}"
    fi

    (( ${#name} <= 255 )) || fail 'LSF job name too long'

    NAMES[$stage]=$name
done

# ==========================================================
# Validate cross-stage compatibility
# ==========================================================

first=${STAGES[0]}
for stage in "${STAGES[@]}"; do
    [[ "${TASKS[$stage]}" == "${TASKS[$first]}" ]] ||
        fail 'Stages select different scientific tasks; no jobs submitted'
done

if [[ "$MODE" == train_test && "$DEPENDENCY" == paired ]]; then

    if (( SUBMIT_COUNTS[train] > 0 &&
          SUBMIT_COUNTS[test] > 0 )); then

        if (( SUBMIT_COUNTS[train] != COUNTS[train] ||
              SUBMIT_COUNTS[test] != COUNTS[test] )) ||
           [[ "${PLANNED_PENDING[train]}" != "$(all_group_indices "${COUNTS[train]}")" ||
              "${PLANNED_PENDING[test]}" != "$(all_group_indices "${COUNTS[test]}")" ]]; then

            printf '%s\n' \
                'Sparse workflow: switching to all-training-success dependency.'

            DEPENDENCY=all

        else
            [[ "${COUNTS[train]}" == "${COUNTS[test]}" &&
               "${ASSIGNMENTS[train]}" == "${ASSIGNMENTS[test]}" ]] ||
                fail 'Paired dependencies require identical group assignments'
        fi

    fi

fi

# ==========================================================
# Display submission plan
# ==========================================================

printf '\nCampaign: %s\nWorkflow: %s\nDependency: %s\n' \
    "$CAMPAIGN_NAME" "$MODE" "$DEPENDENCY"
printf 'Max concurrent GPU jobs per array: %s\n' "$MAX_CONCURRENT"
printf 'Max concurrent consolidation jobs: %s\n' "$CONSOLIDATE_MAX_CONCURRENT"

TOTAL_SUBMIT=0
for stage in "${STAGES[@]}"; do
    count=${COUNTS[$stage]}
    submit_count=${SUBMIT_COUNTS[$stage]}
    reused=$((count - submit_count))
    TOTAL_SUBMIT=$((TOTAL_SUBMIT + submit_count))
    printf '%-12s total=%s reused=%s submit=%s queue=%s walltime=%s cpus=%s memory=%s gpu=%s name=%s\n' \
        "$stage" "$count" "$reused" "$submit_count" \
        "${QUEUES[$stage]}" "${WALLTIMES[$stage]}" "${CPU_SLOTS[$stage]}" \
        "${MEMORIES[$stage]}" "${GPUS[$stage]}" "${NAMES[$stage]}"
done
printf '\nTotal scheduler jobs required: %d\n' "$TOTAL_SUBMIT"

if [[ "$MODE" == train_test && "$DEPENDENCY" == paired ]]; then
    printf 'Paired arrays may overlap; the concurrency cap is not workflow-wide.\n'
fi
if (( DRY_RUN )); then
    printf '\nDry run: no jobs submitted or submission log directories created.\n'
    exit 0
fi

if (( TOTAL_SUBMIT == 0 )); then
    printf '\nAll requested stages are already complete. No jobs submitted.\n'
    exit 0
fi

command -v bsub >/dev/null || fail 'bsub not available'

# ==========================================================
# Prepare workflow logs
# ==========================================================

mkdir -p "$ROOT_DIR/logs/$CAMPAIGN_NAME"

WORKFLOW_LOG=$(mktemp -d "$ROOT_DIR/logs/$CAMPAIGN_NAME/$(date +%Y%m%d-%H%M%S)_${MODE}_XXXXXX")

cp "$JOB_DIR/run.lsf" "$WORKFLOW_LOG/run.lsf"

SUBMISSION_LOG="$WORKFLOW_LOG/submission.log"
{
    printf 'Submission: %s\nHost: %s\nCampaign: %s\nWorkflow: %s\nDependency: %s\nPython: %s\n' "$(date -Is)" "$(hostname)" "$CAMPAIGN_NAME" "$MODE" "$DEPENDENCY" "$PYTHON"
    for repo in "$EARTHML_DIR" "$SCRIPT_DIR" "$JOB_DIR"; do
        printf '\nGit repository: %s\n' "$repo"
        git -C "$repo" rev-parse HEAD
        git -C "$repo" status --short
    done
} > "$SUBMISSION_LOG" 2>&1

printf '\nWorkflow logs: %s\n' "$WORKFLOW_LOG"

for stage in "${STAGES[@]}"; do
    mkdir -p "$WORKFLOW_LOG/$stage"
    cp "$TMP/$stage.log" "$WORKFLOW_LOG/$stage/plan.log"
    printf '%s\n' "${PENDING[$stage]}" > "$WORKFLOW_LOG/$stage/submitted_indices"
done

printf 'stage\tjob_id\tdependency\n' > "$WORKFLOW_LOG/jobs.tsv"

export MLBC_CAMPAIGN_NAME="$CAMPAIGN_NAME"

# ==========================================================
# Submit stages
# ==========================================================

declare -A IDS
all_success() {
    local upstream=$1
    if (( COUNTS[$upstream] > 1 )); then
        printf 'numdone(%s, *)' "${IDS[$upstream]}"
    else
        printf 'done(%s)' "${IDS[$upstream]}"
    fi
}

stage_dependency() {
    case "$1" in

        test)
            if [[ -n "${IDS[train]:-}" ]]; then

                if [[ "$DEPENDENCY" == paired ]] &&
                    (( COUNTS[train] > 1 )); then

                    printf 'done(%s[*])' "${IDS[train]}"

                else
                    all_success train
                fi

            fi
            ;;

        consolidate)
            if [[ -n "${IDS[test]:-}" ]]; then
                all_success test

            elif [[ -n "${IDS[train]:-}" ]]; then
                all_success train
            fi
            ;;

    esac

    return 0
}

for stage in "${STAGES[@]}"; do
    if (( SUBMIT_COUNTS[$stage] == 0 )); then
        printf '\nStage: %s | all groups reused; no submission\n' "$stage" | tee -a "$SUBMISSION_LOG"
        continue
    fi
    dep=$(stage_dependency "$stage")
    LOG_DIR="$WORKFLOW_LOG/$stage"
    export MLBC_PYTHON_SCRIPT="run/${stage}.py"
    export MLBC_LOG_DIR="$LOG_DIR"

    args=(
        -env all
        -J "${NAMES[$stage]}"
        -q "${QUEUES[$stage]}"
        -W "${WALLTIMES[$stage]}"
        -n "${CPU_SLOTS[$stage]}"
        -M "${MEMORIES[$stage]}"
        -R 'span[hosts=1]'
        -o "$LOG_DIR/lsf_%J_%I.out"
    )
    if (( GPUS[$stage] > 0 )); then
        args+=(-gpu "num=${GPUS[$stage]}")
    fi
    if [[ -n "$dep" ]]; then
        args+=(-w "$dep")
    fi

    {
        printf '\nStage: %s\nCommand: bsub' "$stage"
        printf ' %q' "${args[@]}"
        printf ' < %q\n' "$WORKFLOW_LOG/run.lsf"
    } | tee -a "$SUBMISSION_LOG"

    if output=$(LC_ALL=C bsub "${args[@]}" < "$WORKFLOW_LOG/run.lsf" 2>&1); then
        printf '%s\n' "$output" | tee -a "$SUBMISSION_LOG"
    else
        rc=$?
        printf '%s\n' "$output" | tee -a "$SUBMISSION_LOG" >&2
        printf 'Submission of %s failed (exit %s). Earlier jobs may still be active; no later stages submitted.\n' "$stage" "$rc" | tee -a "$SUBMISSION_LOG" >&2
        cat "$WORKFLOW_LOG/jobs.tsv" >&2
        printf 'Logs: %s\n' "$WORKFLOW_LOG" >&2
        exit "$rc"
    fi

    if [[ "$output" =~ Job[[:space:]]+\<([1-9][0-9]*)\> ]]; then
        IDS[$stage]=${BASH_REMATCH[1]}
    else
        printf 'bsub succeeded but job ID is unknown. Check bjobs before resubmitting; no later stages submitted.\n' | tee -a "$SUBMISSION_LOG" >&2
        exit 1
    fi

    printf '%s\n' "${IDS[$stage]}" > "$LOG_DIR/job_id"
    printf '%s\t%s\t%s\n' "$stage" "${IDS[$stage]}" "$dep" >> "$WORKFLOW_LOG/jobs.tsv"
    printf 'Status: bjobs -a %s\n' "${IDS[$stage]}"
    suffix=
    if (( COUNTS[$stage] > 1 )); then
        first_index=${PENDING[$stage]%%,*}
        suffix="_$first_index"
    fi
    printf 'Live log: tail -F %q\n' "$LOG_DIR/job_${IDS[$stage]}${suffix}.log"
done

printf '\nWorkflow submitted:\n'

cat "$WORKFLOW_LOG/jobs.tsv"

printf 'All logs: %s\nKeep scientific settings, grouping and code unchanged until all jobs finish.\n' "$WORKFLOW_LOG"
