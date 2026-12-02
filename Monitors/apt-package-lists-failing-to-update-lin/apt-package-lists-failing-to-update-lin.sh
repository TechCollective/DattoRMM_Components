#!/bin/bash

SCRIPT = apt-get update


write_DRMMAlert() {
    local message="$1"
    printf '<-Start Result->\n'
    printf "Alert=%s\n" "$message"
    printf '<-End Result->\n'
}


check_status() {
    local output
    if ! output=$($SCRIPT 2>&1); then
        write_DRMMAlert "Unhealthy"
        printf '<-Start Diagnostic->\n'
        printf "Alert=%s\n" "$output"
        printf '<-End Diagnostic->\n'
        return 1
    fi
    write_DRMMAlert "Healthy"
}

main() {
    check_status || exit 1
}

main "$@"
