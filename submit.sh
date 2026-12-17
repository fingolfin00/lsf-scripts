#!/bin/bash
# Submit an EarthML campaign workflow. No dependency synchronization in jobs.
set -e
set -o pipefail

ROOT_DIR="${MLBC_ROOT_DIR:-/work/cmcc/jd19424/ML/MLBC}"
JOB_DIR="$ROOT_DIR/jobs"
SCRIPT_DIR="$ROOT_DIR/scripts"
EARTHML_DIR="$ROOT_DIR/earthML"
VENV_DIR="${EARTHML_VENV:-$ROOT_DIR/.venv}"
PYTHON="$VENV_DIR/bin/python"

# Defaults (explicit command-line arguments override presets)
MODE=train_test
PRESET=short
MAX_CONCURRENT="${MLBC_MAX_CONCURRENT:-2}"
DEPENDENCY=paired
CONSOLIDATE_QUEUE=s_medium
CONSOLIDATE_WALLTIME=01:00
CONSOLIDATE_CPUS=1
CONSOLIDATE_MEMORY=128G
QUEUE_OVERRIDE= WALLTIME_OVERRIDE= CPUS_OVERRIDE= MEMORY_OVERRIDE=
TRAIN_WALLTIME_OVERRIDE= TEST_WALLTIME_OVERRIDE=
DRY_RUN=0

usage() {
    cat <<'USAGE'
Usage: ./submit.sh [train|test|train_test|test_only|consolidate] [options]
Default workflow: train_test. Default GPU preset: --short.
  --short | --medium | --long
  --queue QUEUE                GPU queue override (both stages)
  --walltime HH:MM             GPU walltime override (both stages)
  --train-walltime HH:MM       training-specific override
  --test-walltime HH:MM        testing-specific override
  --cpus N                     CPU slots per GPU job
  --memory SIZE                memory limit per GPU job (e.g. 128G)
  --max-concurrent N           maximum running elements PER ARRAY
  --dependency paired|all      training-to-testing dependency
  --consolidate-queue QUEUE    default s_medium
  --consolidate-walltime HH:MM default 01:00
  --consolidate-cpus N         default 1 (s_* queues require one core)
  --consolidate-memory SIZE    default 128G
  --dry-run                   plan only; no scheduler submissions/log folders
  -h | --help
Environment: MLBC_ROOT_DIR, EARTHML_VENV, MLBC_MAX_CONCURRENT (legacy).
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
        --dry-run) DRY_RUN=1; shift ;;
        -h|--help) usage; exit 0 ;;
        --queue|--walltime|--cpus|--memory|--train-walltime|--test-walltime|--max-concurrent|--dependency|--consolidate-queue|--consolidate-walltime|--consolidate-cpus|--consolidate-memory)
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
                --consolidate-queue) CONSOLIDATE_QUEUE=$2 ;;
                --consolidate-walltime) CONSOLIDATE_WALLTIME=$2 ;;
                --consolidate-cpus) CONSOLIDATE_CPUS=$2 ;;
                --consolidate-memory) CONSOLIDATE_MEMORY=$2 ;;
            esac
            shift 2 ;;
        *) fail "Unknown argument: $1 (see --help)" ;;
    esac
done

# Preserve the old explicit entry-point override only when unambiguous
if [[ -n "${MLBC_PYTHON_SCRIPT:-}" ]]; then
    case "$MLBC_PYTHON_SCRIPT" in
        run/train.py) legacy_mode=train ;;
        run/test.py|run/inference.py) legacy_mode=test_only ;;
        *) fail "Unsupported legacy MLBC_PYTHON_SCRIPT: $MLBC_PYTHON_SCRIPT" ;;
    esac
    if (( mode_seen )) && [[ "$MODE" != "$legacy_mode" ]]; then
        fail 'Unset MLBC_PYTHON_SCRIPT when choosing a workflow explicitly'
    fi
    MODE=$legacy_mode
fi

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

positive() { [[ "$1" =~ ^[1-9][0-9]{0,5}$ ]]; }
queue_name() { [[ "$1" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]]; }
walltime() { [[ "$1" =~ ^[0-9]{1,4}:[0-5][0-9]$ && "$1" =~ [1-9] ]]; }
memory() { [[ "$1" =~ ^[1-9][0-9]{0,8}[MG]$ ]]; }
positive "$MAX_CONCURRENT" || fail 'Invalid concurrency limit'

[[ "$DEPENDENCY" == paired || "$DEPENDENCY" == all ]] || fail 'Dependency must be paired or all'

for stage in "${STAGES[@]}"; do
    if [[ "$stage" == consolidate ]]; then
        queue_name "$CONSOLIDATE_QUEUE" && walltime "$CONSOLIDATE_WALLTIME" && positive "$CONSOLIDATE_CPUS" && memory "$CONSOLIDATE_MEMORY" || fail 'Invalid consolidation resources'
        if [[ "$CONSOLIDATE_QUEUE" == s_* && "$CONSOLIDATE_CPUS" != 1 ]]; then
            fail 'Juno serial queues require one CPU slot'
        fi
        [[ "$CONSOLIDATE_QUEUE" != g_* ]] || fail 'Use a CPU queue for consolidation'
    else
        queue_name "$GPU_QUEUE" && positive "$CPUS" && memory "$MEMORY" || fail 'Invalid GPU resources'
        [[ "$GPU_QUEUE" != s_* ]] || fail 'Use a GPU queue for training/testing'
        if [[ "$stage" == train ]]; then walltime "$TRAIN_WALLTIME" || fail 'Invalid training walltime'; else walltime "$TEST_WALLTIME" || fail 'Invalid testing walltime'; fi
    fi
done

[[ "$ROOT_DIR" == /* && -d "$ROOT_DIR" ]] || fail "Invalid MLBC_ROOT_DIR: $ROOT_DIR"
[[ "$VENV_DIR" == /* && -x "$PYTHON" ]] || fail "Missing virtual environment: $VENV_DIR"
[[ -f "$JOB_DIR/run.lsf" && -f "$JOB_DIR/load_modules.sh" ]] || fail 'Missing worker or module script'
[[ -z "${MLBC_TASK_GROUP:-}" && "${MLBC_LIST_TASK_GROUPS:-0}" != 1 ]] || fail 'Unset task-group/planning overrides before submitting'

unset MLBC_TASK_GROUP MLBC_LIST_TASK_GROUPS MLBC_SUBMIT_PLAN MLBC_STAGE MLBC_PYTHON_SCRIPT

# Resolve every stage before any submission. Do not inspect training outputs here
TMP=$(mktemp -d)
trap 'rm -rf -- "$TMP"' EXIT
export MLBC_ROOT_DIR="$ROOT_DIR" EARTHML_VENV="$VENV_DIR"
declare -A COUNTS ASSIGNMENTS TASKS NAMES SCRIPTS
CAMPAIGN_NAME=

for stage in "${STAGES[@]}"; do
    if [[ "$stage" == train ]]; then script=run/train.py; else script=run/test.py; fi
    SCRIPTS[$stage]=$script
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
        MLBC_STAGE="$stage" MLBC_LIST_TASK_GROUPS=1 MLBC_SUBMIT_PLAN=1 "$PYTHON" -u "$script"
    ) > "$TMP/$stage.log" 2>&1

    rc=$?
    set -e
    printf '\n=== %s plan ===\n' "$stage"
    cat "$TMP/$stage.log"

    (( rc == 0 )) || fail "$stage planning failed (exit $rc); no jobs submitted"
    mapfile -t records < <(grep -E '^MLBC_PLAN[[:blank:]]' "$TMP/$stage.log" || true)
    mapfile -t signatures < <(grep -E '^MLBC_SIGNATURE[[:blank:]]' "$TMP/$stage.log" || true)

    (( ${#records[@]} == 1 && ${#signatures[@]} == 1 )) || fail "Missing or ambiguous $stage planning records; update utils/task_planning.py"
    IFS=$'\t' read -r marker machine campaign count extra <<< "${records[0]}"

    [[ "$marker" == MLBC_PLAN && "$machine" == juno && -z "$extra" ]] || fail "Invalid plan or non-Juno machine: $machine"
    [[ "$campaign" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] && positive "$count" || fail 'Invalid campaign or group count'
    IFS=$'\t' read -r marker assignment tasks extra <<< "${signatures[0]}"

    [[ "$marker" == MLBC_SIGNATURE && "$assignment" =~ ^[0-9a-f]{64}$ && "$tasks" =~ ^[0-9a-f]{64}$ && -z "$extra" ]] || fail 'Invalid task signatures'

    if [[ -z "$CAMPAIGN_NAME" ]]; then CAMPAIGN_NAME=$campaign; fi
    [[ "$campaign" == "$CAMPAIGN_NAME" ]] || fail 'Stages select different campaigns'

    COUNTS[$stage]=$count; ASSIGNMENTS[$stage]=$assignment; TASKS[$stage]=$tasks
    name="MLBC_${campaign}_${stage}"

    if [[ "$stage" == consolidate ]]; then
        [[ "$count" == 1 ]] || fail 'Consolidation must have one group'
    elif (( count > 1 )); then
        cap=$MAX_CONCURRENT; if (( cap > count )); then cap=$count; fi
        name+="[1-${count}]%${cap}"
    fi
    (( ${#name} <= 255 )) || fail 'LSF job name too long'
    NAMES[$stage]=$name
done

first=${STAGES[0]}
for stage in "${STAGES[@]}"; do
    [[ "${TASKS[$stage]}" == "${TASKS[$first]}" ]] || fail 'Stages select different scientific tasks; no jobs submitted'
done

if [[ "$MODE" == train_test && "$DEPENDENCY" == paired ]]; then
    [[ "${COUNTS[train]}" == "${COUNTS[test]}" && "${ASSIGNMENTS[train]}" == "${ASSIGNMENTS[test]}" ]] || fail 'Paired dependencies require identical group assignments; use --dependency all only if intentional'
fi

printf '\nCampaign: %s\nWorkflow: %s\nDependency: %s\nMax concurrent per array: %s\n' "$CAMPAIGN_NAME" "$MODE" "$DEPENDENCY" "$MAX_CONCURRENT"
for stage in "${STAGES[@]}"; do
    case "$stage" in
        train) q=$GPU_QUEUE; w=$TRAIN_WALLTIME; n=$CPUS; m=$MEMORY; g=1 ;;
        test) q=$GPU_QUEUE; w=$TEST_WALLTIME; n=$CPUS; m=$MEMORY; g=1 ;;
        consolidate) q=$CONSOLIDATE_QUEUE; w=$CONSOLIDATE_WALLTIME; n=$CONSOLIDATE_CPUS; m=$CONSOLIDATE_MEMORY; g=0 ;;
    esac
    printf '%-12s groups=%s queue=%s walltime=%s cpus=%s memory=%s gpu=%s name=%s\n' "$stage" "${COUNTS[$stage]}" "$q" "$w" "$n" "$m" "$g" "${NAMES[$stage]}"
done

if [[ "$MODE" == train_test && "$DEPENDENCY" == paired ]]; then printf 'Paired arrays may overlap; the concurrency cap is not workflow-wide.\n'; fi
if (( DRY_RUN )); then printf '\nDry run: no jobs submitted or submission log directories created.\n'; exit 0; fi

command -v bsub >/dev/null || fail 'bsub not available'

# Reserve shared log folder before submission; workers may start immediately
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
done

printf 'stage\tjob_id\tdependency\n' > "$WORKFLOW_LOG/jobs.tsv"

export MLBC_CAMPAIGN_NAME="$CAMPAIGN_NAME"

declare -A IDS
all_success() {
    local upstream=$1
    if (( COUNTS[$upstream] > 1 )); then printf 'numdone(%s, *)' "${IDS[$upstream]}"; else printf 'done(%s)' "${IDS[$upstream]}"; fi
}

for stage in "${STAGES[@]}"; do
    dep=
    case "$stage" in
        train) q=$GPU_QUEUE; w=$TRAIN_WALLTIME; n=$CPUS; m=$MEMORY ;;
        test)
            q=$GPU_QUEUE; w=$TEST_WALLTIME; n=$CPUS; m=$MEMORY
            if [[ "$MODE" == train_test ]]; then
                if [[ "$DEPENDENCY" == paired ]] && (( COUNTS[train] > 1 )); then dep="done(${IDS[train]}[*])"; else dep=$(all_success train); fi
            fi ;;
        consolidate)
            q=$CONSOLIDATE_QUEUE; w=$CONSOLIDATE_WALLTIME; n=$CONSOLIDATE_CPUS; m=$CONSOLIDATE_MEMORY
            if [[ "$MODE" != consolidate ]]; then dep=$(all_success test); fi ;;
    esac

    LOG_DIR="$WORKFLOW_LOG/$stage"
    export MLBC_STAGE="$stage" MLBC_PYTHON_SCRIPT="${SCRIPTS[$stage]}" MLBC_LOG_DIR="$LOG_DIR"
    args=(-env all -J "${NAMES[$stage]}" -q "$q" -W "$w" -n "$n" -M "$m" -R 'span[hosts=1]' -o "$LOG_DIR/lsf_%J_%I.out")
    if [[ "$stage" != consolidate ]]; then args+=(-gpu 'num=1'); fi

    if [[ -n "$dep" ]]; then args+=(-w "$dep"); fi
    {
        printf '\nStage: %s\nCommand: bsub' "$stage"; printf ' %q' "${args[@]}"; printf ' < %q\n' "$WORKFLOW_LOG/run.lsf"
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
    suffix=; if (( COUNTS[$stage] > 1 )); then suffix=_1; fi
    printf 'Live log: tail -F %q\n' "$LOG_DIR/job_${IDS[$stage]}${suffix}.ansi"
done

printf '\nWorkflow submitted:\n'

cat "$WORKFLOW_LOG/jobs.tsv"

printf 'All logs: %s\nKeep scientific settings, grouping and code unchanged until all jobs finish.\n' "$WORKFLOW_LOG"
