#!/bin/bash
#
# wait-for-health.sh
#
# Waits for docker-compose services to reach "healthy" status
# Supports both explicit HEALTHCHECK and service:started conditions
#
# Usage:
#   wait-for-health.sh [OPTIONS]
#
# Options:
#   --timeout SECONDS      Maximum time to wait (default: 300)
#   --check-interval SECS  How often to check (default: 5)
#   --service SERVICE      Only wait for specific service (default: all)
#   --verbose              Show detailed output
#   --no-exit-code         Don't exit with error code on timeout
#   --compose-dir DIR      Path to docker-compose directory (default: current)
#
# Exits with:
#   0 = All services healthy within timeout
#   1 = Timeout reached before all services healthy
#   2 = Invalid arguments
#   3 = Docker or docker-compose not available

set -euo pipefail

# Configuration
TIMEOUT=300
CHECK_INTERVAL=5
SPECIFIC_SERVICE=""
VERBOSE=false
NO_EXIT_CODE=false
COMPOSE_DIR="."
START_TIME=$(date +%s)

# Bound every docker call. The wait loop only re-evaluates its deadline between iterations, so
# a single `docker inspect` against a wedged daemon froze the whole script well past --timeout
# (an Ansible run once sat here for over an hour). Wrapping the command name covers every call
# site at once. timeout(1) is an external binary and cannot run the `command` builtin, so the
# real docker path is resolved once up front — that is also what stops the function recursing.
DOCKER_CALL_TIMEOUT="${DOCKER_CALL_TIMEOUT:-60}"
DOCKER_BIN="$(type -P docker || true)"
docker() { timeout "$DOCKER_CALL_TIMEOUT" "${DOCKER_BIN:-docker}" "$@"; }

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Logging functions
log_info() {
    echo -e "${BLUE}[INFO]${NC} $*"
}

log_success() {
    echo -e "${GREEN}[✓]${NC} $*"
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $*"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $*"
}

log_verbose() {
    if [[ "$VERBOSE" == true ]]; then
        echo -e "${BLUE}[DEBUG]${NC} $*"
    fi
}

# Parse command line arguments
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --timeout)
                TIMEOUT="$2"
                shift 2
                ;;
            --check-interval)
                CHECK_INTERVAL="$2"
                shift 2
                ;;
            --service)
                SPECIFIC_SERVICE="$2"
                shift 2
                ;;
            --verbose)
                VERBOSE=true
                shift
                ;;
            --no-exit-code)
                NO_EXIT_CODE=true
                shift
                ;;
            --compose-dir)
                COMPOSE_DIR="$2"
                shift 2
                ;;
            --help)
                show_help
                exit 0
                ;;
            *)
                log_error "Unknown option: $1"
                show_help
                exit 2
                ;;
        esac
    done
}

show_help() {
    cat <<EOF
Usage: wait-for-health.sh [OPTIONS]

Wait for docker-compose services to reach healthy status.

Options:
  --timeout SECONDS         Maximum time to wait (default: 300)
  --check-interval SECS     How often to check (default: 5)
  --service SERVICE         Only wait for specific service (default: all)
  --verbose                 Show detailed output
  --no-exit-code            Don't exit with error code on timeout
  --compose-dir DIR         Path to docker-compose directory (default: current)
  --help                    Show this help message

Examples:
  # Wait for all services (5 minute timeout)
  ./wait-for-health.sh

  # Wait for CAS service only (2 minute timeout, check every 2 seconds)
  ./wait-for-health.sh --service cas --timeout 120 --check-interval 2

  # Verbose output, 10 minute timeout
  ./wait-for-health.sh --verbose --timeout 600

Exit Codes:
  0 = All services healthy within timeout
  1 = Timeout reached before all services healthy
  2 = Invalid arguments
  3 = Docker/docker-compose not available
EOF
}

# Check if docker and docker-compose are available
check_dependencies() {
    # type -P searches PATH only, so the docker() timeout wrapper above does not
    # make this check always succeed.
    if ! type -P docker &> /dev/null; then
        log_error "docker command not found"
        return 3
    fi

    if ! docker compose version &> /dev/null 2>&1; then
        log_error "docker compose not available"
        return 3
    fi

    # Verify directory exists
    if [[ ! -d "$COMPOSE_DIR" ]]; then
        log_error "Compose directory not found: $COMPOSE_DIR"
        return 2
    fi

    return 0
}

# Get list of services from docker-compose
get_services() {
    local services
    
    if [[ -n "$SPECIFIC_SERVICE" ]]; then
        services="$SPECIFIC_SERVICE"
    else
        # Extract service names from running containers
        services=$(docker compose -f "$COMPOSE_DIR/docker-compose.yml" ps --services 2>/dev/null || echo "")
    fi

    echo "$services"
}

# Crash-loop detection.
#
# A container with `restart: unless-stopped` that dies on boot is restarted by Docker, and
# every restart resets .State.Health.Status to "starting". Classifying on health status
# alone therefore cannot tell "slow first boot" from "crashing every 15 seconds": both read
# STARTING forever. converge_unhealthy only restarts services reporting *unhealthy*, so a
# crash-looping service is never even touched.
#
# That is not hypothetical. On gbif-es (2026-08-06) species-list could not reach its MySQL
# user, crash-looped for 73 minutes, showed "Up 18 seconds (health: starting)" in the final
# dump, and the gate spent its entire budget waiting for something that could never come up.
#
# .RestartCount is what distinguishes them: it counts restart-policy restarts and is NOT
# incremented by an explicit `docker restart`, so the converge rounds do not trip it. The
# baseline is per wait phase and is reset between converge rounds anyway.
declare -A RESTART_BASELINE=()
CRASHLOOP_RESTARTS="${CRASHLOOP_RESTARTS:-3}"
# A container WITHOUT a healthcheck counts as up only once it has stayed running this long
# (see check_service_health). Short: it only has to outlast one boot-and-crash cycle.
NOHEALTHCHECK_MIN_UPTIME="${NOHEALTHCHECK_MIN_UPTIME:-20}"
CRASHLOOP_SERVICE=""

reset_restart_baseline() {
    RESTART_BASELINE=()
    CRASHLOOP_SERVICE=""
}

# Returns 0 when the service has restarted CRASHLOOP_RESTARTS times since we started waiting.
is_crash_looping() {
    local service="$1" container="$2" now growth
    now=$(docker inspect --format='{{.RestartCount}}' "$container" 2>/dev/null || echo 0)
    [[ "$now" =~ ^[0-9]+$ ]] || return 1
    if [[ -z "${RESTART_BASELINE[$service]:-}" ]]; then
        RESTART_BASELINE[$service]="$now"
        return 1
    fi
    growth=$(( now - ${RESTART_BASELINE[$service]} ))
    (( growth >= CRASHLOOP_RESTARTS ))
}

# Check health status of a single service
check_service_health() {
    local service="$1"
    local container_name

    # Get container ID/name for the service
    container_name=$(docker compose -f "$COMPOSE_DIR/docker-compose.yml" ps -q "$service" 2>/dev/null || echo "")

    if [[ -z "$container_name" ]]; then
        log_verbose "Service '$service' container not found or not running"
        return 2  # Not yet running
    fi

    # Checked before the health status: a crash-looping container reads "starting" and would
    # otherwise be indistinguishable from a slow boot. Return 3 (fatal) — waiting longer or
    # restarting cannot fix a container that dies on boot; only a human reading its logs can.
    if is_crash_looping "$service" "$container_name"; then
        CRASHLOOP_SERVICE="$service"
        return 3
    fi

    # Get health status. Guard the nil .State.Health explicitly: on newer Docker
    # (29.x) '{{.State.Health.Status}}' on a container without a healthcheck ERRORS
    # and prints a blank line, so the '|| echo none' fallback yields "\nnone"
    # (newline-prefixed) — which matches none of the cases below and gets the service
    # stuck "STARTING" forever. The {{if .State.Health}} guard returns a clean "none".
    local health_status
    health_status=$(docker inspect --format='{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$container_name" 2>/dev/null || echo "none")

    case "$health_status" in
        "healthy")
            return 0  # Healthy
            ;;
        "starting")
            return 2  # Still starting
            ;;
        "unhealthy")
            log_error "Service '$service' reported unhealthy"
            return 1  # Unhealthy
            ;;
        "none"|""|"<no value>")
            # No HEALTHCHECK defined (or healthcheck: disable: true). `docker inspect`
            # of .State.Health.Status prints "<no value>" (exit 0, so the `|| echo none`
            # above never fires) for these — handle all three forms here, else they fall
            # through to `*)` and get stuck "STARTING" forever (gatus, mailhog, and the
            # one-shot cassandra-load-keyspace job → 480s gate timeout with 0 unhealthy).
            #
            # "Running" is not enough on its own. A container that dies on boot and is brought
            # back by its restart policy is running most of the time, so on the first pass it
            # read OK, the gate returned before a second look, and is_crash_looping never saw
            # RestartCount grow: gatus panicked on a duplicate endpoint for a whole build
            # (#403) behind a green gate. Only call it up once it has STAYED up for
            # NOHEALTHCHECK_MIN_UPTIME; until then it is starting, and the loop comes back.
            local state restarting exit_code started_at uptime
            state=$(docker inspect --format='{{.State.Running}}' "$container_name" 2>/dev/null || echo "false")
            restarting=$(docker inspect --format='{{.State.Restarting}}' "$container_name" 2>/dev/null || echo "false")
            exit_code=$(docker inspect --format='{{.State.ExitCode}}' "$container_name" 2>/dev/null || echo "1")
            if [[ "$restarting" == "true" ]]; then
                return 2  # In restart-policy backoff: starting again, not done
            elif [[ "$state" == "true" ]]; then
                started_at=$(docker inspect --format='{{.State.StartedAt}}' "$container_name" 2>/dev/null || echo "")
                # An unparseable StartedAt keeps the old verdict (up) rather than "starting"
                # forever.
                uptime=$(( $(date +%s) - $(date -d "$started_at" +%s 2>/dev/null || echo 0) ))
                if (( uptime < NOHEALTHCHECK_MIN_UPTIME )); then
                    return 2  # Up for ${uptime}s only: not yet proven it stays up
                fi
                return 0  # Running and stable, no healthcheck (gatus, mailhog) -> OK
            elif [[ "$exit_code" == "0" ]]; then
                return 0  # One-shot job completed cleanly (cassandra-load-keyspace) -> done
            else
                return 1  # Exited non-zero -> genuinely failed
            fi
            ;;
        *)
            return 2  # Unknown state
            ;;
    esac
}

# Display current health status
display_status() {
    local services="$1"
    local elapsed=$(($(date +%s) - START_TIME))
    
    echo -e "\n${BLUE}=== Health Status (Elapsed: ${elapsed}s / Timeout: ${TIMEOUT}s) ===${NC}"
    
    local healthy_count=0
    local unhealthy_count=0
    local starting_count=0
    local unknown_count=0

    while read -r service; do
        if [[ -z "$service" ]]; then continue; fi
        
        local status_code=0
        check_service_health "$service" || status_code=$?

        case $status_code in
            0)
                log_success "$service - HEALTHY"
                healthy_count=$((healthy_count + 1))
                ;;
            1)
                log_error "$service - UNHEALTHY"
                unhealthy_count=$((unhealthy_count + 1))
                ;;
            2)
                log_warn "$service - STARTING/INITIALIZING"
                starting_count=$((starting_count + 1))
                ;;
            *)
                log_warn "$service - UNKNOWN STATUS"
                unknown_count=$((unknown_count + 1))
                ;;
        esac
    done <<< "$services"

    echo -e "\n${BLUE}Summary:${NC} Healthy: ${healthy_count} | Starting: ${starting_count} | Unhealthy: ${unhealthy_count} | Unknown: ${unknown_count}\n"
}

# Main wait loop
wait_for_all_healthy() {
    local services
    local all_healthy=false
    local elapsed

    log_info "Starting health check for services in: $COMPOSE_DIR"
    log_info "Timeout: ${TIMEOUT}s | Check interval: ${CHECK_INTERVAL}s"

    services=$(get_services)
    
    if [[ -z "$services" ]]; then
        log_warn "No services found or docker-compose not initialized"
        return 2
    fi

    if [[ -n "$SPECIFIC_SERVICE" ]]; then
        log_info "Waiting for service: $SPECIFIC_SERVICE"
    else
        log_info "Waiting for services: $(echo "$services" | tr '\n' ', ' | sed 's/,$//')"
    fi

    # Wait loop
    while true; do
        elapsed=$(($(date +%s) - START_TIME))

        if [[ $elapsed -ge $TIMEOUT ]]; then
            log_error "Timeout reached after ${elapsed}s"
            display_status "$services"
            return 1
        fi

        all_healthy=true
        while read -r service; do
            if [[ -z "$service" ]]; then continue; fi

            check_service_health "$service" >/dev/null 2>&1 && continue
            # 3 = crash-looping. Stop the whole gate rather than burning the remaining
            # budget: no amount of waiting or restarting brings back a container that
            # dies on boot, and the sooner we stop the sooner its logs get read.
            if [[ $? -eq 3 ]]; then
                log_error "Service '${CRASHLOOP_SERVICE}' is crash-looping (restarted ${CRASHLOOP_RESTARTS}+ times while waiting)."
                log_error "It resets to 'starting' on every restart, so it will never report healthy and converge cannot help."
                display_status "$services"
                return 3
            fi
            all_healthy=false
            break
        done <<< "$services"

        if [[ "$all_healthy" == true ]]; then
            log_success "All services are healthy!"
            display_status "$services"
            return 0
        fi

        log_verbose "Waiting... (${elapsed}/${TIMEOUT}s)"
        sleep "$CHECK_INTERVAL"
    done
}

# Collect diagnostic information on failure
collect_diagnostics() {
    local compose_dir="$1"
    
    log_warn "Collecting diagnostic information..."
    
    echo ""
    log_info "=== Docker Compose Status ==="
    docker compose -f "$compose_dir/docker-compose.yml" ps 2>/dev/null || log_error "Could not get compose status"
    
    echo ""
    log_info "=== Container Health Details ==="
    docker ps --format "table {{.Names}}\t{{.Status}}" 2>/dev/null || log_error "Could not list containers"
    
    # Config-mount visibility probe. Several Grails/Spring apps crash-loop with
    # "Config data location '/data/<svc>/config/' does not exist" even though the
    # role generates and uid-1000-owns that dir on the host before compose up.
    # That points at a RUNTIME mount-visibility gap (seen only multi-host). This
    # probe prints, per container, the host-side dir (owner/mode/contents) AND the
    # container-side view (id + ls of the mounted target) so the failing build log
    # shows exactly whether the container sees its config — host perms vs mount vs
    # nothing — instead of an opaque 480s timeout. Read-only; never fails the run.
    echo ""
    log_info "=== Config-mount visibility (host vs container) ==="
    local cnames
    cnames=$(docker compose -f "$compose_dir/docker-compose.yml" ps -a --format '{{.Name}}' 2>/dev/null || echo "")
    while read -r cname; do
        if [[ -z "$cname" ]]; then continue; fi
        # config mount targets for this container: "<hostSrc> <containerDest>"
        local mounts
        mounts=$(docker inspect -f '{{range .Mounts}}{{.Source}} {{.Destination}}{{"\n"}}{{end}}' "$cname" 2>/dev/null \
                 | grep -E '/config(/)?$|/data/' || true)
        if [[ -z "$mounts" ]]; then continue; fi
        local cstatus
        cstatus=$(docker inspect -f '{{.State.Status}}' "$cname" 2>/dev/null || echo "?")
        echo ""
        echo "--- $cname (state=$cstatus) ---"
        while read -r src dest; do
            if [[ -z "$src" ]]; then continue; fi
            echo "  mount: host:$src -> container:$dest"
            echo "  [host] $(stat -c '%U:%G %a' "$src" 2>/dev/null || echo 'MISSING') $src"
            ls -la "$src" 2>/dev/null | sed 's/^/    /' | head -8 || true
            if [[ -d "$src/config" ]]; then
                echo "  [host] $(stat -c '%U:%G %a' "$src/config" 2>/dev/null) $src/config"
            fi
            # container side only if it is actually running (restarting can't exec)
            if [[ "$cstatus" == "running" ]]; then
                echo "  [container] id: $(docker exec "$cname" id 2>/dev/null || echo 'exec failed')"
                docker exec "$cname" ls -la "$dest" 2>&1 | sed 's/^/    /' | head -8 || true
            fi
        done <<< "$mounts"
    done <<< "$cnames"

    # Only dump logs for services that are NOT cleanly healthy/exited — a partial
    # failure has 1-2 broken services among ~20 healthy ones, and the healthy ones'
    # logs are pure noise. Same "non-healthy" criterion as the main.yml rescue block.
    echo ""
    log_info "=== Recent logs (last 40 lines, non-healthy services only) ==="
    local services
    services=$(docker compose -f "$compose_dir/docker-compose.yml" ps --services 2>/dev/null || echo "")

    local dumped=0
    while read -r service; do
        if [[ -z "$service" ]]; then continue; fi
        local cid state health exitc
        cid=$(docker compose -f "$compose_dir/docker-compose.yml" ps -q "$service" 2>/dev/null | head -1)
        if [[ -z "$cid" ]]; then continue; fi
        read -r state health exitc < <(docker inspect \
            --format '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}} {{.State.ExitCode}}' \
            "$cid" 2>/dev/null)
        # Skip cleanly-running (healthy or no healthcheck) and cleanly-exited (rc 0)
        if { [[ "$state" == "running" ]] && [[ "$health" == "healthy" || "$health" == "none" ]]; } \
           || { [[ "$state" == "exited" ]] && [[ "$exitc" == "0" ]]; }; then
            continue
        fi
        echo ""
        echo "--- Logs for $service (state=$state health=$health exit=$exitc) ---"
        docker compose -f "$compose_dir/docker-compose.yml" logs --tail 40 "$service" 2>/dev/null || true
        dumped=$((dumped + 1))
    done <<< "$services"
    [[ "$dumped" -eq 0 ]] && echo "(all services healthy/cleanly-exited — no per-service logs dumped)"
}

# Converge-by-retry for cross-host startup races. Some apps (e.g. biocache-service
# -> Cassandra on another node) initialise their datastore connection ONCE at
# startup and do NOT retry; if the cross-host datastore was not ready yet they stay
# "Up (unhealthy)" forever even after it converges. Confirmed on the cluster:
# cassandra Up(healthy) + la_cassandra:9042 reachable from biocache-service, yet
# biocache-service Up(unhealthy) for 16 min. So: restart the still-UNHEALTHY
# services (their deps are healthy now) and re-wait, a few bounded rounds, letting
# the chain cassandra -> biocache-service -> biocache-hub converge. Only restarts
# containers reporting 'unhealthy' (not 'starting'), so a genuinely-broken service
# (e.g. SDS data error) just exhausts the rounds and the gate still fails — no masking.
CONVERGE_ROUNDS="${CONVERGE_ROUNDS:-4}"
# 600s (not 180): the usual converge case is a slow hub, not just a connection kick.
# bie-hub caches the cross-host branding header/footer ONCE at startup; on a cold
# fresh-volume boot it caches null (branding host still booting) and serves HTTP 500
# on '/', so it stays unhealthy until restarted. The converge restart re-fetches
# branding (now up), but a Grails cold re-boot + branding fetch needs ~5-8 min — 180s
# left it stuck 'starting' and round 2 gave up (it only restarts 'unhealthy', not
# 'starting'). wait_for_all_healthy returns as soon as all are healthy, so this only
# raises the ceiling; it does not slow the green path. Override via env if needed.
# 900 (not 600): on a heavy apps host (e.g. the 3host-alt layout puts biocache/bie-hub
# on the same node as pipelines/spark/hadoop, and Solr is cross-host), a restarted
# biocache-hub/bie-hub needs a cold Grails re-boot + cross-host branding/Solr fetch
# that can exceed 600s; build #295 timed out a converge round with one service still
# 'starting' (Unhealthy: 0) so the next round found nothing to restart and bailed.
CONVERGE_TIMEOUT="${CONVERGE_TIMEOUT:-900}"
# Rounds spent waiting rather than restarting, when nothing reports 'unhealthy' but
# something is still 'starting' (see converge_unhealthy). Bounded so a service that is
# permanently 'starting' — a crash loop too slow to trip CRASHLOOP_RESTARTS, say — still
# terminates the gate instead of parking the deploy indefinitely.
CONVERGE_SETTLE_WAITS="${CONVERGE_SETTLE_WAITS:-2}"
# Log lines shown per service before a converge restart (#21). A restart clears the
# state that made the service unhealthy, and the next CLEAN_MACHINE build wipes the
# container, so this is the only record of which dependency was missing.
CONVERGE_LOG_TAIL="${CONVERGE_LOG_TAIL:-60}"

# Errors shown per service: the first ones of its whole log, where a boot-time failure
# sits. By restart time the tail is usually the health probe's own failed requests.
CONVERGE_LOG_ERRORS="${CONVERGE_LOG_ERRORS:-20}"

# What the services said before they are restarted, indented under a header: the result
# of each readiness gate on this host (wait-for-*: ready, or gave up), then per service
# the last health probe, the first errors of its log and the tail. Never fails the gate.
show_before_restart() {
    local compose="$COMPOSE_DIR/docker-compose.yml" svc cid probe gates
    gates=$(docker compose -f "$compose" ps -a --services 2>/dev/null | grep '^wait-for-' || true)
    if [[ -n "$gates" ]]; then
        echo "    --- Readiness gates on this host (last line of each) ---"
        while read -r svc; do
            docker compose -f "$compose" logs --no-color --tail 1 "$svc" 2>&1 | sed 's/^/      /' || true
        done <<< "$gates"
    fi
    for svc in "$@"; do
        echo "    --- Before converge restart: $svc (last health probe, first ${CONVERGE_LOG_ERRORS} errors, last ${CONVERGE_LOG_TAIL} log lines) ---"
        cid=$(docker compose -f "$compose" ps -q "$svc" 2>/dev/null | head -1 || true)
        if [[ -n "$cid" ]]; then
            # Docker keeps the last few probes, newest last; keep the newest, on one line.
            probe=$(docker inspect --format \
                '{{with .State.Health}}{{range .Log}}@@exit {{.ExitCode}}: {{.Output}}{{end}}{{end}}' \
                "$cid" 2>/dev/null | tr '\n' ' ' | awk -F'@@' '{print $NF}' | cut -c1-300 || true)
            echo "    last health probe: ${probe:-(none recorded)}"
        fi
        echo "    first errors:"
        docker compose -f "$compose" logs --no-color "$svc" 2>&1 \
            | grep -m "$CONVERGE_LOG_ERRORS" -E 'ERROR|Exception|Caused by|FATAL' \
            | cut -c1-400 | sed 's/^/      /' || true
        echo "    last lines:"
        docker compose -f "$compose" logs --no-color --tail "$CONVERGE_LOG_TAIL" "$svc" 2>&1 \
            | sed 's/^/      /' || true
    done
}

converge_unhealthy() {
    local services="$1"
    local round=0 settle=0 to_restart starting_left svc rc
    # A round is a *restart*, not a wall-clock slice. A round that ends with the service
    # still 'starting' means the restart has not finished booting yet, so the next pass
    # finds nothing 'unhealthy' to restart — and bailing there declares a failure on a
    # service that is seconds away from healthy. That is what killed build #295 (and, on
    # a slow agent where a `compose restart` alone took 67s, Case 1 of the converge
    # self-test in #347). So: wait it out instead, without spending a restart. Bounded by
    # CONVERGE_SETTLE_WAITS so a permanently-'starting' service still terminates.
    while [[ $round -lt $CONVERGE_ROUNDS ]]; do
        to_restart=""
        starting_left=0
        while read -r svc; do
            [[ -z "$svc" ]] && continue
            rc=0
            check_service_health "$svc" >/dev/null 2>&1 || rc=$?
            case $rc in
                1) to_restart="$to_restart $svc" ;;
                2) starting_left=$((starting_left + 1)) ;;
                3) return 3 ;;   # crash-loop: restarting a container that dies on boot cannot help
            esac
        done <<< "$services"

        if [[ -n "$to_restart" ]]; then
            round=$((round + 1))
            log_warn "Converge round ${round}/${CONVERGE_ROUNDS}: restarting unhealthy ->${to_restart}"
            # shellcheck disable=SC2086  # one argument per service, on purpose
            show_before_restart $to_restart
            # shellcheck disable=SC2086
            docker compose -f "$COMPOSE_DIR/docker-compose.yml" restart $to_restart 2>&1 | sed 's/^/    /' || true
        elif [[ $starting_left -gt 0 && $settle -lt $CONVERGE_SETTLE_WAITS ]]; then
            settle=$((settle + 1))
            log_warn "Converge: nothing unhealthy, ${starting_left} still starting — waiting (settle ${settle}/${CONVERGE_SETTLE_WAITS})"
        else
            return 1   # nothing 'unhealthy' to restart and nothing left worth waiting for
        fi

        START_TIME=$(date +%s)
        TIMEOUT=$CONVERGE_TIMEOUT
        # Fresh baseline per round: the restart above is deliberate, and only restarts
        # Docker performs on its own after it should count towards a crash loop.
        reset_restart_baseline
        rc=0
        wait_for_all_healthy || rc=$?
        [[ $rc -eq 0 ]] && { log_success "Converged after restart round ${round}"; return 0; }
        [[ $rc -eq 3 ]] && return 3   # crash-loop: further rounds cannot help
    done
    return 1
}

# Main execution
main() {
    parse_args "$@"

    if ! check_dependencies; then
        exit 3
    fi

    local rc=0
    wait_for_all_healthy || rc=$?
    if [[ $rc -eq 0 ]]; then
        exit 0
    fi

    # Initial wait failed: try converge-by-retry (restart cross-host apps whose
    # datastores are healthy now) before declaring failure. Skipped on a crash loop —
    # restarting a container that dies on boot just spends the budget more slowly.
    if [[ $rc -ne 3 ]]; then
        rc=0
        converge_unhealthy "$(get_services)" || rc=$?
        if [[ $rc -eq 0 ]]; then
            exit 0
        fi
    fi

    collect_diagnostics "$COMPOSE_DIR"
    if [[ "$NO_EXIT_CODE" == false ]]; then
        exit 1
    fi
}

# Run main function
main "$@"
