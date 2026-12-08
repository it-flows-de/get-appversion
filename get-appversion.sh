#!/usr/bin/env bash
#===============================================================================
# Name:         get-appversion.sh
# Author:       flo.alt@it-flows.de
# Date:         2026-12-08
# Purpose:      Determine the current released version of applications from the
#               version info of their official installer download and publish
#               it as latest.json (plus one <app>.txt per app) for other
#               scripts, e.g. monitoring checks. The installer is only
#               downloaded again when its HTTP headers change.
# Usage:        get-appversion.sh [--help] [--dry-run] [--app NAME]
#                 --help      show this text
#                 --dry-run   check and log, but write no output files, no
#                             state and no marker; the result is printed
#                 --app NAME  process only this app from the config
# Requires:     bash, curl, jq, exiftool (libimage-exiftool-perl), flock,
#               sha256sum, sort -V, osslsigncode (only if APP_SIGNER is set);
#               runs as root (cron)
# Exit codes:   0 ok | 1 error | 2 usage | 3 config | 4 already running
#               5 at least one app failed (previous result stays published)
#===============================================================================

set -euo pipefail

VERSION="1.0.0"
REQUIRED_CONFIG_VERSION="1"

# The only paths derived in the script: its own directory and, by convention,
# the config next to it. Every other path comes from the config.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_NAME="$(basename "${BASH_SOURCE[0]}" .sh)"
CONFIG_FILE="${SCRIPT_DIR}/${SCRIPT_NAME}.config"

# --- Exit codes ---
EXIT_OK=0
EXIT_ERROR=1
EXIT_USAGE=2
EXIT_CONFIG=3
EXIT_LOCKED=4
EXIT_APP_FAILED=5

# --- Options ---
DRY_RUN=0
ONLY_APP=""

# Per-app settings are bash associative arrays. They are declared here so that
# the config can simply assign APP_URL["name"]="..." and so that lookups of
# unset apps are safe under "set -u".
declare -A APP_URL=()
declare -A APP_MAJOR=()
declare -A APP_SIGNER=()
declare -A APP_VERSION_FIELD=()

# Working directory for downloads and the working copy of the state (removed on exit)
TMP_DIR=""
WORK_STATE=""

# Print the header of this file as help text
usage() {
    awk 'NR > 1 && /^#====/ { n++; next } n == 1 { sub(/^# ?/, ""); print } n >= 2 { exit }' \
        "${BASH_SOURCE[0]}"
}

# Parse options first, so that --help works without a config
while [[ $# -gt 0 ]]; do
    case "$1" in
        --help|-h)
            usage
            exit "${EXIT_OK}"
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --app)
            if [[ $# -lt 2 || -z "${2:-}" ]]; then
                echo "Option --app needs a name" >&2
                exit "${EXIT_USAGE}"
            fi
            ONLY_APP="$2"
            shift 2
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage >&2
            exit "${EXIT_USAGE}"
            ;;
    esac
done

# Write one log line with timestamp and level.
# Before the config is loaded there is no LOG_FILE yet, so fall back to stderr.
log() {
    local line
    line="$(printf '%s [%s] %s' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" "$2")"
    if [[ -n "${LOG_FILE:-}" ]]; then
        printf '%s\n' "${line}" >> "${LOG_FILE}"
    else
        printf '%s\n' "${line}" >&2
    fi
}

# Log an error and terminate with the given exit code
die() {
    log "ERROR" "$2"
    exit "$1"
}

# Abort unless file exists and has the expected octal permissions.
# With a third argument "root" the file must also be owned by root:root
# (used for secrets files; this script has none, the config only gets the
# permission check).
check_file() {
    local file="$1" expected="$2" need_owner="${3:-}" actual owner
    [[ -f "${file}" ]] || die "${EXIT_CONFIG}" "Missing file: ${file}"
    if [[ "${need_owner}" == "root" ]]; then
        owner="$(stat -c '%U:%G' "${file}")"
        [[ "${owner}" == "root:root" ]] \
            || die "${EXIT_CONFIG}" "Wrong owner on ${file}: ${owner} (expected root:root)"
    fi
    actual="$(stat -c '%a' "${file}")"
    [[ "${actual}" == "${expected}" ]] \
        || die "${EXIT_CONFIG}" "Wrong permissions on ${file}: ${actual} (expected ${expected})"
}

# Always remove the temp directory and log the end of the run with the exit code
# (called via trap, which shellcheck does not see)
# shellcheck disable=SC2329
on_exit() {
    local rc=$?
    if [[ -n "${TMP_DIR}" && -d "${TMP_DIR}" ]]; then
        rm -rf "${TMP_DIR}"
    fi
    log "INFO" "END (exit ${rc})"
}

# Current time in UTC, ISO 8601
now_utc() {
    date -u '+%Y-%m-%dT%H:%M:%SZ'
}

# Remove leading and trailing whitespace
trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "${s}"
}

# Read one field of one app from the working state (empty if not present)
state_get() {
    jq -r --arg a "$1" --arg k "$2" '.apps[$a][$k] // empty' "${WORK_STATE}"
}

# Store the result of one app in the working state
# Arguments: app version firstSeen checkedAt sha256 sourceToken
state_put() {
    local tmp="${WORK_STATE}.new"
    jq --arg a "$1" --arg v "$2" --arg f "$3" --arg c "$4" --arg s "$5" --arg t "$6" \
        '.schema = 1 | .apps[$a] = {version: $v, firstSeen: $f, checkedAt: $c, sha256: $s, sourceToken: $t}' \
        "${WORK_STATE}" > "${tmp}"
    mv -f "${tmp}" "${WORK_STATE}"
}

# Write stdin to a file atomically: temp file in the same directory, set the
# permissions, then rename. Readers never see a half-written file.
# Arguments: destination mode
write_atomic() {
    local dst="$1" mode="$2" tmp
    tmp="$(mktemp "$(dirname "${dst}")/.$(basename "${dst}").XXXXXX")"
    cat > "${tmp}"
    chmod "${mode}" "${tmp}"
    mv -f "${tmp}" "${dst}"
}

# Ask the server for the headers of the installer (no download) and build a
# change token from the ones that identify the file. Prints nothing if the
# request fails or none of the headers is present.
# Arguments: app url
get_token() {
    local app="$1" url="$2" headers line etag="" lastmod="" length=""
    if ! headers="$(curl "${CURL_ARGS[@]}" --head --max-time "${HEAD_TIMEOUT}" "${url}" 2>&1)"; then
        log "WARN" "${app}: header request failed"
        return 0
    fi
    while IFS= read -r line; do
        line="${line%$'\r'}"
        case "${line,,}" in
            # A new status line starts a new response (redirect): forget the earlier headers
            http/*)           etag=""; lastmod=""; length="" ;;
            etag:*)           etag="$(trim "${line#*:}")" ;;
            last-modified:*)  lastmod="$(trim "${line#*:}")" ;;
            content-length:*) length="$(trim "${line#*:}")" ;;
        esac
    done <<< "${headers}"
    if [[ -n "${etag}${lastmod}${length}" ]]; then
        printf 'etag=%s;last-modified=%s;length=%s' "${etag}" "${lastmod}" "${length}"
    fi
}

# Process one app: header check, download if needed, signature, version.
# Returns 0 on success and 1 on failure; on failure the previous result of the
# app stays untouched in the state.
process_app() {
    local app="$1"
    local url="${APP_URL[${app}]}"
    local major="${APP_MAJOR[${app}]:-}"
    local signer="${APP_SIGNER[${app}]:-}"
    local field="${APP_VERSION_FIELD[${app}]:-${VERSION_FIELD}}"
    local prev_version prev_first prev_token prev_sha
    local token now file out version first sha lowest

    prev_version="$(state_get "${app}" version)"
    prev_first="$(state_get "${app}" firstSeen)"
    prev_token="$(state_get "${app}" sourceToken)"
    prev_sha="$(state_get "${app}" sha256)"
    now="$(now_utc)"

    # Step 1: cheap header check. Same headers as last time means the same file.
    token="$(get_token "${app}" "${url}")"
    if [[ -n "${token}" && -n "${prev_version}" && "${token}" == "${prev_token}" ]]; then
        log "INFO" "${app}: unchanged (${prev_version}), source headers identical, no download"
        state_put "${app}" "${prev_version}" "${prev_first}" "${now}" "${prev_sha}" "${token}"
        return 0
    fi
    if [[ -z "${token}" ]]; then
        log "WARN" "${app}: no usable headers (ETag, Last-Modified, Content-Length), downloading on every run"
    fi

    # Step 2: download the installer into the temp directory
    log "INFO" "${app}: downloading installer"
    file="${TMP_DIR}/${app}.bin"
    if ! out="$(curl "${CURL_ARGS[@]}" --max-time "${DOWNLOAD_TIMEOUT}" \
            --max-filesize "$((MAX_DOWNLOAD_MB * 1024 * 1024))" -o "${file}" "${url}" 2>&1)"; then
        log "ERROR" "${app}: download failed: ${out}"
        return 1
    fi

    # Step 3: optional signature check
    if [[ -n "${signer}" ]]; then
        if ! out="$(osslsigncode verify -CAfile "${CA_BUNDLE}" -in "${file}" 2>&1)"; then
            log "ERROR" "${app}: signature verification failed: $(head -n 3 <<< "${out}" | tr '\n' ' ')"
            return 1
        fi
        if ! grep -qF -- "${signer}" <<< "${out}"; then
            log "ERROR" "${app}: signer '${signer}' not found in the signature"
            return 1
        fi
    fi

    # Step 4: read the version from the file
    version="$(trim "$(exiftool -s3 "-${field}" "${file}" 2>/dev/null || true)")"
    if [[ ! "${version}" =~ ^[0-9]+(\.[0-9]+){1,3}$ ]]; then
        log "ERROR" "${app}: no usable version in field ${field} (got '${version}')"
        return 1
    fi
    if [[ -n "${major}" && "${version%%.*}" != "${major}" ]]; then
        log "ERROR" "${app}: version ${version} does not match expected major ${major}, rejected"
        return 1
    fi

    # Step 5: never go backwards. A lower version than published is rejected.
    if [[ -n "${prev_version}" ]]; then
        lowest="$(printf '%s\n%s\n' "${prev_version}" "${version}" | sort -V | head -n 1)"
        if [[ "${lowest}" != "${prev_version}" ]]; then
            log "ERROR" "${app}: version ${version} is lower than published ${prev_version}, rejected (delete ${STATE_FILE} to reset)"
            return 1
        fi
    fi

    # Step 6: first-seen time stays while the version stays
    first="${now}"
    if [[ "${version}" == "${prev_version}" && -n "${prev_first}" ]]; then
        first="${prev_first}"
    fi
    sha="$(sha256sum "${file}" | cut -d ' ' -f 1)"
    state_put "${app}" "${version}" "${first}" "${now}" "${sha}" "${token}"

    if [[ "${version}" == "${prev_version}" ]]; then
        log "INFO" "${app}: version ${version} (unchanged)"
    elif [[ -n "${prev_version}" ]]; then
        log "INFO" "${app}: NEW version ${version} (was ${prev_version})"
    else
        log "INFO" "${app}: version ${version} (first run)"
    fi
    rm -f "${file}"
    return 0
}

# Publish the working state: private state file, latest.json and <app>.txt.
# With --dry-run only print the result.
publish() {
    local json app version
    json="$(jq --arg g "$(now_utc)" \
        '{schema: 1, generatedAt: $g, apps: (.apps | map_values(del(.sourceToken)))}' "${WORK_STATE}")"

    if (( DRY_RUN )); then
        log "INFO" "dry-run: nothing written, result follows on stdout"
        printf '%s\n' "${json}"
        return 0
    fi

    write_atomic "${STATE_FILE}" 600 < "${WORK_STATE}"
    printf '%s\n' "${json}" | write_atomic "${OUTPUT_DIR}/${JSON_NAME}" "${OUTPUT_MODE}"
    log "INFO" "published ${OUTPUT_DIR}/${JSON_NAME}"

    if [[ "${WRITE_TXT}" == "yes" ]]; then
        while IFS=' ' read -r app version; do
            printf '%s\n' "${version}" | write_atomic "${OUTPUT_DIR}/${app}.txt" "${OUTPUT_MODE}"
        done < <(jq -r '.apps | to_entries[] | "\(.key) \(.value.version)"' "${WORK_STATE}")
    fi

    # An app that was removed from the config must not keep a stale <app>.txt
    for app in "${REMOVED_APPS[@]}"; do
        if [[ -f "${OUTPUT_DIR}/${app}.txt" ]]; then
            rm -f -- "${OUTPUT_DIR}/${app}.txt"
            log "INFO" "removed ${OUTPUT_DIR}/${app}.txt (app no longer in config)"
        fi
    done
}

# --- Startup ---
trap on_exit EXIT

# Load config (SCRIPT_DIR and SCRIPT_NAME are available inside it)
check_file "${CONFIG_FILE}" 660
# shellcheck source=/dev/null
source "${CONFIG_FILE}"

# Config must match the version this script expects
[[ "${CONFIG_VERSION:-}" == "${REQUIRED_CONFIG_VERSION}" ]] \
    || die "${EXIT_CONFIG}" "CONFIG_VERSION '${CONFIG_VERSION:-unset}' does not match required '${REQUIRED_CONFIG_VERSION}'"

log "INFO" "START (version ${VERSION})"

# Prevent parallel runs (LOCK_FILE comes from the config)
[[ -n "${LOCK_FILE:-}" ]] || die "${EXIT_CONFIG}" "Config value LOCK_FILE is missing or empty"
exec 9>"${LOCK_FILE}"
flock -n 9 || die "${EXIT_LOCKED}" "Another instance is already running"

# --- Validate the config ---
for var in OUTPUT_DIR JSON_NAME WRITE_TXT OUTPUT_MODE HEAD_TIMEOUT DOWNLOAD_TIMEOUT \
        MAX_DOWNLOAD_MB VERSION_FIELD CA_BUNDLE STATE_FILE MARKER_FILE; do
    [[ -n "${!var:-}" ]] || die "${EXIT_CONFIG}" "Config value ${var} is missing or empty"
done
[[ "${WRITE_TXT}" == "yes" || "${WRITE_TXT}" == "no" ]] \
    || die "${EXIT_CONFIG}" "WRITE_TXT must be yes or no"
[[ "${OUTPUT_MODE}" =~ ^[0-7]{3,4}$ ]] || die "${EXIT_CONFIG}" "OUTPUT_MODE must be an octal number like 644"
for var in HEAD_TIMEOUT DOWNLOAD_TIMEOUT MAX_DOWNLOAD_MB; do
    [[ "${!var}" =~ ^[0-9]+$ ]] || die "${EXIT_CONFIG}" "${var} must be a number"
done
[[ "$(declare -p APPS 2>/dev/null || true)" == "declare -a"* && ${#APPS[@]} -gt 0 ]] \
    || die "${EXIT_CONFIG}" "APPS must be a non-empty array"
for app in "${APPS[@]}"; do
    [[ "${app}" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || die "${EXIT_CONFIG}" "Invalid app name '${app}' (allowed: a-z 0-9 - _)"
    [[ "${APP_URL[${app}]:-}" == https://* ]] || die "${EXIT_CONFIG}" "APP_URL for '${app}' is missing or not an https URL"
done
if [[ -n "${ONLY_APP}" ]]; then
    printf '%s\n' "${APPS[@]}" | grep -qxF -- "${ONLY_APP}" \
        || die "${EXIT_USAGE}" "--app ${ONLY_APP}: not listed in APPS"
fi
[[ -d "${OUTPUT_DIR}" ]] || die "${EXIT_CONFIG}" "OUTPUT_DIR does not exist: ${OUTPUT_DIR}"
if (( ! DRY_RUN )); then
    [[ -w "${OUTPUT_DIR}" ]] || die "${EXIT_CONFIG}" "OUTPUT_DIR is not writable: ${OUTPUT_DIR}"
fi

# Check the tools this run needs
for tool in curl jq exiftool sha256sum sort mktemp; do
    command -v "${tool}" > /dev/null || die "${EXIT_ERROR}" "Required tool not found: ${tool}"
done
for app in "${APPS[@]}"; do
    if [[ -n "${APP_SIGNER[${app}]:-}" ]]; then
        command -v osslsigncode > /dev/null || die "${EXIT_ERROR}" "Required tool not found: osslsigncode (APP_SIGNER is set)"
        break
    fi
done

# Common curl options: https only, TLS 1.2 or newer, follow redirects, fail on HTTP errors
CURL_ARGS=(--silent --show-error --location --fail --proto '=https' --proto-redir '=https' --tlsv1.2)
if [[ -n "${USER_AGENT:-}" ]]; then
    CURL_ARGS+=(--user-agent "${USER_AGENT}")
fi

# --- Main logic ---
TMP_DIR="$(mktemp -d)"
WORK_STATE="${TMP_DIR}/state.json"

# Working copy of the state, limited to the apps that are configured.
# Apps that are in the state but no longer in the config are remembered in
# REMOVED_APPS, so that their <app>.txt can be removed when publishing.
REMOVED_APPS=()
if [[ -f "${STATE_FILE}" ]]; then
    names_json="$(printf '%s\n' "${APPS[@]}" | jq -R . | jq -s -c .)"
    jq --argjson n "${names_json}" \
        '.apps |= with_entries(select(.key as $k | $n | index($k)))' "${STATE_FILE}" > "${WORK_STATE}" \
        || die "${EXIT_ERROR}" "State file is not valid JSON: ${STATE_FILE} (delete it to reset)"
    mapfile -t REMOVED_APPS < <(jq -r --argjson n "${names_json}" \
        '.apps | keys[] | select(. as $k | $n | index($k) | not)' "${STATE_FILE}")
else
    printf '{"schema":1,"apps":{}}\n' > "${WORK_STATE}"
fi

failed=0
for app in "${APPS[@]}"; do
    if [[ -n "${ONLY_APP}" && "${app}" != "${ONLY_APP}" ]]; then
        continue
    fi
    process_app "${app}" || failed=$((failed + 1))
done

publish

if (( failed > 0 )); then
    die "${EXIT_APP_FAILED}" "${failed} app(s) failed, the previous result stays published for them"
fi

# --- Success: write marker as the very last step (MARKER_FILE from config) ---
if (( ! DRY_RUN )); then
    date '+%Y-%m-%d %H:%M:%S' > "${MARKER_FILE}"
fi
exit "${EXIT_OK}"
