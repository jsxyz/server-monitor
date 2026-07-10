#!/usr/bin/env bash

set -u
set -o pipefail

CONFIG_FILE="${CONFIG_FILE:-/etc/disk-monitor.conf}"

if [[ ! -r "$CONFIG_FILE" ]]; then
    echo "ERROR: Configuration file not found or not readable: $CONFIG_FILE" >&2
    exit 1
fi

# shellcheck disable=SC1090
source "$CONFIG_FILE"

HOSTNAME_VALUE="$(hostname -f 2>/dev/null || hostname)"

mkdir -p "$STATE_DIR"
touch "$LOG_FILE"

log_message() {
    local level="$1"
    local message="$2"

    printf '%s | %s | %s\n' \
        "$(date '+%Y-%m-%d %H:%M:%S')" \
        "$level" \
        "$message" >> "$LOG_FILE"
}

validate_configuration() {
    local required_variables=(
        TELEGRAM_BOT_TOKEN TELEGRAM_CHAT_ID
        WARNING_THRESHOLD CRITICAL_THRESHOLD
        INODE_WARNING_THRESHOLD INODE_CRITICAL_THRESHOLD
        REMINDER_INTERVAL TOP_DIRECTORIES_COUNT TOP_FILES_COUNT
        MIN_LARGE_FILE_SIZE ANALYSIS_TIMEOUT
        STATE_DIR LOG_FILE LOCK_FILE
    )
    local numeric_variables=(
        WARNING_THRESHOLD CRITICAL_THRESHOLD
        INODE_WARNING_THRESHOLD INODE_CRITICAL_THRESHOLD
        REMINDER_INTERVAL TOP_DIRECTORIES_COUNT TOP_FILES_COUNT
        ANALYSIS_TIMEOUT
    )
    local variable_name

    for variable_name in "${required_variables[@]}"; do
        if [[ -z "${!variable_name:-}" ]]; then
            log_message "ERROR" "Missing configuration variable: ${variable_name}"
            return 1
        fi
    done

    if [[ "$TELEGRAM_BOT_TOKEN" == "YOUR_BOT_TOKEN" ]]; then
        log_message "ERROR" "Telegram bot token is not configured"
        return 1
    fi

    if [[ "$TELEGRAM_CHAT_ID" == "YOUR_CHAT_ID" ]]; then
        log_message "ERROR" "Telegram chat ID is not configured"
        return 1
    fi

    for variable_name in "${numeric_variables[@]}"; do
        if ! [[ "${!variable_name}" =~ ^[0-9]+$ ]]; then
            log_message "ERROR" "${variable_name} must be numeric"
            return 1
        fi
    done

    if (( WARNING_THRESHOLD >= CRITICAL_THRESHOLD )); then
        log_message "ERROR" "WARNING_THRESHOLD must be lower than CRITICAL_THRESHOLD"
        return 1
    fi

    if (( INODE_WARNING_THRESHOLD >= INODE_CRITICAL_THRESHOLD )); then
        log_message "ERROR" "INODE_WARNING_THRESHOLD must be lower than INODE_CRITICAL_THRESHOLD"
        return 1
    fi
}

acquire_lock() {
    if ! command -v flock >/dev/null 2>&1; then
        log_message "WARNING" "flock is not installed; lock protection is disabled"
        return 0
    fi

    exec 200>"$LOCK_FILE"
    if ! flock -n 200; then
        log_message "WARNING" "Another disk-monitor instance is already running"
        exit 0
    fi
}

html_escape() {
    local text="$1"
    text="${text//&/&amp;}"
    text="${text//</&lt;}"
    text="${text//>/&gt;}"
    printf '%s' "$text"
}

truncate_message() {
    local message="$1"
    local max_length=3900

    if (( ${#message} > max_length )); then
        printf '%s\n\n[Message truncated]' "${message:0:max_length}"
    else
        printf '%s' "$message"
    fi
}

send_telegram_message() {
    local message="$1"
    local response
    local curl_status

    response="$(
        curl --silent --show-error --max-time 20 --retry 2 \
            --request POST \
            "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
            --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" \
            --data-urlencode "text=$(truncate_message "$message")" \
            --data-urlencode "parse_mode=HTML" \
            --data-urlencode "disable_web_page_preview=true" \
            2>&1
    )"
    curl_status=$?

    if [[ $curl_status -eq 0 ]] && grep -q '"ok":true' <<< "$response"; then
        log_message "INFO" "Telegram notification sent successfully"
        return 0
    fi

    log_message "ERROR" "Telegram notification failed | curl_status=${curl_status} | response=${response}"
    return 1
}

get_alert_level() {
    local usage="$1"
    local warning_threshold="$2"
    local critical_threshold="$3"

    if (( usage >= critical_threshold )); then
        printf 'CRITICAL\n'
    elif (( usage >= warning_threshold )); then
        printf 'WARNING\n'
    else
        printf 'OK\n'
    fi
}

get_state_file() {
    local alert_type="$1"
    local mount_point="$2"
    local safe_name

    safe_name="$(printf '%s' "$mount_point" | sed 's|/|_|g; s|[^a-zA-Z0-9_.-]|_|g')"
    [[ -n "$safe_name" ]] || safe_name="root"
    printf '%s/%s_%s.state\n' "$STATE_DIR" "$alert_type" "$safe_name"
}

read_previous_state() {
    local state_file="$1"
    if [[ -f "$state_file" ]]; then
        cat "$state_file"
    else
        printf 'UNKNOWN 0\n'
    fi
}

should_send_alert() {
    local state_file="$1"
    local current_level="$2"
    local previous_level
    local previous_timestamp
    local now

    now="$(date +%s)"
    read -r previous_level previous_timestamp < <(read_previous_state "$state_file")

    if [[ "$current_level" != "$previous_level" ]]; then
        return 0
    fi

    if [[ "$current_level" != "OK" ]] && (( now - previous_timestamp >= REMINDER_INTERVAL )); then
        return 0
    fi

    return 1
}

save_state() {
    local state_file="$1"
    local level="$2"
    printf '%s %s\n' "$level" "$(date +%s)" > "$state_file"
}

run_with_timeout() {
    if command -v timeout >/dev/null 2>&1; then
        timeout "$ANALYSIS_TIMEOUT" "$@"
    else
        "$@"
    fi
}

get_top_directories() {
    local mount_point="$1"
    local result

    result="$(run_with_timeout du -xhd1 "$mount_point" 2>/dev/null | sort -hr | head -n "$TOP_DIRECTORIES_COUNT")"
    [[ -n "$result" ]] && printf '%s\n' "$result" || printf 'No directory data available.\n'
}

format_bytes() {
    local bytes="$1"

    if command -v numfmt >/dev/null 2>&1; then
        numfmt --to=iec-i --suffix=B "$bytes" 2>/dev/null
    else
        awk -v bytes="$bytes" '
            function human(value) {
                split("B KiB MiB GiB TiB", units, " ")
                unit_number = 1
                while (value >= 1024 && unit_number < 5) {
                    value /= 1024
                    unit_number++
                }
                return sprintf("%.1f %s", value, units[unit_number])
            }
            BEGIN { print human(bytes) }
        '
    fi
}

get_top_files() {
    local mount_point="$1"
    local result
    local size path

    result="$(
        run_with_timeout find "$mount_point" -xdev -type f \
            -size "$MIN_LARGE_FILE_SIZE" -printf '%s|%p\n' 2>/dev/null |
            sort -t'|' -k1,1nr |
            head -n "$TOP_FILES_COUNT"
    )"

    if [[ -z "$result" ]]; then
        printf 'No files larger than %s were found.\n' "$MIN_LARGE_FILE_SIZE"
        return
    fi

    while IFS='|' read -r size path; do
        printf '%-10s %s\n' "$(format_bytes "$size")" "$path"
    done <<< "$result"
}

get_deleted_open_files() {
    local mount_point="$1"
    local result

    if ! command -v lsof >/dev/null 2>&1; then
        printf 'lsof is not installed.\n'
        return
    fi

    result="$(
        lsof +L1 2>/dev/null |
            awk -v mount="$mount_point" '
                NR == 1 { next }
                {
                    file_path = $NF
                    if (mount == "/" || file_path == mount || index(file_path, mount "/") == 1) print
                }
            ' |
            head -n 8
    )"

    [[ -n "$result" ]] && printf '%s\n' "$result" || printf 'No deleted open files were found.\n'
}

get_inode_info() {
    local mount_point="$1"
    df -iP "$mount_point" 2>/dev/null | awk 'NR == 2 {
        printf "Inodes: %s\nUsed inodes: %s\nFree inodes: %s\nInode usage: %s", $2, $3, $4, $5
    }'
}

get_docker_usage() {
    if ! command -v docker >/dev/null 2>&1; then
        printf 'Docker is not installed.\n'
    elif ! docker info >/dev/null 2>&1; then
        printf 'Docker is installed but not available.\n'
    else
        docker system df 2>/dev/null | head -n 10
    fi
}

get_journal_usage() {
    if command -v journalctl >/dev/null 2>&1; then
        journalctl --disk-usage 2>/dev/null | head -n 1
    else
        printf 'systemd journal is not available.\n'
    fi
}

build_critical_analysis() {
    local mount_point="$1"
    local top_directories top_files deleted_files docker_usage journal_usage

    log_message "INFO" "Starting critical disk analysis | mount=${mount_point}"
    top_directories="$(get_top_directories "$mount_point")"
    top_files="$(get_top_files "$mount_point")"
    deleted_files="$(get_deleted_open_files "$mount_point")"
    docker_usage="$(get_docker_usage)"
    journal_usage="$(get_journal_usage)"

    cat <<EOF2
<b>Top directories</b>
<pre>$(html_escape "$top_directories")</pre>

<b>Largest files</b>
<pre>$(html_escape "$top_files")</pre>

<b>Deleted open files</b>
<pre>$(html_escape "$deleted_files")</pre>

<b>Docker usage</b>
<pre>$(html_escape "$docker_usage")</pre>

<b>Journal usage</b>
<pre>$(html_escape "$journal_usage")</pre>
EOF2

    log_message "INFO" "Critical disk analysis completed | mount=${mount_point}"
}

send_recovery_alert() {
    local alert_type="$1" filesystem="$2" mount_point="$3" usage="$4"

    send_telegram_message "🟢 <b>RECOVERY: ${alert_type} Usage Back to Normal</b>

<b>Server:</b> $(html_escape "$HOSTNAME_VALUE")
<b>Filesystem:</b> $(html_escape "$filesystem")
<b>Mount point:</b> $(html_escape "$mount_point")
<b>Current usage:</b> ${usage}%

<b>Time:</b> $(date '+%Y-%m-%d %H:%M:%S')"
}

send_disk_alert() {
    local level="$1" filesystem="$2" mount_point="$3" usage="$4" disk_info="$5"
    local icon analysis=""

    [[ "$level" == "CRITICAL" ]] && icon="🔴" || icon="🟠"
    [[ "$level" == "CRITICAL" ]] && analysis="$(build_critical_analysis "$mount_point")"

    send_telegram_message "${icon} <b>${level}: Disk Usage Alert</b>

<b>Server:</b> $(html_escape "$HOSTNAME_VALUE")
<b>Filesystem:</b> $(html_escape "$filesystem")
<b>Mount point:</b> $(html_escape "$mount_point")
<b>Usage:</b> ${usage}%

<pre>$(html_escape "$disk_info")</pre>

${analysis}

<b>Time:</b> $(date '+%Y-%m-%d %H:%M:%S')"
}

send_inode_alert() {
    local level="$1" filesystem="$2" mount_point="$3" usage="$4" inode_info="$5"
    local icon

    [[ "$level" == "CRITICAL" ]] && icon="🔴" || icon="🟠"

    send_telegram_message "${icon} <b>${level}: Inode Usage Alert</b>

<b>Server:</b> $(html_escape "$HOSTNAME_VALUE")
<b>Filesystem:</b> $(html_escape "$filesystem")
<b>Mount point:</b> $(html_escape "$mount_point")
<b>Inode usage:</b> ${usage}%

<pre>$(html_escape "$inode_info")</pre>

<b>Time:</b> $(date '+%Y-%m-%d %H:%M:%S')"
}

check_disk_usage() {
    local filesystem usage_percent mount_point usage level state_file
    local previous_level previous_timestamp disk_info

    while IFS='|' read -r filesystem usage_percent mount_point; do
        usage="${usage_percent%\%}"
        [[ "$usage" =~ ^[0-9]+$ ]] || continue

        level="$(get_alert_level "$usage" "$WARNING_THRESHOLD" "$CRITICAL_THRESHOLD")"
        state_file="$(get_state_file disk "$mount_point")"
        read -r previous_level previous_timestamp < <(read_previous_state "$state_file")
        disk_info="$(df -hP "$mount_point" 2>/dev/null | awk 'NR == 2 {printf "Size: %s\nUsed: %s\nAvailable: %s", $2, $3, $4}')"

        if should_send_alert "$state_file" "$level"; then
            case "$level" in
                WARNING|CRITICAL) send_disk_alert "$level" "$filesystem" "$mount_point" "$usage" "$disk_info" ;;
                OK)
                    if [[ "$previous_level" == "WARNING" || "$previous_level" == "CRITICAL" ]]; then
                        send_recovery_alert "Disk" "$filesystem" "$mount_point" "$usage"
                    fi
                    ;;
            esac
            save_state "$state_file" "$level"
        fi

        log_message "$level" "type=disk | filesystem=${filesystem} | mount=${mount_point} | usage=${usage}%"
    done < <(
        df -P -x tmpfs -x devtmpfs -x squashfs -x overlay -x aufs -x nsfs 2>/dev/null |
            awk 'NR > 1 {print $1 "|" $5 "|" $6}'
    )
}

check_inode_usage() {
    local filesystem usage_percent mount_point usage level state_file
    local previous_level previous_timestamp inode_info

    while IFS='|' read -r filesystem usage_percent mount_point; do
        usage="${usage_percent%\%}"
        [[ "$usage" =~ ^[0-9]+$ ]] || continue

        level="$(get_alert_level "$usage" "$INODE_WARNING_THRESHOLD" "$INODE_CRITICAL_THRESHOLD")"
        state_file="$(get_state_file inode "$mount_point")"
        read -r previous_level previous_timestamp < <(read_previous_state "$state_file")
        inode_info="$(get_inode_info "$mount_point")"

        if should_send_alert "$state_file" "$level"; then
            case "$level" in
                WARNING|CRITICAL) send_inode_alert "$level" "$filesystem" "$mount_point" "$usage" "$inode_info" ;;
                OK)
                    if [[ "$previous_level" == "WARNING" || "$previous_level" == "CRITICAL" ]]; then
                        send_recovery_alert "Inode" "$filesystem" "$mount_point" "$usage"
                    fi
                    ;;
            esac
            save_state "$state_file" "$level"
        fi

        log_message "$level" "type=inode | filesystem=${filesystem} | mount=${mount_point} | usage=${usage}%"
    done < <(
        df -iP -x tmpfs -x devtmpfs -x squashfs -x overlay -x aufs -x nsfs 2>/dev/null |
            awk 'NR > 1 && $5 != "-" {print $1 "|" $5 "|" $6}'
    )
}

main() {
    validate_configuration || exit 1
    acquire_lock
    check_disk_usage
    check_inode_usage
}

main "$@"
