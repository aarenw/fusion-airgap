#!/bin/bash
#
# update-pullsecret.sh
#
# Updates the OpenShift global pull secret to include IBM Entitled Registry (cp.icr.io)
# credentials, enabling the cluster to pull IBM Fusion container images.
#
# Reference: IBM Fusion 2.13.0 Documentation
# https://www.ibm.com/docs/en/fusion-software/2.13.0?topic=prerequisites-creating-image-pull-secret
#
# Usage:
#   ./update-pullsecret.sh --entitlement-key <KEY> [--server <API_URL>] [--verify-only] [--dry-run]
#

set -euo pipefail

readonly IBM_REGISTRY="cp.icr.io"
readonly IBM_USERNAME="cp"
readonly PULL_SECRET_NS="openshift-config"
readonly PULL_SECRET_NAME="pull-secret"
readonly TEMP_DIR=$(mktemp -d)

trap 'rm -rf "${TEMP_DIR}"' EXIT

usage() {
    cat <<'EOF'
Usage: update-pullsecret.sh [OPTIONS]

Updates the OpenShift global pull secret to enable authentication with
the IBM Entitled Registry (cp.icr.io).

Options:
  --entitlement-key KEY   IBM Entitlement Key (required unless --verify-only)
                          Can also be set via IBM_ENTITLEMENT_KEY env var
  --server URL            OpenShift API server URL (e.g. https://api.example.com:6443)
  --token TOKEN           OpenShift API token for login
  --kubeadmin-password PW Login as kubeadmin with this password
  --verify-only           Only verify current pull secret, do not modify
  --dry-run               Show what would be done without applying changes
  --backup                Save a backup of the current pull secret before updating
  --add-registry REG      Add credentials for an additional registry (can be repeated)
  -h, --help              Show this help message

Environment Variables:
  IBM_ENTITLEMENT_KEY     IBM Entitlement Key (alternative to --entitlement-key)
  KUBECONFIG              Path to kubeconfig file

Examples:
  # Update pull secret with entitlement key
  ./update-pullsecret.sh --entitlement-key <YOUR_KEY>

  # Login to cluster and update
  ./update-pullsecret.sh --server https://api.cluster.example.com:6443 \
    --kubeadmin-password <PASSWORD> --entitlement-key <YOUR_KEY>

  # Verify current pull secret contains IBM registry
  ./update-pullsecret.sh --verify-only

  # Dry run to preview changes
  ./update-pullsecret.sh --entitlement-key <YOUR_KEY> --dry-run

  # Backup before updating and also add icr.io
  ./update-pullsecret.sh --entitlement-key <YOUR_KEY> --backup --add-registry icr.io
EOF
    exit 0
}

log_info() {
    echo "[INFO]  $(date '+%Y-%m-%d %H:%M:%S')  $*"
}

log_warn() {
    echo "[WARN]  $(date '+%Y-%m-%d %H:%M:%S')  $*" >&2
}

log_error() {
    echo "[ERROR] $(date '+%Y-%m-%d %H:%M:%S')  $*" >&2
}

check_prerequisites() {
    local missing=()
    for cmd in oc jq base64; do
        if ! command -v "${cmd}" &>/dev/null; then
            missing+=("${cmd}")
        fi
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        log_error "Missing required tools: ${missing[*]}"
        log_error "Install them before running this script."
        log_error "  - oc: https://mirror.openshift.com/pub/openshift-v4/clients/ocp/"
        log_error "  - jq: https://stedolan.github.io/jq/download/"
        exit 1
    fi
}

oc_login() {
    local server="$1"
    local token="${2:-}"
    local password="${3:-}"

    if [[ -n "${token}" ]]; then
        log_info "Logging in to ${server} with token..."
        oc login --token="${token}" --server="${server}" --insecure-skip-tls-verify=true
    elif [[ -n "${password}" ]]; then
        log_info "Logging in to ${server} as kubeadmin..."
        oc login -u kubeadmin -p "${password}" --server="${server}" --insecure-skip-tls-verify=true
    fi
}

verify_oc_connection() {
    if ! oc whoami &>/dev/null; then
        log_error "Not logged in to OpenShift. Use --server with --token or --kubeadmin-password, or login manually first."
        exit 1
    fi
    local user
    user=$(oc whoami)
    local api_url
    api_url=$(oc whoami --show-server)
    log_info "Connected to ${api_url} as ${user}"
}

get_current_pull_secret() {
    local output_file="$1"
    log_info "Extracting current global pull secret..."
    oc get secret/"${PULL_SECRET_NAME}" -n "${PULL_SECRET_NS}" -ojson \
        | jq -r '.data[".dockerconfigjson"]' \
        | base64 -d \
        > "${output_file}"

    local registry_count
    registry_count=$(jq '.auths | keys | length' "${output_file}")
    log_info "Current pull secret contains ${registry_count} registry entries."
}

check_registry_exists() {
    local pull_secret_file="$1"
    local registry="$2"
    jq -e --arg reg "${registry}" '.auths[$reg] // empty' "${pull_secret_file}" &>/dev/null
}

list_registries() {
    local pull_secret_file="$1"
    jq -r '.auths | keys[]' "${pull_secret_file}"
}

create_registry_auth() {
    local username="$1"
    local password="$2"
    echo -n "${username}:${password}" | base64
}

add_registry_to_pullsecret() {
    local pull_secret_file="$1"
    local registry="$2"
    local auth_b64="$3"
    local output_file="$4"

    jq --arg reg "${registry}" \
       --arg auth "${auth_b64}" \
       '.auths[$reg] = {"auth": $auth, "email": ""}' \
       "${pull_secret_file}" > "${output_file}"
}

apply_pull_secret() {
    local config_file="$1"
    log_info "Applying updated pull secret to the cluster..."
    oc set data secret/"${PULL_SECRET_NAME}" -n "${PULL_SECRET_NS}" \
        --from-file=.dockerconfigjson="${config_file}"
    log_info "Pull secret updated successfully."
}

verify_pull_secret() {
    local registries=("$@")
    log_info "Verifying pull secret..."

    local current_secret="${TEMP_DIR}/verify_secret.json"
    get_current_pull_secret "${current_secret}"

    local all_ok=true
    for registry in "${registries[@]}"; do
        if check_registry_exists "${current_secret}" "${registry}"; then
            log_info "  [OK] ${registry} is present in the pull secret."
        else
            log_warn "  [MISSING] ${registry} is NOT present in the pull secret."
            all_ok=false
        fi
    done

    if ${all_ok}; then
        log_info "All specified registries are present in the global pull secret."
    else
        log_warn "Some registries are missing from the pull secret."
        return 1
    fi

    echo ""
    log_info "All registries in the current pull secret:"
    list_registries "${current_secret}" | while read -r reg; do
        echo "    - ${reg}"
    done
}

backup_pull_secret() {
    local backup_file
    backup_file="pullsecret-backup-$(date '+%Y%m%d-%H%M%S').json"
    log_info "Backing up current pull secret to ${backup_file}..."
    get_current_pull_secret "${backup_file}"
    log_info "Backup saved: ${backup_file}"
}

main() {
    local entitlement_key="${IBM_ENTITLEMENT_KEY:-}"
    local server=""
    local token=""
    local password=""
    local verify_only=false
    local dry_run=false
    local do_backup=false
    local additional_registries=()

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --entitlement-key)
                entitlement_key="$2"; shift 2 ;;
            --server)
                server="$2"; shift 2 ;;
            --token)
                token="$2"; shift 2 ;;
            --kubeadmin-password)
                password="$2"; shift 2 ;;
            --verify-only)
                verify_only=true; shift ;;
            --dry-run)
                dry_run=true; shift ;;
            --backup)
                do_backup=true; shift ;;
            --add-registry)
                additional_registries+=("$2"); shift 2 ;;
            -h|--help)
                usage ;;
            *)
                log_error "Unknown option: $1"
                echo "Run with --help for usage information."
                exit 1 ;;
        esac
    done

    check_prerequisites

    if [[ -n "${server}" ]]; then
        oc_login "${server}" "${token}" "${password}"
    fi
    verify_oc_connection

    local all_registries=("${IBM_REGISTRY}")
    for reg in "${additional_registries[@]+"${additional_registries[@]}"}"; do
        all_registries+=("${reg}")
    done

    if ${verify_only}; then
        verify_pull_secret "${all_registries[@]}"
        exit $?
    fi

    if [[ -z "${entitlement_key}" ]]; then
        log_error "IBM Entitlement Key is required."
        log_error "Provide via --entitlement-key or set IBM_ENTITLEMENT_KEY env var."
        log_error "Obtain your key from: https://myibm.ibm.com/products-services/containerlibrary"
        exit 1
    fi

    if ${do_backup}; then
        backup_pull_secret
    fi

    local current_secret="${TEMP_DIR}/current_config.json"
    get_current_pull_secret "${current_secret}"

    if check_registry_exists "${current_secret}" "${IBM_REGISTRY}"; then
        log_warn "${IBM_REGISTRY} already exists in the pull secret. It will be updated."
    fi

    local auth_b64
    auth_b64=$(create_registry_auth "${IBM_USERNAME}" "${entitlement_key}")

    local updated_secret="${current_secret}"
    local temp_output="${TEMP_DIR}/updated_config.json"

    log_info "Adding ${IBM_REGISTRY} (username: ${IBM_USERNAME})..."
    add_registry_to_pullsecret "${updated_secret}" "${IBM_REGISTRY}" "${auth_b64}" "${temp_output}"
    cp "${temp_output}" "${updated_secret}"

    for reg in "${additional_registries[@]+"${additional_registries[@]}"}"; do
        log_info "Adding ${reg} (username: ${IBM_USERNAME})..."
        add_registry_to_pullsecret "${updated_secret}" "${reg}" "${auth_b64}" "${temp_output}"
        cp "${temp_output}" "${updated_secret}"
    done

    local new_count
    new_count=$(jq '.auths | keys | length' "${updated_secret}")
    log_info "Updated pull secret will contain ${new_count} registry entries."

    if ${dry_run}; then
        log_info "[DRY RUN] Would update pull secret with the following registries:"
        list_registries "${updated_secret}" | while read -r reg; do
            echo "    - ${reg}"
        done
        log_info "[DRY RUN] No changes applied."
        exit 0
    fi

    apply_pull_secret "${updated_secret}"

    echo ""
    log_info "Verifying the update..."
    verify_pull_secret "${all_registries[@]}"

    echo ""
    log_info "Done. The MachineConfigOperator will roll out the updated pull secret to all nodes."
    log_info "Monitor node rollout with: oc get mcp"
}

main "$@"
