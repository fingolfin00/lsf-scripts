#!/bin/bash

# ==========================================================
# Log visualization
# ==========================================================

colorize_log() {
    if [[ ! -t 1 || -n "${NO_COLOR:-}" ||
          "${TERM:-}" == dumb ]]; then
        cat
        return
    fi

    awk '
        BEGIN {
            reset   = "\033[0m"
            gray    = "\033[90m"
            cyan    = "\033[36m"
            yellow  = "\033[33m"
            red     = "\033[31m"
            magenta = "\033[35m"
        }

        {
            if ($0 ~ /^[0-9-]+ [0-9:]+ \| [A-Z]+ *\|/) {
                sub(/^[0-9-]+ [0-9:]+/, gray "&" reset)

                if ($0 ~ / \| DEBUG *\|/) {
                    sub(/DEBUG/, magenta "&" reset)
                } else if ($0 ~ / \| INFO *\|/) {
                    sub(/INFO/, cyan "&" reset)
                } else if ($0 ~ / \| WARNING *\|/) {
                    sub(/WARNING/, yellow "&" reset)
                } else if ($0 ~ / \| ERROR *\|/) {
                    sub(/ERROR/, red "&" reset)
                } else if ($0 ~ / \| CRITICAL *\|/) {
                    sub(/CRITICAL/, red "&" reset)
                }
            }

            print
            fflush()
        }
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
