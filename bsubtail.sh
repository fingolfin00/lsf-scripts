#!/bin/bash

# Launch and monitor LSF jobs
# Ctrl+C: cancel job
# Ctrl+Z: detach from monitoring

if [[ $# -ne 1 ]]; then
    echo "Usage: $(basename "$0") <submission_script>"
    exit 1
fi

ROOT_DIR="/work/cmcc/jd19424/ML/MLBC"
LOG_DIR="$ROOT_DIR/logs"

output=$(bsub < "$1") || exit 1
echo "$output"

job_id=$(echo "$output" | awk -F '[<>]' '{print $2}')
[[ "$job_id" =~ ^[0-9]+$ ]] || exit 1

log_file="$LOG_DIR/job_${job_id}.log"
tail_pid=""

cleanup() {
    if [[ -n "$tail_pid" ]]; then
        kill "$tail_pid" 2>/dev/null
        wait "$tail_pid" 2>/dev/null
    fi
}

cancel_job() {
    echo
    echo "Cancelling job $job_id..."
    bkill "$job_id"
    exit 130
}

detach_job() {
    echo
    echo "Detached from job $job_id."
    echo "Job remains running."
    echo "Resume monitoring with:"
    echo "  tail -F $log_file"
    exit 0
}

trap cleanup EXIT
trap cancel_job INT
trap detach_job TSTP

echo "Ctrl+C: cancel job | Ctrl+Z: detach"

tail -n +1 -F "$log_file" &
tail_pid=$!

while true; do
    status=$(bjobs -a -noheader -o stat "$job_id" 2>/dev/null)

    case "$status" in
        DONE|EXIT|ZOMBI)
            sleep 2
            echo "Job $job_id finished with status: $status"
            [[ "$status" == "DONE" ]]
            exit $?
            ;;
    esac

    sleep 2
done