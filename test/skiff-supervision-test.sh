#!/usr/bin/env bash
# Exercise the production batch script with controlled Slurm commands/children.
set -euo pipefail
script_dir=$(cd "$(dirname "$0")" && pwd)
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT
mkdir -p "$test_dir/bin" "$test_dir/repo/scripts"

cat > "$test_dir/bin/scontrol" <<'EOF'
#!/usr/bin/env bash
case "$*" in
    "show node"*) echo "NodeName=controller Arch=x86_64 CoresPerSocket=4 CPUAlloc=0 CPUTot=8 CPULoad=0.10" ;;
    "show hostnames "?*) [ "${TEST_EMPTY_NODES:-0}" = 1 ] || tr ',' '\n' <<< "$3" ;;
    *) [ "${TEST_EMPTY_NODES:-0}" = 1 ] || echo controller ;;
esac
EOF
# squeue lists nothing, or with TEST_STEPS=1 the steps of the job (what `squeue -s` does), and
# with TEST_LISTED the user's Skiff jobs: this one's two components (self), and another (other).
cat > "$test_dir/bin/squeue" <<'EOF'
#!/usr/bin/env bash
case " $* " in
    *" -s "*) if [ "${TEST_STEPS:-0}" = 1 ]; then printf '%s.batch\n%s.extern\n%s.0\n' "$SLURM_JOB_ID" "$SLURM_JOB_ID" "$SLURM_JOB_ID"; fi ;;
    *" --name=skiff-cluster "*)
        case "${TEST_LISTED:-}" in
            self) printf '%s+0\n%s+1\n' "$SLURM_JOB_ID" "$SLURM_JOB_ID" ;;
            other) printf '%s+0\n%s+1\n4242\n' "$SLURM_JOB_ID" "$SLURM_JOB_ID" ;;
        esac ;;
esac
exit 0
EOF
# scancel keeps what it is asked and, as a signal to the tasks of a step does, stops the bubble.
cat > "$test_dir/bin/scancel" <<'EOF'
#!/usr/bin/env bash
mkdir -p "$HOME/.skiff"; echo "$*" >> "$HOME/.skiff/scancel-args"
if [ -s "$HOME/.skiff/bubble-pid" ]; then kill -TERM "$(cat "$HOME/.skiff/bubble-pid")" 2>/dev/null || true; fi
exit 0
EOF
# apptainer says when it is asked to convert an image archive to its SIF, which a job's start never
# does (the bubbles are stand-ins and run nothing).
cat > "$test_dir/bin/apptainer" <<'EOF'
#!/usr/bin/env bash
case "$1" in build) echo "$*" >> "$HOME/.skiff/conversions"; : > "$3" ;; esac
exit 0
EOF
cat > "$test_dir/bin/srun" <<'EOF'
#!/usr/bin/env bash
case "$*" in
    *'skiff.sh network-probe '*)
        # The node's route to the controller (other output may be mixed in, as libraries do).
        echo "libibverbs: Warning: no userspace device-specific driver found"
        echo "dev=enp130s0 mtu=9000 onlink=${TEST_PROBE_ONLINK:-yes}"
        ;;
    *'skiff.sh network-probe'*)
        # The controller's address, as SKIFF_NETWORK chose it (TEST_PROBE=real: by the script itself).
        [ "${TEST_PROBE:-ok}" != real ] || exec bash "${@: -2}"
        [ "${TEST_PROBE:-ok}" = ok ] || { echo "SKIFF_NETWORK: controller has no global IPv4 address on interface ib9" >&2; exit 1; }
        echo "ip=127.0.0.1 dev=enp130s0 mtu=9000 speed=56000"
        ;;
    *'skiff.sh check'*)
        # What a node needs (host programs, a scratch directory) is checked on the node; with
        # TEST_NODE_CHECK=image, the check of the Skiff image on the shared home runs for real.
        case "${TEST_NODE_CHECK:-ok}" in
            ok) exit 0 ;;
            image) exec bash -c 'source "$1"; skiff_check_images' _ "${@: -3:1}" ;;
            *) echo "controller: required program(s) not found in PATH: socat" >&2; exit 1 ;;
        esac
        ;;
    *'skiff.sh bubble'*)
        # The bubble of a node is the stand-in below, not the real script (which
        # skiff.slurm has sourced for its functions). What the step was asked for is kept.
        mkdir -p "$HOME/.skiff"; echo "$*" >> "$HOME/.skiff/step-args"
        exec "$FAKE_BUBBLE"
        ;;
    *'apptainer instance stop bubble'*)
        # The clean-up's sweep after the bubbles stopped their own instances: Apptainer's answer.
        echo 'Error for command "stop": no instance found' >&2
        printf 'Usage:\n  apptainer [global options...] instance stop [stop options...] [instance]\n'
        exit 1
        ;;
    *) exit 0 ;;
esac
EOF
# setsid keeps what it runs (skiff.slurm runs the srun of a bubble in a session of its own) and
# runs it, as util-linux's does without one, where a test machine (macOS) has none.
cat > "$test_dir/bin/setsid" <<'EOF'
#!/usr/bin/env bash
mkdir -p "$HOME/.skiff"; echo "$*" >> "$HOME/.skiff/setsid-args"
exec "$@"
EOF
# curl: the registries answer (with the 401 of a client without credentials), for the image's check.
printf '#!/bin/sh\nprintf 401\n' > "$test_dir/bin/curl"
# The stand-in bubble makes the controller's credentials in the job's own folder (what the bubble
# sees as /var/lib/skiff), and says in stale-seen what of an earlier cluster it found there.
cat > "$test_dir/fake-bubble" <<'EOF'
#!/usr/bin/env bash
if [ "$TEST_CHILD_MODE" = early ]; then exit 9; fi
folder="$HOME/.skiff/clusters/$SKIFF_JOB_ID"
for file in kubeconfig .certs; do [ ! -e "$folder/$file" ] || echo "$folder/$file" >> "$HOME/.skiff/stale-seen"; done
mkdir -p "$folder/tls"
echo "$SKIFF_JOB_INSTANCE" >> "$HOME/.skiff/instances"
echo "$CONTROLLER_IP $SKIFF_UPLINK_MTU $SKIFF_POD_MTU" > "$HOME/.skiff/bubble-env"
touch "$folder/kubeconfig" "$folder/tls/server-ca.crt"
if [ "$TEST_CHILD_MODE" = term ]; then
    # Until its lease says stop, as the real bubble reads it (it then ends as on a TERM), or a
    # signal ends it.
    echo $$ > "$HOME/.skiff/bubble-pid"
    for attempt in $(seq 1 300); do
        if [ "$(cut -d' ' -f1 "${SKIFF_LEASE:-/nonexistent}" 2>/dev/null)" = stop ]; then
            echo "$SKIFF_LEASE" >> "$HOME/.skiff/lease-seen"
            exit 143
        fi
        sleep 0.1
    done
    exit 1
fi
sleep 0.1
exit "$TEST_CHILD_MODE"
EOF
cp "$script_dir/../scripts/skiff.sh" "$test_dir/repo/scripts/"
# a release: the version beside the scripts' folder, and its image archive in each home (below)
echo "9.9.9-test" > "$test_dir/repo/VERSION"
# the images' name of this host's architecture, and of the other one Skiff runs on
case "$(uname -m)" in x86_64) arch=amd64 other=arm64 ;; *) arch=arm64 other=amd64 ;; esac
# release_images HOME ARCH...: the release's image for each architecture in the home, as `skiff.sh
# download` leaves it: the archive, and the SIF made from it, which is not older (a job's start
# converts nothing).
release_images() {
    local home="$1" a
    shift
    mkdir -p "$home/.skiff/images"
    for a in "$@"; do
        : > "$home/.skiff/images/skiff-9.9.9-test-$a.tar"
        touch -t 202001010000 "$home/.skiff/images/skiff-9.9.9-test-$a.tar"
        : > "$home/.skiff/images/skiff-9.9.9-test-$a.sif"
    done
}
chmod +x "$test_dir/bin/"* "$test_dir/fake-bubble"
export FAKE_BUBBLE="$test_dir/fake-bubble"
export PATH="$test_dir/bin:$PATH"
export SLURM_JOB_NODELIST=controller SLURM_SUBMIT_DIR="$test_dir/repo" SKIFF_DEV=0
# The state directory is the user's ~/.skiff and cannot be changed: each run gets a
# home of its own. The scratch directory is a setting; it is kept out of the real /tmp.
export SKIFF_TMP_DIR="$test_dir/scratch"

check_result() {
    local label="$1" expected="$2" actual="$3"
    [ "$actual" -eq "$expected" ] || { echo "$label: exit $actual, expected $expected" >&2; exit 1; }
    [ "$(cat "$HOME/.skiff/job-results/$SLURM_JOB_ID.exit")" = "$expected" ] || {
        echo "$label: batch result marker lost exit status" >&2; exit 1;
    }
}

# An invalid configuration stops the job before any bubble starts, and says why.
export SLURM_JOB_ID=8999 HOME="$test_dir/home-invalid" TEST_CHILD_MODE=0 SKIFF_DEV=0 TEST_EMPTY_NODES=0
rc=0
SKIFF_POD_MTU=1500 bash "$script_dir/../scripts/skiff.slurm" > "$test_dir/invalid.log" 2>&1 || rc=$?
[ "$rc" -eq 1 ] || { echo "invalid configuration: exit $rc, expected 1" >&2; exit 1; }
grep -q 'SKIFF_POD_MTU (1500) leaves no room for VXLAN' "$test_dir/invalid.log" || { echo "invalid configuration: no reason given" >&2; cat "$test_dir/invalid.log" >&2; exit 1; }
if grep -q 'Starting Controller' "$test_dir/invalid.log"; then echo "invalid configuration: a bubble was started" >&2; exit 1; fi
# ... and so does a job whose skiff.sh is nowhere to be found.
mv "$test_dir/repo/scripts/skiff.sh" "$test_dir/skiff.sh.away"
rc=0
SLURM_JOB_ID=8998 HOME="$test_dir/home-nohelper" bash "$script_dir/../scripts/skiff.slurm" > "$test_dir/nohelper.log" 2>&1 || rc=$?
[ "$rc" -eq 1 ] && grep -q 'skiff.sh not found' "$test_dir/nohelper.log" || { echo "missing helper: exit $rc" >&2; cat "$test_dir/nohelper.log" >&2; exit 1; }
mv "$test_dir/skiff.sh.away" "$test_dir/repo/scripts/skiff.sh"

# A node that lacks a host program, or whose scratch directory cannot be used, stops the
# job before any bubble starts, naming the problem.
rc=0
SLURM_JOB_ID=8997 HOME="$test_dir/home-badnode" TEST_NODE_CHECK=missing bash "$script_dir/../scripts/skiff.slurm" > "$test_dir/badnode.log" 2>&1 || rc=$?
[ "$rc" -eq 1 ] || { echo "bad node: exit $rc, expected 1" >&2; cat "$test_dir/badnode.log" >&2; exit 1; }
grep -q 'required program(s) not found in PATH: socat' "$test_dir/badnode.log" && grep -q 'nothing was started' "$test_dir/badnode.log" || { echo "bad node: no reason given" >&2; cat "$test_dir/badnode.log" >&2; exit 1; }
if grep -q 'Starting Controller' "$test_dir/badnode.log"; then echo "bad node: a bubble was started" >&2; exit 1; fi
# ... and an invalid scratch directory is refused with the rest of the configuration.
rc=0
SLURM_JOB_ID=8996 HOME="$test_dir/home-badtmp" SKIFF_TMP_DIR=relative/scratch bash "$script_dir/../scripts/skiff.slurm" > "$test_dir/badtmp.log" 2>&1 || rc=$?
[ "$rc" -eq 1 ] && grep -q 'SKIFF_TMP_DIR.*absolute path' "$test_dir/badtmp.log" || { echo "bad scratch directory: exit $rc" >&2; cat "$test_dir/badtmp.log" >&2; exit 1; }

# An archive newer than its SIF (an image that `skiff.sh download` did not convert) stops the job
# before any bubble starts, with nothing converted. The node's check finds the node's own
# architecture's on the node, and says what to run, before the job's generic line ...
release_images "$test_dir/home-newer" "$arch"
touch -t 202101010000 "$test_dir/home-newer/.skiff/images/skiff-9.9.9-test-$arch.tar"
touch -t 202001010000 "$test_dir/home-newer/.skiff/images/skiff-9.9.9-test-$arch.sif"
rc=0
SLURM_JOB_ID=8991 HOME="$test_dir/home-newer" TEST_NODE_CHECK=image bash "$script_dir/../scripts/skiff.slurm" > "$test_dir/newer.log" 2>&1 || rc=$?
said=$(grep -nxF -- "$(hostname): skiff-9.9.9-test-$arch.tar in $test_dir/home-newer/.skiff/images has not been converted to skiff-9.9.9-test-$arch.sif, and a job's start does not convert it: run 'bash skiff.sh download' first" "$test_dir/newer.log" | cut -d: -f1) || true
generic=$(grep -nxF -- 'ERROR: 1 node(s) cannot run Skiff; nothing was started.' "$test_dir/newer.log" | cut -d: -f1) || true
[ "$rc" -eq 1 ] && [ -n "$said" ] && [ -n "$generic" ] && [ "$said" -lt "$generic" ] || { echo "an archive newer than its SIF on the node: exit $rc" >&2; cat "$test_dir/newer.log" >&2; exit 1; }
if grep -q 'Starting Controller' "$test_dir/newer.log" || [ -e "$test_dir/home-newer/.skiff/conversions" ]; then echo "an archive newer than its SIF on the node: a bubble was started, or an image converted" >&2; exit 1; fi
# ... and the start's own check finds the other architecture's, which no node of this one checks,
# and names it in the download that converts it (one without --arch converts only the archives of
# its own host and of Slurm's nodes, and a home may hold one of neither).
release_images "$test_dir/home-newer-other" "$arch" "$other"
touch -t 202101010000 "$test_dir/home-newer-other/.skiff/images/skiff-9.9.9-test-$other.tar"
touch -t 202001010000 "$test_dir/home-newer-other/.skiff/images/skiff-9.9.9-test-$other.sif"
rc=0
SLURM_JOB_ID=8990 HOME="$test_dir/home-newer-other" TEST_NODE_CHECK=image bash "$script_dir/../scripts/skiff.slurm" > "$test_dir/newer-other.log" 2>&1 || rc=$?
[ "$rc" -eq 1 ] && grep -qF "ERROR: $test_dir/home-newer-other/.skiff/images/skiff-9.9.9-test-$other.sif is missing or older than $test_dir/home-newer-other/.skiff/images/skiff-9.9.9-test-$other.tar: run 'skiff.sh download --arch $other'" "$test_dir/newer-other.log" \
    || { echo "an archive newer than its SIF of the other architecture: exit $rc" >&2; cat "$test_dir/newer-other.log" >&2; exit 1; }
if grep -q 'Starting Controller' "$test_dir/newer-other.log" || [ -e "$test_dir/home-newer-other/.skiff/conversions" ]; then echo "an archive newer than its SIF of the other architecture: a bubble was started, or an image converted" >&2; exit 1; fi

# One cluster per job ID, each in a folder of its own: a cluster of skiff.sh start that is alive (its
# lease is fresh; its supervisor on another host) refuses no Slurm job, and keeps its record and lease.
mkdir -p "$test_dir/home-launcher/.skiff/launcher"
release_images "$test_dir/home-launcher" "$arch"
printf 'job=1000\nhost=another-host\npid=1\nnodes=another-host\noutput=/x\nstarted=then\n' > "$test_dir/home-launcher/.skiff/launcher/cluster"
date +%s > "$test_dir/home-launcher/.skiff/launcher/1000.lease"
rc=0
SLURM_JOB_ID=8995 HOME="$test_dir/home-launcher" bash "$script_dir/../scripts/skiff.slurm" > "$test_dir/launcher.log" 2>&1 || rc=$?
grep -q 'Starting Controller' "$test_dir/launcher.log" && ! grep -q 'already running' "$test_dir/launcher.log" || { echo "a running cluster of the launcher refused a Slurm job: exit $rc" >&2; cat "$test_dir/launcher.log" >&2; exit 1; }
[ -s "$test_dir/home-launcher/.skiff/launcher/cluster" ] && [ -s "$test_dir/home-launcher/.skiff/launcher/1000.lease" ] || { echo "a Slurm job removed the record or the lease of a cluster of the launcher" >&2; exit 1; }
# A second supervisor of a job's ID while the first lives (its lease is fresh) is refused before any
# bubble starts, and the first one's folder and lease stay as they are.
mkdir -p "$test_dir/home-sameid/.skiff/launcher" "$test_dir/home-sameid/.skiff/clusters/8994"
release_images "$test_dir/home-sameid" "$arch"
echo "the live cluster's" > "$test_dir/home-sameid/.skiff/clusters/8994/kubeconfig"
date +%s > "$test_dir/home-sameid/.skiff/launcher/8994.lease"
lease=$(cat "$test_dir/home-sameid/.skiff/launcher/8994.lease")
rc=0
SLURM_JOB_ID=8994 HOME="$test_dir/home-sameid" bash "$script_dir/../scripts/skiff.slurm" > "$test_dir/sameid.log" 2>&1 || rc=$?
[ "$rc" -eq 1 ] && grep -q 'a cluster of job 8994 is already running' "$test_dir/sameid.log" || { echo "a live job of the same ID: exit $rc" >&2; cat "$test_dir/sameid.log" >&2; exit 1; }
if grep -q 'Starting Controller' "$test_dir/sameid.log"; then echo "a live job of the same ID: a bubble was started" >&2; exit 1; fi
[ "$(cat "$test_dir/home-sameid/.skiff/clusters/8994/kubeconfig")" = "the live cluster's" ] && [ "$(cat "$test_dir/home-sameid/.skiff/launcher/8994.lease")" = "$lease" ] \
    || { echo "a live job of the same ID: its folder or its lease was changed" >&2; exit 1; }
# A job of the same ID that is gone (its lease is older than its expiry, or says stop) refuses
# nothing, and what it left in the folder is gone before the bubble starts.
for gone in "8993 $(( $(date +%s) - 120 ))" "8992 stop $(date +%s)"; do
    job=${gone%% *}
    home="$test_dir/home-gone-$job"
    mkdir -p "$home/.skiff/launcher" "$home/.skiff/clusters/$job/tls" "$home/.skiff/clusters/$job/.certs/old"
    release_images "$home" "$arch"
    touch "$home/.skiff/clusters/$job/kubeconfig" "$home/.skiff/clusters/$job/tls/server-ca.crt" "$home/.skiff/clusters/$job/.certs/old/kubelet.crt"
    echo "${gone#* }" > "$home/.skiff/launcher/$job.lease"
    rc=0
    SLURM_JOB_ID=$job HOME="$home" bash "$script_dir/../scripts/skiff.slurm" > "$test_dir/gone-$job.log" 2>&1 || rc=$?
    grep -q 'Starting Controller' "$test_dir/gone-$job.log" && [ ! -s "$home/.skiff/stale-seen" ] \
        || { echo "a gone job of the same ID (its lease: ${gone#* }): exit $rc, found by the bubble: $(cat "$home/.skiff/stale-seen" 2>/dev/null)" >&2; cat "$test_dir/gone-$job.log" >&2; exit 1; }
done

job=9000
for mode in 7 0 early empty term termsteps termnolease; do
    job=$((job + 1))
    export SLURM_JOB_ID="$job" HOME="$test_dir/home-$mode" TEST_CHILD_MODE="$mode" TEST_STEPS=0
    # (termsteps: the job is told to end while its steps are listed by Slurm, as they are on a
    # cluster; termnolease: so is it, and its bubbles' lease cannot be written then)
    case "$mode" in termsteps|termnolease) export TEST_CHILD_MODE=term TEST_STEPS=1 ;; esac
    export SKIFF_DEV=0
    [ "$mode" != 7 ] || unset SKIFF_DEV
    export TEST_EMPTY_NODES=0
    [ "$mode" != empty ] || export TEST_EMPTY_NODES=1
    # the release's image for each architecture (a cluster whose nodes are of either)
    release_images "$HOME" "$arch" "$other"
    rc=0
    if [ "$TEST_CHILD_MODE" = term ]; then
        bash "$script_dir/../scripts/skiff.slurm" > "$test_dir/$mode.log" 2>&1 &
        supervisor_pid=$!
        for attempt in $(seq 1 50); do
            if grep -q 'Supervising the bubbles' "$test_dir/$mode.log"; then break; fi
            sleep 0.1
        done
        grep -q 'Supervising the bubbles' "$test_dir/$mode.log" || { cat "$test_dir/$mode.log"; exit 1; }
        # While it runs, its cluster's files are in the job's own folder, which only the user can
        # read, and the job says how to connect with the kubeconfig there.
        folder=$(ls -ld "$HOME/.skiff/clusters/$SLURM_JOB_ID" 2>/dev/null) || true
        [[ "$folder" == drwx------* ]] || { echo "$mode: the job's folder is not the user's alone: ${folder:-missing}" >&2; exit 1; }
        grep -qx "  export KUBECONFIG=$HOME/.skiff/clusters/$SLURM_JOB_ID/kubeconfig" "$test_dir/$mode.log" || { echo "$mode: the job does not say how to connect with its folder's kubeconfig" >&2; cat "$test_dir/$mode.log" >&2; exit 1; }
        if [ "$mode" = termnolease ]; then
            # (a directory in the lease's place: `stop` cannot be written there, whatever renews it)
            lease="$HOME/.skiff/launcher/$SLURM_JOB_ID.lease"
            until [ -d "$lease" ]; do rm -f "$lease"; mkdir "$lease" 2>/dev/null || true; done
        fi
        kill -TERM "$supervisor_pid"
        wait "$supervisor_pid" || rc=$?
        expected=143
    else
        bash "$script_dir/../scripts/skiff.slurm" > "$test_dir/$mode.log" 2>&1 || rc=$?
        case "$mode" in 7) expected=7 ;; early) expected=9 ;; *) expected=1 ;; esac
    fi
    check_result "$mode" "$expected" "$rc"
    # The job's folder goes with the job, however it ended.
    [ ! -e "$HOME/.skiff/clusters/$SLURM_JOB_ID" ] || { echo "$mode: the job's folder was left behind: $(ls -A "$HOME/.skiff/clusters/$SLURM_JOB_ID")" >&2; exit 1; }
    # Told to end, the job tells its bubbles to stop through their lease and signals none of its
    # steps, whether Slurm lists them or not, and the lease goes with the job; where the lease
    # cannot be written, it signals the tasks of each step instead (TERM, so the bubble drains its
    # pods) and not the srun that started it; never the batch or extern step.
    case "$mode" in
        term|termsteps)
            [ -s "$HOME/.skiff/lease-seen" ] || { echo "$mode: the bubble was not told to stop through its lease" >&2; exit 1; }
            [ ! -e "$HOME/.skiff/scancel-args" ] || { echo "$mode: a step was signalled although the lease told the bubble: $(cat "$HOME/.skiff/scancel-args")" >&2; exit 1; }
            [ ! -e "$HOME/.skiff/launcher/$SLURM_JOB_ID.lease" ] || { echo "$mode: the job's lease was left behind" >&2; exit 1; }
            ;;
        termnolease)
            grep -qx -- "--signal=TERM ${SLURM_JOB_ID}.0" "$HOME/.skiff/scancel-args" || { echo "$mode: the step was not signalled: $(cat "$HOME/.skiff/scancel-args" 2>&1)" >&2; exit 1; }
            if grep -qE 'batch|extern' "$HOME/.skiff/scancel-args"; then echo "$mode: a step that is not a bubble was signalled" >&2; exit 1; fi
            ;;
    esac
    # The srun of a node's bubble runs in a session of its own (setsid): out of the process group
    # of the job's script, which psslurm signals as a whole.
    if [ "$mode" != empty ]; then
        grep -q -- '^srun --nodes=1 -w controller --exclusive' "$HOME/.skiff/setsid-args" || { echo "$mode: the bubble's srun was not given a session of its own: $(cat "$HOME/.skiff/setsid-args" 2>&1)" >&2; exit 1; }
    fi
    # Every job's bubbles are told the job's own volume directory name.
    if [ "$mode" != empty ] && [ "$mode" != early ]; then
        grep -Eq "^${SLURM_JOB_ID}-[0-9a-f]{8}\$" "$HOME/.skiff/instances" || { echo "$mode: the bubble was not given this job's volume directory name: $(cat "$HOME/.skiff/instances" 2>&1)" >&2; exit 1; }
    fi
    # The step of a node's bubble asks for all the CPUs of the node (a step has one unless it
    # asks), because they are what the node advertises and the pods can use.
    if [ "$mode" != empty ] && [ "$mode" != early ]; then
        grep -q -- '--exclusive --cpus-per-task=8 bash' "$HOME/.skiff/step-args" || { echo "$mode: the bubble's step did not ask for the node's CPUs: $(cat "$HOME/.skiff/step-args" 2>&1)" >&2; exit 1; }
    fi
    # The clean-up's sweep finds nothing left to stop, and says nothing about it.
    if grep -q 'instance stop \[stop options' "$test_dir/$mode.log"; then
        echo "$mode: the clean-up printed Apptainer's usage text" >&2; exit 1
    fi
    # The job runs the release's images as `skiff.sh download` made them, the SIF of its version
    # for each architecture, and converts nothing.
    [ ! -e "$HOME/.skiff/conversions" ] || { echo "$mode: the job converted an image: $(cat "$HOME/.skiff/conversions")" >&2; exit 1; }
    if [ "$mode" != empty ]; then
        for a in "$arch" "$other"; do
            grep -q "^Image: $HOME/.skiff/images/skiff-9.9.9-test-$a.sif\$" "$test_dir/$mode.log" || { echo "$mode: the job did not take the release's image for $a" >&2; cat "$test_dir/$mode.log" >&2; exit 1; }
        done
    fi
    # The network and the MTU come from the probes: the bubbles get the controller's address
    # and the nodes' smallest MTU (and the pod MTU that follows from it), the log says so.
    if [ "$mode" = 0 ]; then
        [ "$(cat "$HOME/.skiff/bubble-env")" = "127.0.0.1 9000 8950" ] || { echo "$mode: the bubble got '$(cat "$HOME/.skiff/bubble-env")', not the probed address and MTU" >&2; exit 1; }
        grep -q 'Network: *enp130s0 127.0.0.1 (56000 Mb/s, SKIFF_NETWORK=auto)' "$test_dir/$mode.log" && grep -q 'MTU: *pods 8950, bubble link 9000 (from the interfaces)' "$test_dir/$mode.log" || { echo "$mode: the log does not state the network and the MTU" >&2; cat "$test_dir/$mode.log" >&2; exit 1; }
    fi
done

# Chosen MTUs stay as they are (the uplink's, or the pod's alone), a node that reaches the
# controller through a gateway leaves the default with a warning, and a network that cannot
# be had stops the job before anything starts.
job=9100
mtu_run() { # mtu_run NAME VAR=value...: run a job that ends at once, leave its log in $test_dir/NAME.log
    local name="$1"
    shift
    job=$((job + 1))
    rc=0
    release_images "$test_dir/home-$name" "$arch"
    env SLURM_JOB_ID="$job" HOME="$test_dir/home-$name" TEST_CHILD_MODE=0 "$@" bash "$script_dir/../scripts/skiff.slurm" > "$test_dir/$name.log" 2>&1 || rc=$?
}
mtu_run uplink-set SKIFF_UPLINK_MTU=1600
[ "$(cat "$test_dir/home-uplink-set/.skiff/bubble-env")" = "127.0.0.1 1600 1550" ] && grep -q 'bubble link 1600 (set)' "$test_dir/uplink-set.log" || { echo "an uplink MTU the user set was not kept" >&2; cat "$test_dir/uplink-set.log" >&2; exit 1; }
mtu_run pod-set SKIFF_POD_MTU=1400
[ "$(cat "$test_dir/home-pod-set/.skiff/bubble-env")" = "127.0.0.1 1500 1400" ] && grep -q 'pods 1400, bubble link 1500 (set)' "$test_dir/pod-set.log" || { echo "a pod MTU the user set was not kept" >&2; cat "$test_dir/pod-set.log" >&2; exit 1; }
mtu_run routed TEST_PROBE_ONLINK=no
[ "$(cat "$test_dir/home-routed/.skiff/bubble-env")" = "127.0.0.1 1500 1450" ] && grep -q 'through a gateway' "$test_dir/routed.log" && grep -q 'bubble link 1500 (default)' "$test_dir/routed.log" || { echo "a routed path did not keep the default MTU" >&2; cat "$test_dir/routed.log" >&2; exit 1; }
mtu_run no-network TEST_PROBE=none SKIFF_NETWORK=ib9
[ "$rc" -eq 1 ] && grep -q 'no global IPv4 address on interface ib9' "$test_dir/no-network.log" && ! grep -q 'Starting Controller' "$test_dir/no-network.log" || { echo "a network that cannot be had did not stop the job: exit $rc" >&2; cat "$test_dir/no-network.log" >&2; exit 1; }
mtu_run bad-network SKIFF_NETWORK=10.0.1.5 TEST_PROBE=real
[ "$rc" -eq 1 ] && grep -q 'SKIFF_NETWORK.*not auto, an interface name' "$test_dir/bad-network.log" || { echo "an invalid SKIFF_NETWORK was not refused: exit $rc" >&2; cat "$test_dir/bad-network.log" >&2; exit 1; }

# A heterogeneous job (sbatch ... : ...): the nodes of its components, in order, the first the
# controller's, and the step of each bubble in its node's component. Neither its own components,
# which squeue lists as JOB+0 and JOB+1, nor another Skiff job refuse it.
het_run() { # het_run NAME VAR=value...: a job of two components (controller; worker1) that ends at once
    local name="$1"
    shift
    job=$((job + 1))
    rc=0
    release_images "$test_dir/home-$name" "$arch"
    env SLURM_JOB_ID="$job" HOME="$test_dir/home-$name" TEST_CHILD_MODE=0 SLURM_HET_SIZE=2 \
        SLURM_JOB_NODELIST_HET_GROUP_0=controller SLURM_JOB_NODELIST_HET_GROUP_1=worker1 "$@" \
        bash "$script_dir/../scripts/skiff.slurm" > "$test_dir/$name.log" 2>&1 || rc=$?
}
job=9200
het_run het TEST_LISTED=self
grep -q '^  Nodes: controller worker1$' "$test_dir/het.log" \
    && grep -q -- '-w controller --het-group=0 --exclusive --cpus-per-task=8 bash' "$test_dir/home-het/.skiff/step-args" \
    && grep -q -- '-w worker1 --het-group=1 --exclusive --cpus-per-task=8 bash' "$test_dir/home-het/.skiff/step-args" \
    || { echo "a heterogeneous job: its nodes, or the component of their steps, were not taken: exit $rc" >&2; cat "$test_dir/het.log" "$test_dir/home-het/.skiff/step-args" >&2; exit 1; }
het_run het-other TEST_LISTED=other
grep -q 'Starting Controller' "$test_dir/het-other.log" && ! grep -q 'already running' "$test_dir/het-other.log" || { echo "another Skiff job refused a heterogeneous one: exit $rc" >&2; cat "$test_dir/het-other.log" >&2; exit 1; }
