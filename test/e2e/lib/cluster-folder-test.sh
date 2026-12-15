#!/usr/bin/env bash
# The suite finds each cluster's own files where Skiff puts them, in the folder of its job on the
# shared home (clusters/<job ID>), which the bubbles see as /var/lib/skiff. Cases 20 and 23 reach a
# node's slirp4netns on the API socket its bubble made there, the aggregate waits for the cluster on
# the alternative settings with that cluster's own kubeconfig, and the fixture images are read below
# /root/.skiff, also where an older `make e2e-images` named them below /var/lib/skiff. The jobs, the
# nodes' hosts (this machine, reached without the suite's environment, as over ssh), Apptainer,
# slirp4netns's API (socat) and kubectl are stand-ins.
set -euo pipefail
lib_dir=$(cd "$(dirname "$0")" && pwd)
case_dir=$(cd "$lib_dir/.." && pwd)
repo_dir=$(cd "$case_dir/../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/logs"
failures=0
fail() { echo "FAIL $*" >&2; failures=$((failures + 1)); }
pass() { echo "PASS $*"; }

# job_folder HOME JOB: the folder Skiff gives the job's cluster in that home (skiff_cluster_dir).
job_folder() { env -i PATH="$PATH" HOME="$1" bash -c 'source "$1"; skiff_cluster_dir "$2" && echo "$SKIFF_CLUSTER_DIR"' _ "$repo_dir/scripts/skiff.sh" "$2"; }

# A shell of the suite (suite.sh): common.sh, the job's ID exported as run-all.sh exports it, the
# nodes' hosts this machine reached without the suite's environment, and `load FILE NAME`, which
# defines the function NAME of a case or of the aggregate as the file has it.
cat > "$tmp/suite.sh" <<'EOF'
source "$LIB_DIR/common.sh"
runtime_ssh_node() { env -i PATH="$TMP/bin:$PATH" HOME="$HOME" bash -c "$2"; }
load() {
    local text
    text=$(awk -v name="$2" 'index($0, name "() {") == 1 {on = 1} on {print} on && /^}/ {exit}' "$1")
    [ -n "$text" ] || { echo "no function $2 in $1" >&2; exit 2; }
    eval "$text"
}
EOF
# suite HOME SCRIPT: SCRIPT in such a shell, with HOME as the user's home and the stand-ins first
# in PATH (no KUBECONFIG of the user's: the suite's own is the job's).
suite() {
    env -u KUBECONFIG HOME="$1" PATH="$tmp/bin:$PATH" TMP="$tmp" LIB_DIR="$lib_dir" CASE_DIR="$case_dir" \
        E2E_CASE=TEST E2E_LOGDIR="$tmp/logs" E2E_KUBECTL="$tmp/bin/kubectl" E2E_SUBRESULTS="$tmp/subresults.tsv" \
        SKIFF_JOB_ID="$job" bash "$2"
}

# --- slirp4netns's API, cases 20 and 23 ------------------------------------------------------
# Job 4711's cluster runs. Its node's bubble is bubble1, and its slirp4netns answers on the API
# socket the bubble gave it, the bubble's own name in the job's folder (skiff_bubble's SLIRP_SOCK).
# Another socket answers nothing, as a missing one or one an older Skiff's cluster left directly in
# ~/.skiff, where no slirp4netns listens any more.
job=4711
home="$tmp/home"
folder=$(job_folder "$home" "$job")
socket="$folder/slirp-bubble1.sock"
mkdir -p "$folder"
: > "$socket"
: > "$home/.skiff/slirp-bubble1.sock"
cat > "$tmp/bin/apptainer" <<'EOF'
#!/usr/bin/env bash
case "$*" in "instance list"*) printf 'INSTANCE NAME    PID      IP    IMAGE\nbubble1          4242            /root/.skiff/images/skiff.sif\n' ;; esac
EOF
cat > "$tmp/bin/socat" <<EOF
#!/usr/bin/env bash
target=\${!#}
target=\${target#UNIX-CONNECT:}
request=\$(cat)
if [ "\$target" != "$socket" ]; then
    if [ -e "\$target" ]; then echo "socat: connect(\$target): Connection refused" >&2; else echo "socat: connect(\$target): No such file or directory" >&2; fi
    exit 1
fi
printf '%s\n' "\$request" >> "$tmp/requests"
printf '%s' '{"return": {"entries": [{"id": 1, "proto": "tcp", "host_addr": "192.0.2.1", "host_port": 10250, "guest_addr": "10.0.2.100", "guest_port": 10250}]}}'
EOF
# (wc as on a Linux node, which prints a count without the padding of macOS's)
printf '#!/bin/sh\n%s "$@" | tr -d " "\n' "$(command -v wc)" > "$tmp/bin/wc"
# A cluster answers kubectl only with its own kubeconfig, which exists while its job runs.
cat > "$tmp/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
config=""
while [ "$#" -gt 0 ]; do case "$1" in --kubeconfig) config=$2; shift 2 ;; *) shift ;; esac; done
[ -f "$config" ] || { echo "error: stat $config: no such file or directory" >&2; exit 1; }
printf 'True\nTrue\n'
EOF
chmod +x "$tmp/bin/"*

# Case 23: the forwards of a node, read from its slirp4netns.
cat > "$tmp/nodeports.sh" <<'EOF'
source "$TMP/suite.sh"
declare -A IPS=([node-a]=192.0.2.1)
load "$CASE_DIR/case-23-nodeports.sh" host_sh
load "$CASE_DIR/case-23-nodeports.sh" slirp_api
load "$CASE_DIR/case-23-nodeports.sh" forwards
forwards node-a
EOF
rm -f "$tmp/requests"
out=$(suite "$home" "$tmp/nodeports.sh" 2> "$tmp/nodeports.err") || true
if [ "$out" = "tcp 192.0.2.1:10250->10.0.2.100:10250 1" ] && grep -q '"list_hostfwd"' "$tmp/requests" 2>/dev/null; then
    pass "case 23 reads a node's forwards from slirp4netns, on the API socket in the job's folder"
else
    fail "case 23's forwards: '$out': $(cat "$tmp/nodeports.err")"
fi

# Case 20: slirp4netns forwards nothing for the overlay (T21-no-forward), as it answers.
cat > "$tmp/no-forward.sh" <<'EOF'
source "$TMP/suite.sh"
NODES=(node-a)
declare -A IPS=([node-a]=192.0.2.1)
SKIFF_OVERLAY_HANDOFF="$TMP/no-handoff.sock"
load "$CASE_DIR/case-20-overlay-socket.sh" no_forward
e2e_subcase_run T21-no-forward no_forward
EOF
rm -f "$tmp/requests" "$tmp/subresults.tsv"
suite "$home" "$tmp/no-forward.sh" > "$tmp/no-forward.log" 2>&1 || true
if [ "$(cat "$tmp/subresults.tsv" 2>/dev/null)" = $'T21-no-forward\tPASS' ] && grep -q '"list_hostfwd"' "$tmp/requests" 2>/dev/null; then
    pass "case 20 asks slirp4netns for its forwards on the API socket in the job's folder"
else
    fail "case 20's T21-no-forward: $(cat "$tmp/subresults.tsv" 2>&1): $(cat "$tmp/no-forward.log")"
fi

# Both need the running job's ID, which names its folder, and stop at once without one, saying so.
for case in 20-overlay-socket 23-nodeports; do
    rc=0
    env -u SKIFF_JOB_ID -u KUBECONFIG HOME="$home" PATH="$tmp/bin:$PATH" E2E_LOGDIR="$tmp/logs" E2E_KUBECTL="$tmp/bin/kubectl" \
        bash "$case_dir/case-$case.sh" > "$tmp/no-job.log" 2>&1 || rc=$?
    if [ "$rc" -eq 1 ] && grep -q "case ${case%%-*} needs the running job's ID (SKIFF_JOB_ID)" "$tmp/no-job.log"; then
        pass "case ${case%%-*} without the job's ID stops at once, saying so"
    else
        fail "case ${case%%-*} without the job's ID: exit $rc: $(cat "$tmp/no-job.log")"
    fi
done

# --- the cluster on the alternative settings, the aggregate's ---------------------------------
# Each job's cluster writes its kubeconfig in the job's folder and its end removes the folder, as
# Skiff's start and end do. Job 4711 runs when the aggregate replaces it with the cluster on the
# alternative settings, runs case 17 there, and replaces that with a fresh default cluster.
home="$tmp/home-alternative"
mkdir -p "$(job_folder "$home" "$job")"
echo "the cluster of job $job" > "$(job_folder "$home" "$job")/kubeconfig"
cat > "$tmp/alternative.sh" <<'EOF'
source "$TMP/suite.sh"
eval "$(sed -n '/^ALT_NETWORK_SETTINGS=(/,/)$/p' "$CASE_DIR/run-all.sh")"
load "$CASE_DIR/run-all.sh" matrix_ready
load "$CASE_DIR/run-all.sh" run_alternative_network
ONLY_CASE=""
E2E_DIR="$CASE_DIR"
calls="$TMP/calls"
e2e_submit() {
    local id folder
    id=$(( $(cat "$TMP/last-job" 2>/dev/null || echo "$SKIFF_JOB_ID") + 1 ))
    echo "$id" > "$TMP/last-job"
    folder=$(job_folder "$id")
    mkdir -p "$folder"
    echo "the cluster of job $id" > "$folder/kubeconfig"
    echo "submit $id" >> "$calls"
    echo "$id"
}
e2e_cancel() { local folder; folder=$(job_folder "$1"); rm -f "$folder/kubeconfig"; rmdir "$folder"; echo "$1" >> "$TMP/gone"; echo "cancel $1" >> "$calls"; }
e2e_job_gone() { grep -qx "$1" "$TMP/gone" 2>/dev/null; }
job_folder() { bash -c 'source "$1"; skiff_cluster_dir "$2" && echo "$SKIFF_CLUSTER_DIR"' _ "$CASE_DIR/../../scripts/skiff.sh" "$1"; }
# (one look, where the aggregate's wait looks until its deadline)
e2e_wait_condition() {
    local description="$2"
    shift 2
    if ( eval "$*" ) > /dev/null 2>&1; then echo "ready: $description" >> "$calls"; else echo "not ready: $description" >> "$calls"; return 1; fi
}
record() { echo "record $1 $2" >> "$calls"; }
run_script() { echo "run $*" >> "$calls"; }
run_alternative_network
echo "then SKIFF_JOB_ID=$SKIFF_JOB_ID" >> "$calls"
EOF
suite "$home" "$tmp/alternative.sh" > "$tmp/alternative.log" 2>&1 || true
calls=$(cat "$tmp/calls" 2>/dev/null) || true
if grep -qx "ready: the cluster on the alternative settings" <<< "$calls" && grep -q "^run E2E-17-alt .* SKIFF_JOB_ID=4712 " <<< "$calls" && ! grep -q '^record E2E-17-alt' <<< "$calls"; then
    pass "the aggregate waits for the cluster on the alternative settings with its own kubeconfig, and runs case 17 there"
else
    fail "the cluster on the alternative settings: $calls: $(cat "$tmp/alternative.log")"
fi
if grep -qx "ready: a fresh default cluster" <<< "$calls" && grep -qx "then SKIFF_JOB_ID=4713" <<< "$calls"; then
    pass "and then on a fresh default cluster, whose job the suite goes on with"
else
    fail "the fresh default cluster after it: $calls"
fi

# --- the fixture images ------------------------------------------------------------------------
# Inside a bubble /var/lib/skiff is the job's own folder, where no image is: names an older
# `make e2e-images` wrote in fixture.env below /var/lib/skiff/images (the same files, when both
# paths were ~/.skiff) are read below /root/.skiff/images, and other names are kept.
fixture() {  # fixture FIXTURE.ENV [VAR=VALUE...]: the fixture's tag, its two images and its registry
    local home="$tmp/home-fixture"
    mkdir -p "$home/.skiff"
    printf '%s' "$1" > "$home/.skiff/fixture.env"
    shift
    env -u FIXTURE_IMAGE_TAG -u FIXTURE_IMAGE -u FIXTURE_USER_IMAGE -u FIXTURE_REGISTRY HOME="$home" "$@" \
        bash -c 'source "$1/fixture.sh"; echo "$FIXTURE_IMAGE_TAG $FIXTURE_IMAGE $FIXTURE_USER_IMAGE $FIXTURE_REGISTRY"' _ "$lib_dir"
}
older='export FIXTURE_IMAGE_TAG="abc1234"
export FIXTURE_IMAGE="/var/lib/skiff/images/skiff-e2e-fixture.sif"
export FIXTURE_USER_IMAGE="/var/lib/skiff/images/skiff-e2e-fixture-user.sif"
'
out=$(fixture "$older" FIXTURE_REGISTRY=/var/lib/skiff/images)
want="abc1234 /root/.skiff/images/skiff-e2e-fixture.sif /root/.skiff/images/skiff-e2e-fixture-user.sif /root/.skiff/images"
if [ "$out" = "$want" ]; then pass "an older fixture.env's images are read below /root/.skiff"; else fail "an older fixture.env: '$out', want '$want'"; fi
out=$(fixture "$(sed 's|/var/lib/skiff/images/|/root/.skiff/images/|' <<< "$older")")
if [ "$out" = "$want" ]; then pass "and a current one's are as it says"; else fail "a current fixture.env: '$out', want '$want'"; fi
out=$(fixture 'export FIXTURE_IMAGE="/root/.skiff/mine/fixture.sif"
' FIXTURE_REGISTRY=registry.test:5000)
want="3b2c5f4 /root/.skiff/mine/fixture.sif /root/.skiff/images/skiff-e2e-fixture-user.sif registry.test:5000"
if [ "$out" = "$want" ]; then pass "other names are kept"; else fail "other names: '$out', want '$want'"; fi

if [ "$failures" -gt 0 ]; then
    echo "cluster-folder: $failures check(s) failed" >&2
    exit 1
fi
echo "cluster-folder: all checks passed"
