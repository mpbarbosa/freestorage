#!/usr/bin/env bash
#
# storage-report.sh — interactive disk-usage explorer.
#
#   Lists directories by storage size (desc) with a TUI layout, shows free
#   space, then lets you drill down into any folder to find space hogs.
#
set -uo pipefail

# ----- terminal styling -----------------------------------------------------
if [[ -t 1 ]]; then
    BOLD=$'\e[1m'; DIM=$'\e[2m'; RESET=$'\e[0m'
    CYAN=$'\e[36m'; GREEN=$'\e[32m'; YELLOW=$'\e[33m'; RED=$'\e[31m'
else
    BOLD=''; DIM=''; RESET=''; CYAN=''; GREEN=''; YELLOW=''; RED=''
fi

WIDTH=66
hr() { printf '%s' "$DIM"; printf '─%.0s' $(seq 1 "$WIDTH"); printf '%s\n' "$RESET"; }

# Path at which the Docker purge action becomes available.
DOCKER_DIR="/var/lib/docker/overlay2"

# --dry-run: print the commands that would run instead of executing them.
DRY_RUN=""

# run CMD...  — execute, or just echo it when --dry-run is active.
run() {
    if [[ -n "$DRY_RUN" ]]; then
        printf '%s    [dry-run] %s%s\n' "$YELLOW" "$*" "$RESET"
    else
        "$@"
    fi
}

# Populated by scan_dir(): parallel arrays of the current view's subdirs.
declare -a NAMES BYTES

# ----- scan one directory level ---------------------------------------------
# Fills NAMES/BYTES with the immediate subdirectories of "$1", sorted desc.
scan_dir() {
    local target=$1 bytes path name
    NAMES=(); BYTES=()
    while read -r bytes path; do
        [[ -z "$bytes" ]] && continue
        name=${path##*/}
        NAMES+=("$name")
        BYTES+=("$bytes")
    done < <(
        { du -x -b -d 1 "$target" 2>/dev/null || true; } \
            | awk -v t="$target" '$2 != t' \
            | sort -rn
    )
}

# ----- render a 20-cell proportional bar ------------------------------------
make_bar() {
    local bytes=$1 total=$2 filled=0 i bar='' color
    (( total > 0 )) && filled=$(( bytes * 20 / total ))
    (( filled > 20 )) && filled=20

    if   (( filled >= 14 )); then color=$RED
    elif (( filled >= 7  )); then color=$YELLOW
    else                          color=$GREEN
    fi
    for ((i = 0; i < 20; i++)); do
        if (( i < filled )); then bar+='█'; else bar+='░'; fi
    done
    printf '%s%s%s' "$color" "$bar" "$RESET"
}

# ----- render the full screen for a given path ------------------------------
render() {
    local path=$1 i total

    scan_dir "$path"

    # Scale bars to this directory's own total so they're meaningful per level.
    total=$({ du -x -b -s "$path" 2>/dev/null || echo 0; } | awk '{print $1; exit}')

    [[ -t 1 ]] && { clear 2>/dev/null || true; }
    echo
    printf '%s%s  DISK USAGE  %s%s%s\n' "$BOLD" "$CYAN" "$RESET" "$BOLD$path" "$RESET"
    hr
    printf '%s%3s  %-22s %12s   %s%s\n' "$BOLD" "#" "DIRECTORY" "SIZE" "USAGE" "$RESET"
    hr

    if (( ${#NAMES[@]} == 0 )); then
        printf '%s     (no readable subdirectories)%s\n' "$DIM" "$RESET"
    fi
    for i in "${!NAMES[@]}"; do
        printf '%s%3d%s  %s%-22s%s %s%12s%s   %s\n' \
            "$YELLOW" "$((i + 1))" "$RESET" \
            "$CYAN" "${NAMES[i]}" "$RESET" \
            "$BOLD" "$(numfmt --to=iec --suffix=B "${BYTES[i]}")" "$RESET" \
            "$(make_bar "${BYTES[i]}" "$total")"
    done

    # ----- free-space summary for this path's filesystem --------------------
    hr
    local size used avail pcent
    read -r size used avail pcent < <(df -h --output=size,used,avail,pcent "$path" | tail -1)
    printf '%s%-10s %8s%s   %s%-8s %8s%s   %s%-8s %8s%s   %s%-8s %8s%s\n' \
        "$BOLD" "Total" "$size" "$RESET" \
        "$DIM"  "Used"  "$used" "$RESET" \
        "$GREEN$BOLD" "Free" "$avail" "$RESET" \
        "$DIM"  "Used%" "$pcent" "$RESET"
    hr
}

# ----- destructive: remove ALL docker containers, images and volumes --------
docker_purge() {
    if ! command -v docker >/dev/null 2>&1; then
        printf '%s  docker command not found.%s\n' "$RED" "$RESET"
        sleep 1.5; return
    fi
    if [[ -z "$DRY_RUN" ]] && ! docker info >/dev/null 2>&1; then
        printf '%s  Cannot talk to the Docker daemon (not running, or needs sudo).%s\n' "$RED" "$RESET"
        sleep 1.5; return
    fi

    echo
    printf '%s%s  ⚠  DANGER  %s\n' "$BOLD" "$RED" "$RESET"
    printf '%sThis will PERMANENTLY remove ALL Docker:%s\n' "$RED" "$RESET"
    printf '  • containers (running ones are force-stopped)\n'
    printf '  • images\n'
    printf '  • volumes (data inside them is lost forever)\n'
    printf '  • build cache and unused networks\n\n'
    printf '%sType %sDELETE%s%s to confirm (anything else cancels): %s' \
        "$BOLD" "$RED" "$RESET" "$BOLD" "$RESET"
    local confirm; read -r confirm || return
    if [[ "$confirm" != "DELETE" ]]; then
        printf '%s  Cancelled — nothing removed.%s\n' "$GREEN" "$RESET"
        sleep 1.5; return
    fi

    local ids
    printf '%s» Removing containers…%s\n' "$DIM" "$RESET"
    if [[ -n "$DRY_RUN" ]]; then run docker rm -f '$(docker ps -aq)'
    else ids=$(docker ps -aq); [[ -n "$ids" ]] && run docker rm -f $ids || true; fi

    printf '%s» Removing images…%s\n' "$DIM" "$RESET"
    if [[ -n "$DRY_RUN" ]]; then run docker rmi -f '$(docker images -aq)'
    else ids=$(docker images -aq); [[ -n "$ids" ]] && run docker rmi -f $ids || true; fi

    printf '%s» Removing volumes…%s\n' "$DIM" "$RESET"
    if [[ -n "$DRY_RUN" ]]; then run docker volume rm -f '$(docker volume ls -q)'
    else ids=$(docker volume ls -q); [[ -n "$ids" ]] && run docker volume rm -f $ids || true; fi

    printf '%s» Pruning build cache & networks…%s\n' "$DIM" "$RESET"
    run docker system prune -a --volumes -f || true

    printf '%s✓ Docker storage reclaimed.%s\n' "$GREEN$BOLD" "$RESET"
    sleep 1.5
}

# ----- safer: prune only unused docker data ---------------------------------
docker_prune_safe() {
    if ! command -v docker >/dev/null 2>&1; then
        printf '%s  docker command not found.%s\n' "$RED" "$RESET"
        sleep 1.5; return
    fi
    if [[ -z "$DRY_RUN" ]] && ! docker info >/dev/null 2>&1; then
        printf '%s  Cannot talk to the Docker daemon (not running, or needs sudo).%s\n' "$RED" "$RESET"
        sleep 1.5; return
    fi

    echo
    printf '%s%s  Safe prune  %s\n' "$BOLD" "$YELLOW" "$RESET"
    printf '%sReclaims space WITHOUT touching anything in use:%s\n' "$YELLOW" "$RESET"
    printf '  • stopped containers (running ones are kept)\n'
    printf '  • unused images and build cache\n'
    printf '  • unused (dangling) volumes and networks\n\n'
    printf '%sProceed? [y/N]: %s' "$BOLD" "$RESET"
    local confirm; read -r confirm || return
    case "$confirm" in
        y|Y|yes|YES) ;;
        *) printf '%s  Cancelled.%s\n' "$GREEN" "$RESET"; sleep 1; return ;;
    esac

    printf '%s» Pruning unused containers, images, volumes, networks & cache…%s\n' "$DIM" "$RESET"
    run docker system prune -a --volumes -f || true

    printf '%s✓ Unused Docker data pruned.%s\n' "$GREEN$BOLD" "$RESET"
    sleep 1.5
}

# ----- interactive loop -----------------------------------------------------
main() {
    local current="/" choice arg
    for arg in "$@"; do
        case "$arg" in
            --dry-run) DRY_RUN=1 ;;
            -h|--help)
                printf 'Usage: %s [--dry-run]\n' "${0##*/}"
                printf '  --dry-run   Print Docker commands instead of executing them.\n'
                return 0 ;;
            *) printf 'Unknown option: %s (try --help)\n' "$arg" >&2; return 2 ;;
        esac
    done

    if [[ -n "$DRY_RUN" ]]; then
        printf '%s%s  DRY-RUN — Docker actions will be printed, not executed.%s\n' \
            "$BOLD" "$YELLOW" "$RESET" >&2
        sleep 1
    fi

    if [[ $EUID -ne 0 ]]; then
        printf '%s⚠  Not running as root — unreadable dirs are skipped. Re-run with sudo for exact sizes.%s\n' \
            "$YELLOW" "$RESET" >&2
        sleep 1
    fi

    cd / 2>/dev/null || true

    while true; do
        render "$current"

        # Non-interactive (piped/no TTY): print once and exit.
        [[ -t 0 ]] || break

        printf '\n%sEnter # to drill in' "$BOLD"
        [[ "$current" != "/" ]] && printf ', %su%s to go up' "$YELLOW" "$BOLD"
        if [[ "$current" == "$DOCKER_DIR" ]]; then
            printf ', %sp%s to prune unused Docker' "$GREEN" "$BOLD"
            printf ', %sx%s to purge ALL Docker' "$RED" "$BOLD"
        fi
        printf ', %sq%s to quit:%s ' "$YELLOW" "$BOLD" "$RESET"
        read -r choice || break

        case "$choice" in
            q|Q|'') break ;;
            u|U)
                [[ "$current" != "/" ]] && current=$(dirname "$current")
                ;;
            p|P)
                if [[ "$current" == "$DOCKER_DIR" ]]; then
                    docker_prune_safe
                fi
                ;;
            x|X)
                if [[ "$current" == "$DOCKER_DIR" ]]; then
                    docker_purge
                fi
                ;;
            *[!0-9]*|'') : ;;   # ignore non-numeric
            *)
                if (( choice >= 1 && choice <= ${#NAMES[@]} )); then
                    local sel="${NAMES[choice - 1]}"
                    local next="${current%/}/$sel"
                    if [[ -d "$next" ]]; then
                        current="$next"
                    else
                        printf '%s  Not a directory — cannot drill in.%s\n' "$RED" "$RESET"
                        sleep 1
                    fi
                else
                    printf '%s  Out of range.%s\n' "$RED" "$RESET"
                    sleep 1
                fi
                ;;
        esac
    done

    echo
}

main "$@"
