#!/bin/bash

# ==========================================================
# Task plan utilities
# ==========================================================

validate_pending_indices() {
    local pending=$1
    local count=$2
    local idx previous=0
    local -a indices

    [[ "$count" =~ ^[1-9][0-9]{0,5}$ ]] || return 1

    if [[ "$pending" == none ]]; then
        return 0
    fi

    [[ "$pending" =~ ^[1-9][0-9]{0,5}(,[1-9][0-9]{0,5})*$ ]] ||
        return 1

    IFS=',' read -r -a indices <<< "$pending"

    for idx in "${indices[@]}"; do
        (( idx > previous && idx <= count )) || return 1
        previous=$idx
    done
}


all_group_indices() {
    local count=$1
    local i result=

    for ((i=1; i<=count; i++)); do
        result+="${result:+,}$i"
    done

    printf '%s\n' "$result"
}


pending_count() {
    local pending=$1
    local -a indices

    if [[ "$pending" == none ]]; then
        printf '0\n'
        return
    fi

    IFS=',' read -r -a indices <<< "$pending"

    printf '%s\n' "${#indices[@]}"
}


contains_group_index() {
    local pending=$1
    local index=$2

    [[ ",$pending," == *",$index,"* ]]
}


compress_group_indices() {
    local pending=$1
    local start end idx result=
    local -a indices

    [[ "$pending" != none ]] || return 1

    IFS=',' read -r -a indices <<< "$pending"

    start=${indices[0]}
    end=$start

    for idx in "${indices[@]:1}"; do
        if (( idx == end + 1 )); then
            end=$idx
            continue
        fi

        if (( start == end )); then
            result+="${result:+,}$start"
        else
            result+="${result:+,}$start-$end"
        fi

        start=$idx
        end=$idx
    done

    if (( start == end )); then
        result+="${result:+,}$start"
    else
        result+="${result:+,}$start-$end"
    fi

    printf '%s\n' "$result"
}
