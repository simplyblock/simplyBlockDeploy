#!/bin/bash
set -exo pipefail

# KEY_PATH first, then KEY_NAME, then the old name.
#
# simplyblock-us-east-2.pem is not a credential any more: the lab nodes'
# authorized_keys are managed by infra, which strips every key it did not
# provision, and that one is gone for good. Naming it directly still resolves --
# the file is on the runner -- so the failure is not "no key" but a key that
# loads and then does not authenticate, which reads like a node problem.
#
# The pipelines install the surviving key from a secret and export KEY_PATH, so
# honouring it is all this needs. The old name stays last so a developer running
# by hand against a lab that still authorises it is unaffected.
KEY="${KEY_PATH:-${KEY_NAME:+$HOME/.ssh/$KEY_NAME}}"
KEY="${KEY:-$HOME/.ssh/simplyblock-us-east-2.pem}"

# The same credential chain the pipelines use, for the same reason: the lab is
# mid-migration and no single credential is reliable. ssh tries each -i in turn,
# so listing them all is the fallback; sshpass only supplies a password when one
# is actually prompted for, so wrapping a command whose key works costs nothing.
#
# Order: the CI key the run installed, then simplyblock-us-east-2.pem while some
# nodes still authorise it, then a developer's own keys, then the password.
# Bootstrap used a single -i and died on the first refusal -- which is what
# "Permission denied (publickey...)" against 192.168.10.210 was, on a host where
# the pem would have worked.
SSH_IDS=""
for _cand in "${KEY_PATH:-}" "${KEY_NAME:+$HOME/.ssh/$KEY_NAME}"              "$HOME/.ssh/simplyblock-us-east-2.pem"              "$HOME/.ssh/id_ed25519" "$HOME/.ssh/id_rsa"; do
    [ -n "$_cand" ] && [ -f "$_cand" ] || continue
    case " $SSH_IDS " in *" -i $_cand "*) continue ;; esac
    SSH_IDS="$SSH_IDS -i $_cand"
done

# -e keeps the password out of the process arguments, where anyone who can read
# /proc would see it.
SSH_PREFIX=""
if [ -n "${SSH_PASSWORD:-}" ] && command -v sshpass >/dev/null 2>&1; then
    export SSHPASS="$SSH_PASSWORD"
    SSH_PREFIX="sshpass -e"
fi

if [ -z "$SSH_IDS" ] && [ -z "$SSH_PREFIX" ]; then
    echo "ERROR: no SSH credential: no key at KEY_PATH/KEY_NAME, none in ~/.ssh, no SSH_PASSWORD" >&2
    exit 1
fi
echo "ssh identities:${SSH_IDS:- none}${SSH_PREFIX:+ (+ password fallback)}"
BASTION_IP=$BASTION_IP
GRAFANA_ENDPOINT=$GRAFANA_ENDPOINT
mnodes=$MNODES
echo "mgmt_private_ips: ${mnodes}"
IFS=' ' read -ra mnodes <<<"$mnodes"
storage_private_ips=$STORAGE_PRIVATE_IPS

# sbcli requires python >= 3.11, which the nodes don't ship, so it is installed
# as a uv tool against a uv-managed interpreter. Both uv and the sbcli entry
# point go to /usr/local/bin: non-login ssh shells don't pick up ~/.local/bin.
UV_INSTALL_DIR="${UV_INSTALL_DIR:-/usr/local/bin}"
UV_BIN="${UV_INSTALL_DIR}/uv"
SBCLI_PYTHON_VERSION="${SBCLI_PYTHON_VERSION:-3.11}"


print_help() {
    echo "Usage: $0 [options]"
    echo "Options:"
    echo "  --max-subsys  <value>                Set Maximum subsystems per node, passed to cluster create (cluster-wide) (optional)"
    echo "  --max-snap  <value>                  Set Maximum snapshots (optional)"
    echo "  --max-size  <value>                  Set huge-page memory floor per node, maps to --hugepages-mem on cluster create (optional)"
    echo "  --number-of-devices <value>          Set number of devices (optional)"
    echo "  --journal-partition <value>          Set 1: auto-create small partitions for journal on nvme devices. 0: use a separate (the smallest) nvme device of the node for journal (optional)"
    echo "  --iobuf_small_bufsize <value>        Set bdev_set_options param (optional)"
    echo "  --iobuf_large_bufsize <value>        Set bdev_set_options param (optional)"
    echo "  --log-del-interval <value>           Set log deletion interval (optional)"
    echo "  --metrics-retention-period <value>   Set metrics retention interval (optional)"
    echo "  --sbcli-cmd <value>                  Set sbcli command name (optional, default: sbctl)"
    echo "  --spdk-image <value>                 Set SPDK image (optional)"
    echo "  --cpu-mask <value>                   Set SPDK app CPU mask (optional)"
    echo "  --contact-point <value>              Set slack or email contact point for alerting (optional)"
    echo "  --data-chunks-per-stripe <value>     Set Erasure coding schema parameter k (distributed raid) (optional)"
    echo "  --parity-chunks-per-stripe <value>   Set Erasure coding schema parameter n (distributed raid) (optional)"
    echo "  --distr-bs <value>                   Set distribution block size (optional)"
    echo "  --distr-chunk-bs <value>             Set distributed chunk block size (optional)"
    echo "  --number-of-distribs <value>         Set number of distributions (optional)"
    echo "  --cap-warn <value>                   Set Capacity warning level (optional)"
    echo "  --cap-crit <value>                   Set Capacity critical level (optional)"
    echo "  --prov-cap-warn <value>              Set Provision Capacity warning level (optional)"
    echo "  --prov-cap-crit <value>              Set Provision Capacity critical level (optional)"
    echo "  --ha-type <value>                    Set LVol HA type (optional)"
    echo "  --enable-node-affinity               Enable node affinity for storage nodes (optional)"
    echo "  --qpair-count <value>                Set TCP Transport qpair count (optional)"
    echo "  --k8s-snode                          Set Storage node to run on k8s (default: false)"
    echo "  --spdk-debug                         Allow core dumps on storage nodes (optional)"
    echo "  --disable-ha-jm                      Disable HA JM for distrib creation (optional)"
    echo "  --enable-test-device                 Enable creation of test device (optional)"
    echo "  --data-nics                          Set Storage network interface name(s). Can be more than one. (optional)"
    echo "  --vcpu-count <value>                 Set Number of vCPUs for SPDK per node, passed to cluster create (optional)"
    echo "  --id-device-by-nqn                   Use device nqn to identify it instead of serial number. (optional)"
    echo "  --jm-percent                         Number in percent to use for JM from each device (optional)"
    echo "  --size-of-device                     Size of device per storage node (optional)"
    echo "  --namespace                          The Kubernetes Namespace in which storage node needs to be installed (optional)"
    echo "  --mode                               The Environment to deploy management services (optional)"
    echo "  --cleanup                            cleans up the cluster before deployment"
    echo "  --is-single-node                     Deploy as single-node cluster (optional)"
    echo "  --device-mode <nvme|lblk>            Storage backing for the cluster (optional, default: nvme)."
    echo "                                       nvme: NVMe PCIe devices bound to SPDK (the historical behaviour)."
    echo "                                       lblk: generic Linux block devices wrapped in SPDK AIO bdevs; the"
    echo "                                       devices stay on their kernel driver and are NOT rebound to"
    echo "                                       uio_pci_generic/vfio-pci. Each node auto-selects every eligible"
    echo "                                       whole disk, so no device list is needed; partitions are never"
    echo "                                       auto-selected and must be named with --blk-names/--blk-serials"
    echo "                                       (passed through --extra-sn-args). Implies --enable-journal-device."
    echo "                                       Requires SIMPLY_BLOCK_DOCKER_IMAGE to be pinned."
    echo "  --extra-cluster-args <value>         Additional arguments to pass to cluster create command (optional)"
    echo "                                       Example: --extra-cluster-args \"--log-del-interval 10 --cap-warn 80\""
    echo "  --extra-sn-args <value>              Additional arguments to pass to storage-node commands (optional)"
    echo "                                       Configure flags (--nodes-per-socket, --sockets-to-use, --pci-allowed,"
    echo "                                       --pci-blocked, --max-lvol, --max-subsys, --blk-names,"
    echo "                                       --blk-names-exclude, --blk-serials, --jm-percent) are auto-routed"
    echo "                                       to sn configure, as are the valueless --lblk and --force."
    echo "                                       Use --max-lvol/--max-subsys here (not the top-level --max-subsys flag)"
    echo "                                       when the target sbcli's 'storage-node configure' requires one of them"
    echo "                                       (this has changed across versions and isn't inferable from branch name)."
    echo "                                       Remaining flags go to sn add-node."
    echo "                                       Example: --extra-sn-args \"--spdk-debug --nodes-per-socket 4\""
    echo "                                       Example: --extra-sn-args \"--host-nqn /home/ec2-user/host-nqn.json\""
    echo "  --help                               Print this help message"
    exit 0
}

parse_args() {
# initialize all vars
MAX_SUBSYS=""
MAX_SNAPSHOT=""
MAX_SIZE=""
NO_DEVICE=""
NUM_PARTITIONS=""
IOBUF_SMALL_BUFFSIZE=""
IOBUF_LARGE_BUFFSIZE=""
LOG_DEL_INTERVAL=""
METRICS_RETENTION_PERIOD=""
SBCLI_CMD="${SBCLI_CMD:-sbctl}"
SBCLI_BRANCH="${SBCLI_BRANCH:-}"
NR_HUGEPAGES="${NR_HUGEPAGES:-}"
SBCLI_REPO_URL="https://github.com/simplyblock-io/sbcli.git"

# simplyblock/sbcli is private. The storage nodes install it from github.com
# over HTTPS and carry no credential of their own, so without a token the
# fetch answers 401 and git dies as
#
#   fatal: could not read Username for 'https://github.com'
#
# which reads as anything but a permissions problem. SBCLI_BRANCH=main hid it
# for a long time, because the nodes' uv git cache already holds main and
# nothing is fetched; R26.3 had to fetch, and failed on every node at once.
#
# The credential is built here and only here. `set +x` around it is load
# bearing: this script runs under `set -exo pipefail` (line 2), so without it
# the trace prints the token on the SBCLI_REPO_URL assignment, and again on
# every command that interpolates it -- into the CI log, and into `ps` on each
# node for the duration of the install.
# The test itself runs with tracing off: `[[ -n "${SBCLI_READ_TOKEN}" ]]`
# expands the token into the trace, so guarding only the assignment inside
# the branch still prints it.
{ set +x; } 2>/dev/null
if [[ -n "${SBCLI_READ_TOKEN:-}" ]]; then
    SBCLI_REPO_URL="https://x-access-token:${SBCLI_READ_TOKEN}@github.com/simplyblock-io/sbcli.git"
    set -x
    echo "Using an authenticated URL for sbcli (token from SBCLI_READ_TOKEN)"
else
    set -x
    echo "SBCLI_READ_TOKEN is not set; sbcli will be fetched anonymously" >&2
fi

# Resolve SBCLI_BRANCH to a commit SHA before handing it to uv.
#
# `git+URL@REF` leaves uv to guess whether REF is a tag or a branch, and it
# guesses tag: for SBCLI_BRANCH=R26.3 it ran
#
#   git fetch '+refs/tags/R26.3:refs/remotes/origin/tags/R26.3'
#
# which fails, because R26.3 exists only as refs/heads/R26.3. GitHub answers
# an unknown ref with a 401, git then asks for a username, and with prompts
# disabled the install dies as
#
#   fatal: could not read Username for 'https://github.com'
#
# -- an auth error that has nothing to do with credentials. This never showed
# up before because every prior run passed main, which uv resolves fine; the
# first release branch through this path (run 49095835936) hit it on all four
# storage nodes at once.
#
# A commit SHA is uv's documented "install a commit" case, so there is nothing
# left to guess. The SHA is resolved here, at run time, so this still tracks
# the branch tip rather than pinning the script to one revision. A SHA passed
# in directly is used as-is, and if the ref cannot be resolved we fall back to
# the raw value rather than failing the bootstrap on a lookup.
if [[ -n "${SBCLI_BRANCH}" ]]; then
    _sbcli_ref="${SBCLI_BRANCH}"
    if [[ ! "${_sbcli_ref}" =~ ^[0-9a-f]{40}$ ]]; then
        # `|| true` on the whole substitution, not just the git call: the
        # script runs under `set -exo pipefail` (line 2), so a failing
        # ls-remote fails the pipeline at the assignment and aborts before
        # the fallback below can run. Run 49097977455 died exactly there,
        # with rc=128 and an empty _sbcli_sha, when the runner could not
        # reach github.com. A bare 2>/dev/null does not help, and is worse:
        # it hides the message, not the exit status. git's stderr is kept
        # deliberately -- when the lookup fails that message is the only
        # thing that says why.
        # Tracing off for the rest of the block: every line below
        # interpolates SBCLI_REPO_URL, which carries the token.
        { set +x; } 2>/dev/null
        _sbcli_sha="$( { GIT_TERMINAL_PROMPT=0 git ls-remote "${SBCLI_REPO_URL}" \
            "refs/heads/${SBCLI_BRANCH}" "refs/tags/${SBCLI_BRANCH}" \
            || true; } | head -1 | cut -f1)"
        if [[ -n "${_sbcli_sha}" ]]; then
            echo "Resolved SBCLI_BRANCH=${SBCLI_BRANCH} to ${_sbcli_sha}"
            _sbcli_ref="${_sbcli_sha}"
        else
            # The URL is deliberately not echoed here: it may carry the token.
            echo "WARNING: could not resolve ${SBCLI_BRANCH} in sbcli;" \
                 "passing it to uv as-is" >&2
        fi
        set -x
    fi
    { set +x; } 2>/dev/null
    SBCLI_INSTALL_SOURCE="git+${SBCLI_REPO_URL}@${_sbcli_ref}"
    set -x
fi
SBCLI_INSTALL_SOURCE="${SBCLI_INSTALL_SOURCE:-${SBCLI_CMD}}"
SPDK_IMAGE=""
CPU_MASK=""
CONTACT_POINT=""
SPDK_DEBUG="false"
NDCS=""
NPCS=""
BS=""
CHUNK_BS=""
NUMBER_DISTRIB=""
CAP_WARN=""
CAP_CRIT=""
PROV_CAP_WARN=""
PROV_CAP_CRIT=""
HA_TYPE=""
ENABLE_NODE_AFFINITY=""
QPAIR_COUNT=""
DISABLE_HA_JM="false"
DATANICS=""
VCPU_COUNT=""
ID_DEVICE_BY_NQN=""
K8S_SNODE="false"
HA_JM_COUNT=""
NAMESPACE=""
MODE=""
JM_PERCENT=""
PARTITION_SIZE=""
IS_SINGLE_NODE=""
ENABLE_TEST_DEVICE="false"
CLEAN_UP="false"
# nvme (default) preserves every historical code path byte-for-byte; lblk is
# opt-in and every behaviour change below is gated on it.
DEVICE_MODE="nvme"

PROXY_URL="http://34.1.171.127:5000"
INSECURE_URL="34.1.171.127:5000"

EXTRA_SN_ARGS=()
EXTRA_CONFIGURE_ARGS=()
EXTRA_CLUSTER_ARGS=()

while [[ $# -gt 0 ]]; do
    arg="$1"
    case $arg in
    --max-subsys|--max-lvol)
        MAX_SUBSYS="$2"
        shift
        ;;
    --max-snap)
        MAX_SNAPSHOT="$2"
        shift
        ;;
    --max-size)
        MAX_SIZE="$2"
        shift
        ;;
    --number-of-devices)
        NO_DEVICE="$2"
        shift
        ;;
    --journal-partition)
        NUM_PARTITIONS="$2"
        shift
        ;;
    --iobuf_small_bufsize)
        IOBUF_SMALL_BUFFSIZE="$2"
        shift
        ;;
     --iobuf_large_bufsize)
        IOBUF_LARGE_BUFFSIZE="$2"
        shift
        ;;
    --log-del-interval)
        LOG_DEL_INTERVAL="$2"
        shift
        ;;
    --metrics-retention-period)
        METRICS_RETENTION_PERIOD="$2"
        shift
        ;;
    --sbcli-cmd)
        SBCLI_CMD="$2"
        SBCLI_CMD="sbctl" # just use sbctl everywhere. Because its also an alternative target
        shift
        ;;
    --spdk-image)
        SPDK_IMAGE="$2"
        shift
        ;;
    --cpu-mask)
        CPU_MASK="$2"
        shift
        ;;
    --contact-point)
        CONTACT_POINT="$2"
        shift
        ;;
    --data-chunks-per-stripe)
        NDCS="$2"
        shift
        ;;
    --parity-chunks-per-stripe)
        NPCS="$2"
        shift
        ;;
    --distr-bs)
         BS="$2"
         shift
         ;;
    --distr-chunk-bs)
        CHUNK_BS="$2"
        shift
        ;;
    --number-of-distribs)
        NUMBER_DISTRIB="$2"
        shift
        ;;
    --cap-warn)
        CAP_WARN="$2"
        shift
        ;;
    --cap-crit)
        CAP_CRIT="$2"
        shift
        ;;
    --prov-cap-warn)
        PROV_CAP_WARN="$2"
        shift
        ;;
    --prov-cap-crit)
        PROV_CAP_CRIT="$2"
        shift
        ;;
    --ha-type)
        HA_TYPE="$2"
        shift
        ;;
    --enable-node-affinity)
        ENABLE_NODE_AFFINITY="true"
        shift
        ;;
    --qpair-count)
        QPAIR_COUNT="$2"
        shift
        ;;
    --ha-jm-count)
        HA_JM_COUNT="$2"
        shift
        ;;
    --k8s-snode)
        K8S_SNODE="true"
        ;;
    --spdk-debug)
        SPDK_DEBUG="true"
        ;;
    --disable-ha-jm)
        DISABLE_HA_JM="true"
        ;;
    --enable-test-device)
        ENABLE_TEST_DEVICE="true"
        ;;
    --full-page-unmap)
        echo "Warning: --full-page-unmap has been removed from sbcli, ignoring."
        ;;
    --cleanup)
        CLEAN_UP="true"
        ;;
    --data-nics)
        DATANICS="$2"
        shift
        ;;
    --vcpu-count)
        VCPU_COUNT="$2"
        shift
        ;;
    --id-device-by-nqn)
        ID_DEVICE_BY_NQN="$2"
        shift
        ;;
    --jm-percent)
        JM_PERCENT="$2"
        shift
        ;;
    --size-of-device)
        PARTITION_SIZE="$2"
        shift
        ;;
    --mode)
        MODE="$2"
        shift
        ;;
    --is-single-node)
        IS_SINGLE_NODE="$2"
        shift
        ;;
    --device-mode)
        DEVICE_MODE="$2"
        shift
        ;;
    --extra-sn-args)
        read -r -a EXTRA_SN_ARGS <<< "$2"
        shift
        ;;

    --extra-cluster-args)
        read -r -a EXTRA_CLUSTER_ARGS <<< "$2"
        shift
        ;;
    --help)
        print_help
        ;;
    *)
        echo "Unknown option: $1"
        print_help
        ;;
    esac
    shift
done
}

# Flags that belong to "storage-node configure" AND take a value argument.
CONFIGURE_ONLY_FLAGS=(
    --nodes-per-socket
    --sockets-to-use
    --pci-allowed
    --pci-blocked
    --max-lvol
    --max-subsys
    --blk-names
    --blk-names-exclude
    --blk-serials
    --jm-percent
)

# Flags that belong to "storage-node configure" and take NO value.
#
# These need their own list because the router below consumes the next token as
# the flag's value. Putting a valueless flag in CONFIGURE_ONLY_FLAGS silently
# eats whatever follows it: "--lblk --blk-names sdb,sdc" would route as
# ("--lblk" "--blk-names") and leak "sdb,sdc" to add-node as a stray positional,
# which fails as "unrecognized arguments" a long way from the cause.
CONFIGURE_ONLY_BOOL_FLAGS=(
    --lblk
    --force
)

# Split EXTRA_SN_ARGS: extract configure-specific flags into EXTRA_CONFIGURE_ARGS,
# leave the rest in EXTRA_SN_ARGS for add-node.
split_extra_sn_args() {
    local filtered_sn_args=()
    local i=0
    while [[ $i -lt ${#EXTRA_SN_ARGS[@]} ]]; do
        local arg="${EXTRA_SN_ARGS[$i]}"

        # Valueless configure flags first: consume one token, not two.
        local is_bool=false
        for flag in "${CONFIGURE_ONLY_BOOL_FLAGS[@]}"; do
            if [[ "$arg" == "$flag" ]]; then
                is_bool=true
                break
            fi
        done
        if [[ "$is_bool" == "true" ]]; then
            EXTRA_CONFIGURE_ARGS+=("$arg")
            i=$((i + 1))
            continue
        fi

        local is_configure=false
        for flag in "${CONFIGURE_ONLY_FLAGS[@]}"; do
            if [[ "$arg" == "$flag" ]]; then
                is_configure=true
                break
            fi
        done
        if [[ "$is_configure" == "true" ]]; then
            if [[ $((i + 1)) -ge ${#EXTRA_SN_ARGS[@]} ]]; then
                echo "ERROR: --extra-sn-args: '$arg' expects a value but none followed" >&2
                exit 1
            fi
            EXTRA_CONFIGURE_ARGS+=("$arg" "${EXTRA_SN_ARGS[$((i+1))]}")
            i=$((i + 2))
        else
            filtered_sn_args+=("$arg")
            i=$((i + 1))
        fi
    done
    EXTRA_SN_ARGS=("${filtered_sn_args[@]}")
}

ssh_exec() {
    local node_ip="$1"
    local cmd="$2"
    $SSH_PREFIX ssh $SSH_IDS -o StrictHostKeyChecking=no \
    -o ProxyCommand="ssh -o StrictHostKeyChecking=no $SSH_IDS -W %h:%p root@${BASTION_IP}" \
    root@${node_ip} "$cmd"
}

setup_docker_proxy() {
    DOCKER_DAEMON_JSON="/etc/docker/daemon.json"

    if [ ! -d "/etc/docker" ]; then
        sudo mkdir -p /etc/docker
    fi

    if [ ! -f "$DOCKER_DAEMON_JSON" ]; then
        sudo bash -c "echo '{}' > $DOCKER_DAEMON_JSON"
    fi

    if ! command -v jq &> /dev/null; then
        echo "jq could not be found. Please install jq."
        exit 1
    fi

    CONFIG=$(sudo cat "$DOCKER_DAEMON_JSON")
    PROXY_URL=$1
    INSECURE_URL=$2
    echo "Setting up Docker proxy with URL: $PROXY_URL and Insecure URL: $INSECURE_URL"

    UPDATED_CONFIG=$(echo "$CONFIG" | jq --arg url "$PROXY_URL" '
    .["registry-mirrors"] = (.["registry-mirrors"] // []) + (if (.["registry-mirrors"] // []) | index($url) then [] else [$url] end)
    ')

    UPDATED_CONFIG=$(echo "$UPDATED_CONFIG" | jq --arg url "$INSECURE_URL" '
    .["insecure-registries"] = (.["insecure-registries"] // []) + (if (.["insecure-registries"] // []) | index($url) then [] else [$url] end)
    ')

    echo "$UPDATED_CONFIG" | sudo tee "$DOCKER_DAEMON_JSON.tmp" > /dev/null
    sudo mv "$DOCKER_DAEMON_JSON.tmp" "$DOCKER_DAEMON_JSON"

    echo "Restarting Docker..."
    sudo systemctl restart docker || true
    echo "Done."
}

install_sbcli_on_node() {
    local node_ip="$1"

    # sbcli 25.x still expects hugepages to be pre-claimed on storage nodes.
    # Newer releases claim them themselves, so NR_HUGEPAGES is not required there.
    if [[ -n "$2" && "$SBCLI_BRANCH" == 25.* ]]; then
        if [[ -z "$NR_HUGEPAGES" ]]; then
            echo "SBCLI_BRANCH=$SBCLI_BRANCH requires NR_HUGEPAGES to be set" >&2
            exit 1
        fi
        echo "running on storage node: $node_ip. claiming hugepages..."
        ssh_exec "$node_ip" "sudo sysctl -w vm.nr_hugepages=${NR_HUGEPAGES}"
    fi
    ssh_exec "$node_ip" "$(declare -f setup_docker_proxy); setup_docker_proxy $PROXY_URL $INSECURE_URL"

    echo "Installing sbcli on node: $node_ip"
    # Tracing off for this ssh_exec: SBCLI_INSTALL_SOURCE is interpolated
    # into the command string, so with `set -x` the token would be printed
    # into the CI log once per node. It still reaches the node's own `ps`
    # for the length of the install -- the lab hosts are single-tenant and
    # wiped per run, which is the only reason that is acceptable here.
    { set +x; } 2>/dev/null
    ssh_exec "$node_ip" "
        old_pkg=\$(pip list 2>/dev/null | grep -i sbcli | awk '{print \$1}')
        if [[ -n \"\${old_pkg}\" ]]; then
            \$old_pkg sn deploy-cleaner
            pip uninstall -y \$old_pkg
        elif command -v ${SBCLI_CMD} >/dev/null 2>&1; then
            ${SBCLI_CMD} sn deploy-cleaner || true
        fi

        sudo yum install -y git

        if [ ! -x ${UV_BIN} ]; then
            curl -LsSf https://astral.sh/uv/install.sh \
                | env UV_INSTALL_DIR=${UV_INSTALL_DIR} INSTALLER_NO_MODIFY_PATH=1 sh
        fi

        UV_TOOL_BIN_DIR=${UV_INSTALL_DIR} ${UV_BIN} tool install --force \
            --python ${SBCLI_PYTHON_VERSION} ${SBCLI_INSTALL_SOURCE}
    "
    set -x
    if [ -n "${SIMPLY_BLOCK_DOCKER_IMAGE+x}" ]; then
        ssh_exec "$node_ip" "for f in \$(find /usr /root ~/.local -name env_var -path '*/site-packages/simplyblock_core/*' 2>/dev/null); do sed -i \"s#^\(SIMPLY_BLOCK_DOCKER_IMAGE=\).*#\1${SIMPLY_BLOCK_DOCKER_IMAGE}#\" \"\$f\"; done"
    fi
    if [ -n "${SIMPLY_BLOCK_SPDK_ULTRA_IMAGE+x}" ]; then
        ssh_exec "$node_ip" "for f in \$(find /usr /root ~/.local -name env_var -path '*/site-packages/simplyblock_core/*' 2>/dev/null); do sed -i \"s#^\(SIMPLY_BLOCK_SPDK_ULTRA_IMAGE=\).*#\1${SIMPLY_BLOCK_SPDK_ULTRA_IMAGE}#\" \"\$f\"; done"
    fi

    # sbcli configure
    if [[ -n "$2" ]]; then
        local configure_cmd="$2"

        # cleanup partitions
        #
        # Skipped in lblk mode: the disk names here are hardcoded NVMe
        # namespaces, so on a node whose storage is sdb/sdc this is a no-op at
        # best, and actively destructive if nvme0n1 happens to be the OS disk.
        # lblk clears partitions through `sn configure --force` plus
        # `add-node --force-format` instead, which act on the selected devices.
        if [[ "$DEVICE_MODE" != "lblk" ]]; then
            ssh_exec "$node_ip" "
                  for disk in nvme0n1 nvme1n1 nvme2n1 nvme3n1; do
                    for part in 1 2; do
                      echo \"Cleaning up partitions on \$disk:\$part\"
                      sudo parted /dev/\$disk rm \$part || true
                    done
                  done
            "
        fi

        ssh_exec "$node_ip" "
            CONFIGURE_CMD=\"${configure_cmd}\"
            echo \${CONFIGURE_CMD} > /root/sn_deploy.log 2>&1
            eval \${CONFIGURE_CMD} >> /root/sn_deploy.log 2>&1
            if [ \"$K8S_SNODE\" == \"true\" ]; then
                :
            else
                ${SBCLI_CMD} sn deploy --ifname eth0 >> /root/sn_deploy.log 2>&1 &
            fi
        "
    fi
}

bootstrap_cluster() {
    local mgmt_ip="$1"
    local command="${SBCLI_CMD} sn deploy-cleaner ; ${SBCLI_CMD} --dev -d cluster create"
    # append optional flags
    [[ -n "$LOG_DEL_INTERVAL" ]] && command+=" --log-del-interval $LOG_DEL_INTERVAL"
    [[ -n "$METRICS_RETENTION_PERIOD" ]] && command+=" --metrics-retention-period $METRICS_RETENTION_PERIOD"
    [[ -n "$CONTACT_POINT" ]] && command+=" --contact-point $CONTACT_POINT"
    [[ -n "$GRAFANA_ENDPOINT" ]] && command+=" --grafana-endpoint $GRAFANA_ENDPOINT"
    [[ -n "$NDCS" ]] && command+=" --data-chunks-per-stripe $NDCS"
    [[ -n "$NPCS" ]] && command+=" --parity-chunks-per-stripe $NPCS"
    [[ -n "$CHUNK_BS" ]] && command+=" --distr-chunk-bs $CHUNK_BS"
    [[ -n "$CAP_WARN" ]] && command+=" --cap-warn $CAP_WARN"
    [[ -n "$CAP_CRIT" ]] && command+=" --cap-crit $CAP_CRIT"
    [[ -n "$PROV_CAP_WARN" ]] && command+=" --prov-cap-warn $PROV_CAP_WARN"
    [[ -n "$PROV_CAP_CRIT" ]] && command+=" --prov-cap-crit $PROV_CAP_CRIT"
    [[ -n "$HA_TYPE" ]] && command+=" --ha-type $HA_TYPE"
    [[ -n "$ENABLE_NODE_AFFINITY" ]] && command+=" --enable-node-affinity"
    [[ -n "$IS_SINGLE_NODE" ]] && command+=" --is-single-node"
    [[ -n "$QPAIR_COUNT" ]] && command+=" --qpair-count $QPAIR_COUNT"
    [[ -n "$MAX_SUBSYS" ]] && command+=" --max-subsys $MAX_SUBSYS"
    [[ -n "$MAX_SIZE" ]] && command+=" --hugepages-mem $MAX_SIZE"
    [[ -n "$VCPU_COUNT" ]] && command+=" --vcpu-count $VCPU_COUNT"
    # Skip when the caller already passed it through --extra-cluster-args,
    # which is how CI has to do it; the loop below would append a second copy.
    if [[ "$DEVICE_MODE" == "lblk" && " ${EXTRA_CLUSTER_ARGS[*]} " != *" --device-mode "* ]]; then
        command+=" --device-mode lblk"
    fi
    [[ -n "$MODE" ]] && command+=" --mode $MODE"
    [[ -n "$MODE" && "$MODE" == "kubernetes" ]] && command+=" --mgmt-ip $mgmt_ip"
    [[ -z "$MODE" || "$MODE" == "docker" ]] && command+=" --ifname eth0"
    # [[ -n "$EXTRA_CLUSTER_ARGS" ]] && command+=" $EXTRA_CLUSTER_ARGS"
    for arg in "${EXTRA_CLUSTER_ARGS[@]}"; do
        command+=" $arg"
    done

    ssh_exec "$mgmt_ip" "$command"
}

get_cluster_id() {
    ssh_exec "${mnodes[0]}" "${SBCLI_CMD} cluster list | grep simplyblock | awk '{print \$2}'"
}

get_cluster_secret() {
    ssh_exec "${mnodes[0]}" "${SBCLI_CMD} cluster get-secret ${CLUSTER_ID}"
}

add_other_mgmt_nodes() {
    for ((i = 1; i < ${#mnodes[@]}; i++)); do
        local command="${SBCLI_CMD} mgmt add ${mnodes[0]} ${CLUSTER_ID} ${CLUSTER_SECRET}"
        # append optional flags
        [[ -n "$MODE" ]] && command+=" --mode $MODE"
        [[ -z "$MODE" || "$MODE" == "docker" ]] && command+=" --ifname eth0"
        [[ -n "$MODE" && "$MODE" == "kubernetes" ]] && command+=" --mgmt-ip ${mnodes[$i]}"

        if [[ "$MODE" == "kubernetes" ]]; then
            ssh_exec "$mgmt_ip" "$command"
        else
            ssh_exec "${mnodes[$i]}" "$command"
        fi
    done
}

cleanup_and_reboot() {

    for node_ip in ${storage_private_ips}; do
        echo "SSH into $node_ip and run cleanup commands"
            ssh_exec "$node_ip" "

            sudo systemctl stop firewalld
            sudo systemctl stop ufw
            sudo sysctl -w net.ipv6.conf.all.disable_ipv6=1

            ${SBCLI_CMD} sn deploy-cleaner || { echo \"Error: ${SBCLI_CMD} deploy-cleaner failed\";}

            docker stop \$(docker ps -aq) || true
            docker rm -f \$(docker ps -aq) || true
            docker builder prune --all -f
            docker system prune -af
            docker volume prune -f
            docker rmi -f \$(docker images -aq) || true

            # The uv tool is registered under the package name, which is not
            # necessarily ${SBCLI_CMD} (git branches still ship it as sbcli-dev).
            for tool in \$(${UV_BIN} tool list 2>/dev/null | grep -E '^sb(cli|ctl)' | awk '{print \$1}'); do
                UV_TOOL_BIN_DIR=${UV_INSTALL_DIR} ${UV_BIN} tool uninstall \$tool || true
            done
            pip uninstall -y ${SBCLI_CMD} || true
            rm -rf /usr/local/bin/sbc*

            echo "rebooting the node"
            sudo reboot || { echo "Error: Failed to reboot the node";}
        "
    done

    for ((i = 0; i < ${#mnodes[@]}; i++)); do
        ssh_exec "${mnodes[$i]}" "
            sudo systemctl stop firewalld
            sudo systemctl stop ufw
            sudo sysctl -w net.ipv6.conf.all.disable_ipv6=1

            ${SBCLI_CMD} sn deploy-cleaner || { echo \"Error: ${SBCLI_CMD} deploy-cleaner failed\";}

            docker stop \$(docker ps -aq) || true
            docker rm -f \$(docker ps -aq) || true
            docker builder prune --all -f
            docker system prune -af
            docker volume prune -f
            docker rmi -f \$(docker images -aq) || true

            # The uv tool is registered under the package name, which is not
            # necessarily ${SBCLI_CMD} (git branches still ship it as sbcli-dev).
            for tool in \$(${UV_BIN} tool list 2>/dev/null | grep -E '^sb(cli|ctl)' | awk '{print \$1}'); do
                UV_TOOL_BIN_DIR=${UV_INSTALL_DIR} ${UV_BIN} tool uninstall \$tool || true
            done
            pip uninstall -y ${SBCLI_CMD} || true

            rm -rf /usr/local/bin/sbc*
            find /usr /root ~/.local -name "*.py" -path "*/simplyblock*" -delete 2>/dev/null || true
            find /usr /root ~/.local -type d -name "simplyblock*" -exec rm -rf {} + 2>/dev/null || true

        "
    done
}

add_storage_nodes() {
    if [[ "$K8S_SNODE" == "true" ]]; then
        echo "Skipping storage node addition for k8s nodes"
        return
    fi
    local add_cmd="${SBCLI_CMD} --dev -d storage-node add-node"
    [[ -n "$MAX_SNAPSHOT" ]] && add_cmd+=" --max-snap $MAX_SNAPSHOT"
    [[ -n "$IOBUF_SMALL_BUFFSIZE" ]] && add_cmd+=" --iobuf_small_bufsize $IOBUF_SMALL_BUFFSIZE"
    if [[ "$DEVICE_MODE" == "lblk" ]]; then
        # Mandatory on lblk: the control plane rejects add-node without it,
        # because the partitioned-journal mode that --journal-partition selects
        # is not supported there. CI passes --journal-partition 1 by default,
        # so it has to be actively suppressed rather than just left unset.
        add_cmd+=" --enable-journal-device"
    else
        [[ -n "$NUM_PARTITIONS" ]] && add_cmd+=" --journal-partition $NUM_PARTITIONS"
    fi
    [[ -n "$IOBUF_LARGE_BUFFSIZE" ]] && add_cmd+=" --iobuf_large_bufsize $IOBUF_LARGE_BUFFSIZE"
    [[ -n "$DATANICS" ]] && add_cmd+=" --data-nics $DATANICS"
    # NVMe-identity flag; meaningless for AIO bdevs, which are keyed by serial.
    [[ "$DEVICE_MODE" != "lblk" && -n "$ID_DEVICE_BY_NQN" ]] && add_cmd+=" --id-device-by-nqn $ID_DEVICE_BY_NQN"
    [[ -n "$SPDK_IMAGE" ]] && add_cmd+=" --spdk-image $SPDK_IMAGE"
    [[ "$DISABLE_HA_JM" == "true" ]] && add_cmd+=" --disable-ha-jm"
    [[ "$ENABLE_TEST_DEVICE" == "true" ]] && add_cmd+=" --enable-test-device"
    [[ "$SPDK_DEBUG" == "true" ]] && add_cmd+=" --spdk-debug"
    [[ -n "$HA_JM_COUNT" ]] && add_cmd+=" --ha-jm-count $HA_JM_COUNT"
    [[ -n "$JM_PERCENT" ]] && add_cmd+=" --jm-percent $JM_PERCENT"
    # NVMe-partitioning oriented; the lblk device set is fixed at configure time.
    [[ "$DEVICE_MODE" != "lblk" && -n "$PARTITION_SIZE" ]] && add_cmd+=" --size-of-device $PARTITION_SIZE"
    # [[ -n "$EXTRA_SN_ARGS" ]] && add_cmd+=" $EXTRA_SN_ARGS"
    for arg in "${EXTRA_SN_ARGS[@]}"; do
        add_cmd+=" $arg"
    done

    ssh_exec "${mnodes[0]}" "
        for node in ${storage_private_ips}; do
            full_cmd=\"$add_cmd ${CLUSTER_ID} \$node:5000 eth0\"
            echo \"\$full_cmd\"
            \$full_cmd
            sleep 3
        done
        ${SBCLI_CMD} -d cluster activate ${CLUSTER_ID}"
}

add_pool() {
    ssh_exec "${mnodes[0]}" "${SBCLI_CMD} pool add testing1 ${CLUSTER_ID}"
}

infer_device_mode() {
    # Callers that cannot pass --device-mode still have to reach lblk mode.
    #
    # e2e-bootstrap.yml and the other CI workflows only expose
    # EXTRA_CLUSTER_ARGS and EXTRA_SN_ARGS; there is no input that maps to a
    # top-level flag on this script. So a run that asked for lblk the only way
    # it could -- "--device-mode lblk" in EXTRA_CLUSTER_ARGS and "--lblk" in
    # EXTRA_SN_ARGS -- got an lblk cluster and an lblk node config, while this
    # script stayed in nvme mode and built add-node with --journal-partition
    # instead of the --enable-journal-device that lblk requires. Run
    # 34939729220 failed exactly that way.
    #
    # Infer the mode from what was actually asked for rather than requiring a
    # flag the caller has no way to set.
    [[ "$DEVICE_MODE" != "nvme" ]] && return 0

    local reason=""
    if [[ " ${EXTRA_CLUSTER_ARGS[*]} " == *" --device-mode lblk "* ]]; then
        reason="--device-mode lblk in --extra-cluster-args"
    elif [[ " ${EXTRA_CONFIGURE_ARGS[*]} " == *" --lblk "* ]]; then
        reason="--lblk in --extra-sn-args"
    fi

    if [[ -n "$reason" ]]; then
        DEVICE_MODE="lblk"
        echo "Inferred --device-mode lblk from ${reason}"
    fi
}

validate_device_mode() {
    case "$DEVICE_MODE" in
    nvme) return 0 ;;
    lblk) ;;
    *)
        echo "ERROR: --device-mode must be 'nvme' or 'lblk', got '$DEVICE_MODE'" >&2
        exit 1
        ;;
    esac

    # The control plane errors on these combinations anyway; failing here says
    # so before the run has spent time deploying.
    for arg in "${EXTRA_CONFIGURE_ARGS[@]}" "${EXTRA_SN_ARGS[@]}"; do
        case "$arg" in
        --pci-allowed | --pci-blocked | --ssd-pcie)
            echo "ERROR: $arg cannot be combined with --device-mode lblk" >&2
            exit 1
            ;;
        esac
    done

    # A control plane older than the lblk merge drops device_mode on
    # read-modify-write, so the cluster silently comes up as nvme and the whole
    # run is testing the wrong thing. Refuse to guess.
    if [[ -z "${SIMPLY_BLOCK_DOCKER_IMAGE:-}" ]]; then
        echo "ERROR: --device-mode lblk requires SIMPLY_BLOCK_DOCKER_IMAGE to be" >&2
        echo "       pinned to an explicit tag at or after the lblk merge." >&2
        echo "       The floating ':main' tag may be older and will silently" >&2
        echo "       revert the cluster to nvme." >&2
        exit 1
    fi
}

main() {
    parse_args "$@"
    split_extra_sn_args
    infer_device_mode
    validate_device_mode
    IFS=' ' read -ra mnodes <<< "$MNODES"

    # cleanup if requested
    if [[ "$CLEAN_UP" == "true" ]]; then
        echo "Cleaning up the cluster before deployment"
        cleanup_and_reboot
    fi

    local configure_cmd="${SBCLI_CMD} --dev -d storage-node configure"
    # Whether configure needs --max-lvol, --max-subsys, or neither depends on
    # which sbcli version is deployed (this has changed more than once) and
    # can't be inferred from a branch name. Rather than guess here (which
    # would change behavior for every caller of this shared script), that
    # value-if-needed is opt-in only, via --extra-sn-args --max-lvol/--max-subsys
    # <value> — now routed here since both are in CONFIGURE_ONLY_FLAGS above.
    # Append configure flags extracted from --extra-sn-args
    for arg in "${EXTRA_CONFIGURE_ARGS[@]}"; do
        configure_cmd+=" $arg"
    done

    # lblk selection: with no --blk-* selector each node auto-selects every
    # eligible whole disk, which is what we want on a uniform lab. Selectors
    # arrive via --extra-sn-args and are already appended above; only add --lblk
    # if the caller did not pass it there.
    if [[ "$DEVICE_MODE" == "lblk" && " ${EXTRA_CONFIGURE_ARGS[*]} " != *" --lblk "* ]]; then
        configure_cmd+=" --lblk"
    fi

    for node_ip in ${storage_private_ips}; do install_sbcli_on_node "$node_ip" "$configure_cmd" & done
    # Per-node configure runs in the background and nothing waits for it before
    # the cluster is created. That race exists in nvme mode too, but on lblk
    # configure can repartition a disk, so losing it corrupts the device set
    # rather than just reordering log lines.
    #
    # Gated on lblk deliberately: adding a barrier to the nvme path would change
    # the timing of every run currently in flight, and that is not a change to
    # make casually. The nvme race is worth fixing separately, on its own.
    if [[ "$DEVICE_MODE" == "lblk" ]]; then
        wait
    fi
    for node_ip in ${mnodes[@]}; do install_sbcli_on_node "$node_ip" ""; done

    bootstrap_cluster "${mnodes[0]}"

    CLUSTER_ID=$(get_cluster_id)
    CLUSTER_SECRET=$(get_cluster_secret)

    add_other_mgmt_nodes
    add_storage_nodes
    add_pool

    echo "cluster_id=$CLUSTER_ID" >> ${GITHUB_OUTPUT:-/dev/stdout}
    echo "cluster_secret=$CLUSTER_SECRET" >> ${GITHUB_OUTPUT:-/dev/stdout}
    echo "cluster_ip=http://${mnodes[0]}" >> ${GITHUB_OUTPUT:-/dev/stdout}
    echo "Successfully deployed the cluster"
}

main "$@"
