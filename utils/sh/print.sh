#!/bin/bash
# Shared logging helpers for server/* scripts. Source, don't execute.
# Tags are coloured only when they go to a terminal, so logs stay plain.

# Prints "[TAG] MSG" to file descriptor FD, the tag in colour CODE if FD is
# a terminal.
print_line() {
    local fd="$1" code="$2" tag="$3" msg="$4"
    if [[ -t "$fd" ]]; then
        printf '\033[%sm[%s]\033[0m %s\n' "$code" "$tag" "$msg" >&"$fd"
    else
        printf '[%s] %s\n' "$tag" "$msg" >&"$fd"
    fi
}

print_info() {
    print_line 1 32 INFO "$1"
}

print_warn() {
    print_line 2 33 WARN "$1"
}

# Non-error stderr output, safe even if the caller captures stdout.
print_hint() {
    print_line 2 36 HINT "$1"
}

print_error() {
    print_line 2 31 ERROR "$1"
}
