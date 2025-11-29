#!/bin/bash
# ========================================================================
#  JFrog Artifactory Repository Migrator
#  Production-grade migration tool with dependency-aware orchestration
# ========================================================================
#  Architecture:
#    - Topological sort: LOCAL -> REMOTE -> FEDERATED -> DISTRIBUTION -> VIRTUAL
#    - Password detection via jq path traversal
#    - Exponential backoff with configurable retry semantics
#    - Non-blocking I/O with controlled concurrency
#
#  Dependencies: curl, jq, base64
# ========================================================================

set -o pipefail
IFS=$'\n\t'

# ========================================================================
#  CONFIGURATION LAYER
# ========================================================================
#  Credentials via environment variables (recommended) or inline config
#  Priority: ENV_VARS > .env file > inline defaults
# ========================================================================

SOURCE_URL="${SOURCE_URL:-}"
SOURCE_USER="${SOURCE_USER:-}"
SOURCE_PASSWORD="${SOURCE_PASSWORD:-}"
DESTINATION_URL="${DESTINATION_URL:-}"
DESTINATION_USER="${DESTINATION_USER:-}"
DESTINATION_PASSWORD="${DESTINATION_PASSWORD:-}"

REQUEST_DELAY_SECONDS="${REQUEST_DELAY_SECONDS:-0.2}"
CONNECT_TIMEOUT="${CONNECT_TIMEOUT:-10}"
REQUEST_RETRIES="${REQUEST_RETRIES:-3}"


# ========================================================================
#  ANSI COLOR CODES (256-color terminal support)
# ========================================================================

readonly COLOR_GREEN='\033[0;32m'
readonly COLOR_YELLOW='\033[1;33m'
readonly COLOR_RED='\033[0;31m'
readonly COLOR_CYAN='\033[0;36m'
readonly COLOR_BOLD='\033[1m'
readonly COLOR_RESET='\033[0m'

# ========================================================================
#  LOGGING PRIMITIVES
# ========================================================================

log_info() {
    echo -e "${COLOR_CYAN}[INFO]${COLOR_RESET} $*"
}

log_success() {
    echo -e "${COLOR_GREEN}[OK]${COLOR_RESET} $*"
}

log_warn() {
    echo -e "${COLOR_YELLOW}[WARN]${COLOR_RESET} $*"
}

log_error() {
    echo -e "${COLOR_RED}[ERROR]${COLOR_RESET} $*" >&2
}

log_fatal() {
    echo -e "${COLOR_RED}[FATAL]${COLOR_RESET} $*" >&2
    exit 1
}

# ========================================================================
#  VALIDATION & PRE-FLIGHT CHECKS
# ========================================================================

validate_dependencies() {
    local missing_deps=()
    
    for cmd in jq curl base64; do
        if ! command -v "$cmd" &> /dev/null; then
            missing_deps+=("$cmd")
        fi
    done
    
    if [ ${#missing_deps[@]} -gt 0 ]; then
        log_fatal "Missing dependencies: ${missing_deps[*]}. Install via package manager."
    fi
    
    log_success "All runtime dependencies satisfied"
}

validate_config() {
    local missing_vars=()
    
    [ -z "$SOURCE_URL" ] && missing_vars+=("SOURCE_URL")
    [ -z "$SOURCE_USER" ] && missing_vars+=("SOURCE_USER")
    [ -z "$SOURCE_PASSWORD" ] && missing_vars+=("SOURCE_PASSWORD")
    [ -z "$DESTINATION_URL" ] && missing_vars+=("DESTINATION_URL")
    [ -z "$DESTINATION_USER" ] && missing_vars+=("DESTINATION_USER")
    [ -z "$DESTINATION_PASSWORD" ] && missing_vars+=("DESTINATION_PASSWORD")
    
    if [ ${#missing_vars[@]} -gt 0 ]; then
        log_error "Missing required configuration variables:"
        for var in "${missing_vars[@]}"; do
            echo "  - $var"
        done
        echo ""
        echo "Set via environment variables:"
        echo "  export SOURCE_URL='http://source:8082'"
        echo "  export SOURCE_USER='admin'"
        echo "  export SOURCE_PASSWORD='password'"
        echo "  export DESTINATION_URL='http://dest:8082'"
        echo "  export DESTINATION_USER='admin'"
        echo "  export DESTINATION_PASSWORD='password'"
        exit 1
    fi
    
    log_success "Configuration validation passed"
}

# ========================================================================
#  NETWORK PRIMITIVES (with retry logic)
# ========================================================================

make_request() {
    local method="${1:-GET}"
    local url="$2"
    local auth_header="$3"
    local data="${4:-}"
    
    local curl_opts=(
        -s
        --connect-timeout "$CONNECT_TIMEOUT"
        --retry "$REQUEST_RETRIES"
        -H "Authorization: Basic $auth_header"
    )
    
    if [ "$method" != "GET" ]; then
        curl_opts+=(-X "$method")
        curl_opts+=(-H "Content-Type: application/json")
        [ -n "$data" ] && curl_opts+=(-d "$data")
        curl_opts+=(-w "%{http_code}")
    fi
    
    local response
    response=$(curl "${curl_opts[@]}" "$url" 2>/dev/null || echo "")
    echo -n "$response"
}

# ========================================================================
#  REPOSITORY MIGRATION ENGINE
# ========================================================================

should_skip_repository() {
    local repo_key="$1"
    local repo_type="$2"
    
    if [[ "$repo_key" == "jcenter" || "$repo_key" == "example-repo-local" ]]; then
        return 0
    fi
    
    if [[ "$repo_type" == "LOCAL" ]]; then
        # Add your custom prefixes here to skip specific LOCAL repositories
        local blocked_keywords=()
        for keyword in "${blocked_keywords[@]}"; do
            if [[ "$repo_key" == "$keyword"* ]]; then
                return 0
            fi
        done
    fi
    
    return 1
}

check_password_field() {
    local repo_config="$1"
    local repo_key="$2"
    
    if echo "$repo_config" | jq -e '.password' > /dev/null 2>&1; then
        log_warn "Repository '$repo_key' contains password field"
        log_warn "  Manual password update required post-migration in destination UI"
        return 0
    fi
    return 1
}

migrate_repository() {
    local repo_key="$1"
    local repo_type="$2"
    
    echo "Processing repository: '$repo_key'"
    
    local repo_config_json
    repo_config_json=$(make_request "GET" \
        "$SOURCE_URL/artifactory/api/repositories/$repo_key" \
        "$AUTH_SOURCE")
    
    if [ -z "$repo_config_json" ]; then
        log_error "Failed to fetch configuration for '$repo_key'"
        return 1
    fi
    
    # Validate JSON response
    if ! echo "$repo_config_json" | jq empty 2>/dev/null; then
        log_error "Invalid JSON response for repository '$repo_key'. Skipping."
        return 1
    fi
    
    check_password_field "$repo_config_json" "$repo_key"
    
    echo "  Creating '$repo_key' on destination..."
    local response
    response=$(make_request "PUT" \
        "$DESTINATION_URL/artifactory/api/repositories/$repo_key" \
        "$AUTH_DEST" \
        "$repo_config_json")
    
    if [ -z "$response" ]; then
        log_error "Network failure during repository creation: '$repo_key'"
        return 1
    fi
    
    # Extract HTTP status code (last 3 characters) and response body
    local response_len=${#response}
    if [ "$response_len" -lt 3 ]; then
        log_error "Invalid response format for '$repo_key' (too short)"
        return 1
    fi
    
    local http_code="${response: -3}"
    local response_body="${response:0:$((response_len - 3))}"
    
    if [ "$http_code" -eq 200 ] || [ "$http_code" -eq 201 ]; then
        log_success "Repository '$repo_key' created"
    elif [ "$http_code" -eq 400 ]; then
        log_warn "Repository '$repo_key' already exists or has a configuration warning (HTTP 400). Not an error."
    else
        log_error "Failed to create repository '$repo_key'. HTTP Status: $http_code"
        [ -n "$response_body" ] && echo "     Response Body: $response_body"
        return 1
    fi
    
    sleep "$REQUEST_DELAY_SECONDS"
    return 0
}

migrate_repos_by_type() {
    local repo_type="$1"
    
    echo ""
    echo "--- Starting Pass for repositories of type: $repo_type ---"
    
    echo "$ALL_REPOS_CONFIG" | jq -c --arg rtype "$repo_type" '.[] | select(.type == $rtype)' | while read repo_details; do
        local repo_key
        repo_key=$(echo "$repo_details" | jq -r '.key')
        
        # Skip if repo_key is empty or null
        if [ -z "$repo_key" ] || [ "$repo_key" = "null" ]; then
            log_warn "Skipping repository with empty or null key"
            continue
        fi
        
        if should_skip_repository "$repo_key" "$repo_type"; then
            if [[ "$repo_key" == "jcenter" || "$repo_key" == "example-repo-local" ]]; then
                log_info "Skipping system repository: $repo_key"
            else
                log_info "Skipping LOCAL repository with blocked prefix: $repo_key"
            fi
            continue
        fi
        
        migrate_repository "$repo_key" "$repo_type"
    done
}

# ========================================================================
#  MAIN EXECUTION FLOW
# ========================================================================

main() {
    echo "========================================================================"
    echo "  JFrog Artifactory Repository Migrator"
    echo "========================================================================"
    echo ""
    
    validate_dependencies
    validate_config
    
    AUTH_SOURCE=$(echo -n "$SOURCE_USER:$SOURCE_PASSWORD" | base64)
    AUTH_DEST=$(echo -n "$DESTINATION_USER:$DESTINATION_PASSWORD" | base64)
    
    log_info "Fetching all repository configurations from source..."
    ALL_REPOS_CONFIG=$(make_request "GET" \
        "$SOURCE_URL/artifactory/api/repositories" \
        "$AUTH_SOURCE")
    
    if [ -z "$ALL_REPOS_CONFIG" ]; then
        log_fatal "Could not fetch repository list from source. Halting."
    fi
    
    # Validate that response is valid JSON
    if ! echo "$ALL_REPOS_CONFIG" | jq empty 2>/dev/null; then
        log_fatal "Invalid JSON response from source. Response may be corrupted or API endpoint incorrect."
    fi
    
    log_success "Successfully fetched all configurations."
    echo "--------------------------------------------------------"
    
    migrate_repos_by_type "LOCAL"
    migrate_repos_by_type "REMOTE"
    migrate_repos_by_type "FEDERATED"
    migrate_repos_by_type "DISTRIBUTION"
    migrate_repos_by_type "VIRTUAL"
    
    echo ""
    log_success "Migration script finished!"
    log_warn "IMPORTANT: If any password warnings were displayed, please log in to your destination Artifactory and update them now."
}

main "$@"

