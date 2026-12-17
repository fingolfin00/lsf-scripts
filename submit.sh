#!/bin/bash

# Submit the selected EarthML campaign as one job or an LSF job array.
# All elements of a submission share a campaign-specific log directory.
set -e
set -o pipefail

# ==========================================================
# Submission configuration
# ==========================================================

PYTHON_SCRIPT="${MLBC_PYTHON_SCRIPT:-run/train.py}"
MAX_CONCURRENT="${MLBC_MAX_CONCURRENT:-2}"

ROOT_DIR="${MLBC_ROOT_DIR:-/work/cmcc/jd19424/ML/MLBC}"
JOB_DIR="$ROOT_DIR/jobs"
SCRIPT_DIR="$ROOT_DIR/scripts"
EARTHML_DIR="$ROOT_DIR/earthML"
VENV_DIR="${EARTHML_VENV:-$ROOT_DIR/.venv}"
PYTHON="$VENV_DIR/bin/python"

usage() {
    cat <<'USAGE'
Usage: ./submit.sh [--dry-run]

Select the campaign, machine, PARALLEL_BY and execution options in
scripts/run/train.py (or run/inference.py). LSF resources stay in run.lsf.

Optional environment overrides:
  MLBC_PYTHON_SCRIPT=run/inference.py  standard inference instead of training
  MLBC_MAX_CONCURRENT=6               maximum simultaneously running elements
  MLBC_ROOT_DIR=/absolute/path        MLBC project root
  EARTHML_VENV=/absolute/path         prepared Python virtual environment

--dry-run prints the plan and job name without calling bsub or making log folders.
USAGE
}

fail() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

DRY_RUN=0
case "${1:-}" in
    "") ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 1 ;;
esac
[[ $# -eq 0 ]] || fail "Unexpected arguments: $*"

case "$PYTHON_SCRIPT" in
    run/train.py) STAGE="train" ;;
    run/inference.py) STAGE="infer" ;;
    *) fail "Unsupported entry point: $PYTHON_SCRIPT" ;;
esac
[[ "$MAX_CONCURRENT" =~ ^[1-9][0-9]{0,5}$ ]] || fail "MLBC_MAX_CONCURRENT must be a positive integer (up to 999999)"
[[ "$ROOT_DIR" == /* && -d "$ROOT_DIR" ]] || fail "Expected an existing absolute MLBC_ROOT_DIR: $ROOT_DIR"
[[ "$VENV_DIR" == /* && -x "$PYTHON" ]] || fail "Expected an existing absolute virtual environment: $VENV_DIR"
[[ -f "$JOB_DIR/run.lsf" && -f "$JOB_DIR/load_modules.sh" ]] || fail "Missing run.lsf or load_modules.sh in $JOB_DIR"
[[ -f "$SCRIPT_DIR/$PYTHON_SCRIPT" ]] || fail "Python entry point not found: $SCRIPT_DIR/$PYTHON_SCRIPT"
[[ -z "${MLBC_TASK_GROUP:-}" ]] || fail "Unset MLBC_TASK_GROUP to submit the full campaign"
[[ "${MLBC_LIST_TASK_GROUPS:-0}" != 1 ]] || fail "Unset MLBC_LIST_TASK_GROUPS; use ./submit.sh --dry-run for planning"
unset MLBC_TASK_GROUP MLBC_LIST_TASK_GROUPS MLBC_SUBMIT_PLAN

# ==========================================================
# Discover task groups using the actual Python entry point
# ==========================================================

PLAN_TMP=$(mktemp)
trap 'rm -f -- "$PLAN_TMP"' EXIT

# The submission host needs the same modules and Python as the workers.
# Do not sync the shared environment, load forecast data, or train here.
# Run planning in a subshell so planning flags never reach bsub.
set +e
(
    set -e
    cd "$ROOT_DIR"
    source "$JOB_DIR/load_modules.sh"
    export VIRTUAL_ENV="$VENV_DIR"
    export PATH="$VENV_DIR/bin:$PATH"
    export PYTHONUNBUFFERED=1 PYTHONUTF8=1 PYTHONIOENCODING=utf-8
    export LANG=C.utf8 LC_ALL=C.utf8
    unset FORCE_COLOR
    export NO_COLOR=1
    cd "$SCRIPT_DIR"
    MLBC_LIST_TASK_GROUPS=1 MLBC_SUBMIT_PLAN=1 "$PYTHON" -u "$PYTHON_SCRIPT"
) > "$PLAN_TMP" 2>&1
PLAN_RC=$?
set -e
cat "$PLAN_TMP"
[[ "$PLAN_RC" -eq 0 ]] || fail "Planning failed (exit $PLAN_RC); no jobs submitted"

# Parse only the machine-readable record, not Rich's human-readable logs.
mapfile -t PLAN_RECORDS < <(grep -F $'MLBC_PLAN\t' "$PLAN_TMP" | grep '^MLBC_PLAN' || true)
[[ ${#PLAN_RECORDS[@]} -eq 1 ]] || fail "Expected exactly one MLBC_PLAN record; apply the earthml-scripts planning patch"
IFS=$'\t' read -r MARKER MACHINE_NAME CAMPAIGN_NAME GROUP_COUNT EXTRA <<< "${PLAN_RECORDS[0]}"
[[ "$MARKER" == MLBC_PLAN && -z "$EXTRA" ]] || fail "Invalid planning record"
[[ "$MACHINE_NAME" == juno ]] || fail "Select machines.juno.MACHINE in $PYTHON_SCRIPT (got $MACHINE_NAME)"
[[ "$CAMPAIGN_NAME" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] || fail "Invalid campaign directory name: $CAMPAIGN_NAME"
[[ "$GROUP_COUNT" =~ ^[1-9][0-9]{0,5}$ ]] || fail "Invalid task group count: $GROUP_COUNT"

CONCURRENCY="$MAX_CONCURRENT"
if (( CONCURRENCY > GROUP_COUNT )); then
    CONCURRENCY="$GROUP_COUNT"
fi
JOB_NAME="MLBC_${CAMPAIGN_NAME}_${STAGE}"
if (( GROUP_COUNT > 1 )); then
    JOB_NAME="${JOB_NAME}[1-${GROUP_COUNT}]%${CONCURRENCY}"
fi

printf '\nCampaign:           %s\n' "$CAMPAIGN_NAME"
printf 'Stage:              %s\n' "$STAGE"
printf 'Task groups:        %s\n' "$GROUP_COUNT"
printf 'Max concurrent:     %s\n' "$CONCURRENCY"
printf 'LSF job name:       %s\n' "$JOB_NAME"

if (( DRY_RUN )); then
    printf '\nDry run: no jobs submitted and no submission log directory created.\n'
    printf 'Log destination: %s/logs/%s/<timestamp>_%s_<unique-id>/\n' "$ROOT_DIR" "$CAMPAIGN_NAME" "$STAGE"
    exit 0
fi

command -v bsub >/dev/null || fail "bsub is not available on this host"

# ==========================================================
# Submission logging
# ==========================================================

# The job ID is not yet available. Allocate a unique folder BEFORE bsub
# so even an immediately-starting array element gets the correct path.
CAMPAIGN_LOG_DIR="$ROOT_DIR/logs/$CAMPAIGN_NAME"
mkdir -p "$CAMPAIGN_LOG_DIR"
TIMESTAMP=$(date +%Y%m%d-%H%M%S)
LOG_DIR=$(mktemp -d "$CAMPAIGN_LOG_DIR/${TIMESTAMP}_${STAGE}_XXXXXX")
cp "$PLAN_TMP" "$LOG_DIR/plan.log"
cp "$JOB_DIR/run.lsf" "$LOG_DIR/run.lsf"

# All array elements inherit these values. The worker keeps the old flat
# log directory when invoked directly with bsub or bsubtail instead.
export MLBC_ROOT_DIR="$ROOT_DIR"
export EARTHML_VENV="$VENV_DIR"
export MLBC_PYTHON_SCRIPT="$PYTHON_SCRIPT"
export MLBC_LOG_DIR="$LOG_DIR"
export MLBC_CAMPAIGN_NAME="$CAMPAIGN_NAME"

printf '\nLogs: %s\n' "$LOG_DIR"
SUBMISSION_LOG="$LOG_DIR/submission.log"
BSUB_ARGS=(-env all -J "$JOB_NAME" -o "$LOG_DIR/lsf_%J_%I.out")

{
    printf 'Submission time: %s\n' "$(date -Is)"
    printf 'Host: %s\n' "$(hostname)"
    printf 'Machine: %s\nCampaign: %s\nStage: %s\n' "$MACHINE_NAME" "$CAMPAIGN_NAME" "$STAGE"
    printf 'Python: %s\nEntry point: %s\n' "$PYTHON" "$PYTHON_SCRIPT"
    printf 'Task groups: %s\nMaximum concurrent: %s\n' "$GROUP_COUNT" "$CONCURRENCY"
    printf 'Job name: %s\nLog directory: %s\n' "$JOB_NAME" "$LOG_DIR"
    printf 'Command: bsub'; printf ' %q' "${BSUB_ARGS[@]}"; printf ' < %q\n' "$LOG_DIR/run.lsf"
    for repo in "$EARTHML_DIR" "$SCRIPT_DIR" "$JOB_DIR"; do
        printf '\nGit repository: %s\n' "$repo"
        git -C "$repo" rev-parse HEAD || fail "Cannot read Git revision: $repo"
        git -C "$repo" status --short || fail "Cannot read Git status: $repo"
    done
} > "$SUBMISSION_LOG" 2>&1
printf 'Submitting campaign...\n'
if BSUB_OUTPUT=$(LC_ALL=C bsub "${BSUB_ARGS[@]}" < "$LOG_DIR/run.lsf" 2>&1); then
    printf '%s\n' "$BSUB_OUTPUT" | tee -a "$SUBMISSION_LOG"
else
    BSUB_RC=$?
    printf '%s\n' "$BSUB_OUTPUT" | tee -a "$SUBMISSION_LOG" >&2
    printf 'bsub exit code: %s\n' "$BSUB_RC" >> "$SUBMISSION_LOG"
    printf 'Submission failed; diagnostics preserved in %s\n' "$LOG_DIR" >&2
    exit "$BSUB_RC"
fi

if [[ "$BSUB_OUTPUT" =~ Job[[:space:]]+\<([1-9][0-9]*)\> ]]; then
    JOB_ID="${BASH_REMATCH[1]}"
else
    printf 'bsub succeeded, but its job ID could not be parsed. Check bjobs before resubmitting.\n' | tee -a "$SUBMISSION_LOG" >&2
    exit 1
fi
printf '%s\n' "$JOB_ID" > "$LOG_DIR/job_id"
printf 'Job ID: %s\n' "$JOB_ID" >> "$SUBMISSION_LOG"

printf '\nJob ID: %s\n' "$JOB_ID"
printf 'Status: bjobs -a %s\n' "$JOB_ID"
if (( GROUP_COUNT > 1 )); then
    printf 'First element log: tail -F %q\n' "$LOG_DIR/job_${JOB_ID}_1.ansi"
else
    printf 'Live log: tail -F %q\n' "$LOG_DIR/job_${JOB_ID}.ansi"
fi
printf 'All logs: %s\n' "$LOG_DIR"
printf 'Keep campaign, grouping, and code unchanged until all jobs have finished.\n'
