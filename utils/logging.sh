#!/bin/bash

# ==========================================================
# Terminal colors
# ==========================================================

init_colors() {
    RESET='' BOLD='' DIM='' GREEN='' CYAN='' BLUE='' YELLOW='' RED='' MAGENTA='' GRAY=''

    if [[ -t 1 && -z "${NO_COLOR:-}" && "${TERM:-}" != dumb ]]; then
        RESET=$'\033[0m'
        BOLD=$'\033[1m'
        DIM=$'\033[2m'
        GREEN=$'\033[32m'
        CYAN=$'\033[36m'
        BLUE=$'\033[34m'
        YELLOW=$'\033[33m'
        RED=$'\033[31m'
        MAGENTA=$'\033[35m'
        GRAY=$'\033[90m'
    fi
}

status_color() {
    case "$1" in
        DONE) printf '%s' "$GREEN" ;;
        REUSED) printf '%s' "$CYAN" ;;
        RUN) printf '%s' "$BLUE" ;;
        PEND|WAIT|PROV) printf '%s' "$YELLOW" ;;
        EXIT|BLOCKED) printf '%s' "$RED" ;;
        SUSP|PSUSP|USUSP|SSUSP) printf '%s' "$MAGENTA" ;;
        *) printf '%s' "$GRAY" ;;
    esac
}

print_status() {
    local status=$1 width=${2:-12}
    printf '%s%-*s%s' "$(status_color "$status")" "$width" "$status" "$RESET"
}

print_count() {
    local status=$1 count=$2 width=${3:-6} color
    if (( count == 0 )); then
        color=$DIM
    else
        color=$(status_color "$status")
    fi
    printf '%s%*d%s' "$color" "$width" "$count" "$RESET"
}

# ==========================================================
# Progress visualization
# ==========================================================

print_progress() {
    local label=$1 completed=$2 running=$3 total=$4 width=${5:-24}
    local filled active i

    (( total > 0 )) || return 0
    filled=$((width * completed / total))
    active=$((width * (completed + running) / total - filled))

    printf '%-12s [' "$label"
    printf '%s' "$GREEN"
    for ((i=0; i<filled; i++)); do printf '='; done
    printf '%s%s' "$RESET" "$BLUE"
    for ((i=0; i<active; i++)); do printf '+'; done
    printf '%s%s' "$RESET" "$DIM"
    for ((i=filled+active; i<width; i++)); do printf '-'; done
    printf '%s] %3d%% (%d/%d)\n' "$RESET" "$((100 * completed / total))" "$completed" "$total"
}

# ==========================================================
# Log visualization
# ==========================================================

colorize_log() {
    if [[ ! -t 1 || -n "${NO_COLOR:-}" || "${TERM:-}" == dumb ]]; then
        cat
        return
    fi

    awk '
        BEGIN {
            reset = "\033[0m"
            bold = "\033[1m"
            gray = "\033[90m"
            cyan = "\033[36m"
            green = "\033[32m"
            blue = "\033[34m"
            yellow = "\033[33m"
            red = "\033[31m"
            magenta = "\033[35m"
        }

        function paint(s, pattern, color) {
            if (match(s, pattern)) {
                return substr(s, 1, RSTART-1) color substr(s, RSTART, RLENGTH) reset substr(s, RSTART+RLENGTH)
            }
            return s
        }

        /^[0-9-]+ [0-9:]+ \| [A-Z]+ *\|/ {
            # Split only the structured prefix; retain pipes in the message.
            match($0, /^[0-9-]+ [0-9:]+ \| [A-Z]+ *\| [^|]+\| /)
            if (RLENGTH > 0) {
                prefix = substr($0, 1, RLENGTH)
                msg = substr($0, RLENGTH+1)
                split(prefix, fields, / \| /)
                level = fields[2]
                color = cyan
                if (level ~ /^DEBUG/) color = magenta
                else if (level ~ /^WARNING/) color = yellow
                else if (level ~ /^(ERROR|CRITICAL)/) color = red

                if (msg ~ /^Epoch [0-9]/) {
                    msg = paint(msg, /^Epoch [0-9]+\/[0-9]+/, bold)
                    msg = paint(msg, /train=[^ |]+/, green)
                    msg = paint(msg, /val=[^ |]+/, blue)
                    if (match(msg, /lr=[^ |]+/)) {
                        lr = substr(msg, RSTART, RLENGTH)
                        lr_color = cyan
                        if (previous_lr != "" && lr != previous_lr) lr_color = yellow
                        previous_lr = lr
                        msg = paint(msg, /lr=[^ |]+/, lr_color)
                    }
                } else if (msg ~ /^Starting experiment/) {
                    previous_lr = ""
                    msg = bold cyan msg reset
                } else if (msg ~ /^(Training configuration:|Configuration:|Lead time:|Validation monitor:)/) {
                    msg = bold msg reset
                } else if (level ~ /^(WARNING|ERROR|CRITICAL)/) {
                    msg = color msg reset
                }
                print gray fields[1] reset " | " color level reset " | " gray fields[3] reset " | " msg
                fflush()
                next
            }
        }

        /^Exit code: / {
            color = ($3 == "0" ? green : red)
            print bold color $0 reset
            fflush()
            next
        }

        /^(Job finished:|MLBC execution job)/ {
            print bold cyan $0 reset
            fflush()
            next
        }

        /^=+$/ {
            print gray $0 reset
            fflush()
            next
        }

        { print; fflush() }
    '
}

resolve_log_file() {
    local base="$1"

    if [[ -f "${base}.log" ]]; then
        printf '%s\n' "${base}.log"
    elif [[ -f "${base}.ansi" ]]; then
        printf '%s\n' "${base}.ansi"
    else
        printf '%s\n' "${base}.log"
    fi
}
