#!/usr/bin/env bash
# Two clusters of one user at once: two Slurm jobs, 4101 on node-a and 4102 on node-b, each running
# the real skiff.slurm, its cluster (skiff_cluster) and its bubble (skiff.sh bubble), with the home
# shared and a scratch directory each. Each cluster's credentials, certificates and slirp4netns
# socket are in its job's own folder, clusters/<job ID>, which its bubble sees as /var/lib/skiff: the
# second job is not refused, nothing of the first changes when it comes up, and the end of one
# leaves the other's in place. Slurm, the nodes' network, socat, slirp4netns
# (test/fake-slirp4netns.py) and Apptainer are stand-ins. Both nodes are this machine, whose /proc,
# /sys and /dev the bubbles' node check reads from a stand-in too (SKIFF_SYS_ROOT), so the test
# needs no /dev/net/tun.
set -euo pipefail
script_dir=$(cd "$(dirname "$0")" && pwd)
# (In /tmp: the slirp4netns sockets below it need short paths, which macOS's temporary directory
# is too long for.)
test_dir=$(mktemp -d /tmp/skiff-clusters.XXXXXX)
# (Everything the jobs start runs from the copies in test_dir, or names it: what a failure leaves
# running is found by it.)
trap 'pkill -KILL -f "$test_dir/" 2>/dev/null || true; rm -rf "$test_dir"' EXIT
mkdir -p "$test_dir/bin" "$test_dir/repo/scripts" "$test_dir/libexec/apptainer/bin" "$test_dir/sys/dev/net"
cp "$script_dir/../scripts/skiff.sh" "$script_dir/../scripts/skiff.slurm" "$test_dir/repo/scripts/"
failures=0
fail() { echo "FAIL $*" >&2; failures=$((failures + 1)); }
pass() { echo "PASS $*"; }

# Slurm: the queue lists the jobs submitted so far (both named skiff-cluster), and no steps.
cat > "$test_dir/bin/squeue" <<'EOF'
#!/usr/bin/env bash
case " $* " in *" -s "*) exit 0 ;; esac
cat "$TEST_DIR/queue" 2>/dev/null
exit 0
EOF
cat > "$test_dir/bin/scontrol" <<'EOF'
#!/usr/bin/env bash
case "$*" in
    "show hostnames "*) tr ',' '\n' <<< "$3" ;;
    *"show node"*) echo "NodeName=node Arch=$(uname -m) CPUTot=8 CPULoad=0.10" ;;
esac
EOF
# srun: a step on the node -w names, which is this machine. The node check and the network probe
# answer as on a ready node (each node has its address on the cluster's network: 192.0.2.1 on
# node-a, 192.0.2.2 on node-b); anything else runs, told its node in TEST_NODE.
cat > "$test_dir/bin/srun" <<'EOF'
#!/usr/bin/env bash
node=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        -w) node=$2; shift 2 ;;
        -*) shift ;;
        *) break ;;
    esac
done
case "$node" in node-b) address=192.0.2.2 ;; *) address=192.0.2.1 ;; esac
case "$*" in
    *'skiff.sh check'*) exit 0 ;;
    *'skiff.sh network-probe '*) echo "dev=eth0 mtu=1500 onlink=yes"; exit 0 ;;
    *'skiff.sh network-probe'*) echo "ip=$address dev=eth0 mtu=1500 speed=10000"; exit 0 ;;
esac
exec env TEST_NODE="$node" "$@"
EOF
# setsid runs what it is given (skiff.slurm runs the srun of a bubble in a session of its own),
# as util-linux's does without one, where a test machine (macOS) has none.
printf '#!/bin/sh\nexec "$@"\n' > "$test_dir/bin/setsid"
cat > "$test_dir/bin/ip" <<'EOF'
#!/usr/bin/env bash
case "${TEST_NODE:-}" in node-b) address=192.0.2.2 ;; *) address=192.0.2.1 ;; esac
case "$*" in
    "-o -4 addr show") echo "2: eth0    inet $address/24 brd 192.0.2.255 scope global eth0\       valid_lft forever preferred_lft forever" ;;
    *) echo "192.0.2.254 dev eth0 src $address uid 0" ;;
esac
EOF
# socat: the relays stay up; as a client of a UNIX socket (the slirp API) it sends its standard
# input and prints the answer, as `socat -t 2 - UNIX-CONNECT:path` does.
cat > "$test_dir/bin/socat" <<'EOF'
#!/usr/bin/env bash
case "$*" in
    *UNIX-CONNECT:*)
        exec python3 -c 'import socket, sys
s = socket.socket(socket.AF_UNIX); s.settimeout(2); s.connect(sys.argv[1].split("UNIX-CONNECT:", 1)[1])
s.sendall(sys.stdin.buffer.read())
try: sys.stdout.buffer.write(s.recv(65536))
except socket.timeout: pass' "$*" ;;
    *) while sleep 1; do :; done ;;
esac
EOF
# slirp4netns: the fake API socket, its state kept apart by job, in fake-<job>/.
cat > "$test_dir/bin/slirp4netns" <<EOF
#!/usr/bin/env bash
export FAKE_SLIRP_DIR="\$TEST_DIR/fake-\${SKIFF_JOB_ID:-none}"
mkdir -p "\$FAKE_SLIRP_DIR"
exec python3 "$script_dir/fake-slirp4netns.py" "\$@"
EOF
# A bubble's instance: it runs until it is stopped.
printf '#!/usr/bin/env bash\nwhile sleep 1; do :; done\n' > "$test_dir/bin/instance"
# Apptainer, for the bubbles of two jobs on one machine: each job's instance (both are bubble1, as
# on two real nodes) is kept apart by the job, in apptainer-<job>/. Its `instance run` writes what
# the image's entrypoint writes below /var/lib/skiff, into the source of the bind it was given there:
# the cluster's CAs and its kubeconfig (the controller's address), and the node's certificate and
# key, each naming the job. A setuid installation (buildcfg): no newuidmap is needed.
cat > "$test_dir/bin/apptainer" <<'EOF'
#!/usr/bin/env bash
dir="$TEST_DIR/apptainer-${SKIFF_JOB_ID:-none}"
mkdir -p "$dir"
alive() { [ -s "$dir/pid" ] && kill -0 "$(cat "$dir/pid")" 2>/dev/null; }
case "$*" in
    --version) echo "apptainer version 1.5.4" ;;
    buildcfg*) echo "LIBEXECDIR=$TEST_DIR/libexec" ;;
    "instance run"*)
        printf '%s\n' "$*" > "$dir/instance-run"
        folder="" host=""
        while [ "$#" -gt 0 ]; do
            case "$1" in
                --bind) case "$2" in *:/var/lib/skiff) folder=${2%:/var/lib/skiff} ;; esac; shift ;;
                --env) case "$2" in HOST_IP=*) host=${2#HOST_IP=} ;; esac; shift ;;
            esac
            shift
        done
        mkdir -p "$folder/tls" "$folder/.certs/$TEST_NODE"
        for ca in server-ca client-ca; do echo "$ca of job $SKIFF_JOB_ID" > "$folder/tls/$ca.crt"; done
        (
            umask 077
            echo "kubelet key of $TEST_NODE" > "$folder/.certs/$TEST_NODE/kubelet.key"
            echo "kubelet certificate of $TEST_NODE, signed by the server-ca of job $SKIFF_JOB_ID" > "$folder/.certs/$TEST_NODE/kubelet.crt"
            printf 'server: https://%s:6443\ncluster of job %s\n' "$host" "$SKIFF_JOB_ID" > "$folder/kubeconfig"
        )
        "$TEST_DIR/bin/instance" > /dev/null 2>&1 < /dev/null &
        echo $! > "$dir/pid" ;;
    "instance list"*)
        echo "INSTANCE NAME    PID      IP    IMAGE"
        if alive; then echo "bubble1          $(cat "$dir/pid")            $HOME/.skiff/images/skiff.sif"; fi ;;
    "instance stop"*)
        if alive; then kill "$(cat "$dir/pid")"; exit 0; fi
        echo 'Error for command "stop": no instance found' >&2
        printf 'Usage:\n  apptainer [global options...] instance stop [stop options...] [instance]\n'
        exit 255 ;;
    *overlay-socket*) exit 0 ;;   # (the helper hands the overlay socket over and ends)
    *"kill -TERM"*) kill "$(cat "$dir/pid")" 2>/dev/null || true ;;   # (the entrypoint stops, and the instance with it)
    *pgrep*) alive ;;
esac
exit 0
EOF
: > "$test_dir/libexec/apptainer/bin/starter-suid"; chmod u+s "$test_dir/libexec/apptainer/bin/starter-suid"
chmod +x "$test_dir/bin/"*

# One home, the development image in it, and the nodes' stand-in /dev/net/tun (a character device
# on a real host; opening it is what matters).
export PATH="$test_dir/bin:$PATH" HOME="$test_dir/home" TEST_DIR="$test_dir" SLURM_SUBMIT_DIR="$test_dir/repo"
export SKIFF_DEV=1 SKIFF_LEASE_INTERVAL=1 SKIFF_SYS_ROOT="$test_dir/sys"
mkdir -p "$HOME/.skiff/images"
: > "$HOME/.skiff/images/skiff.sif"
: > "$test_dir/sys/dev/net/tun"

# up JOB: the job's cluster runs: its supervisor supervises, and its bubble has started.
up() { grep -q 'Supervising the bubbles' "$test_dir/$1.log" 2>/dev/null && grep -q 'Bubble bubble1 started successfully' "$test_dir/$1.log" 2>/dev/null; }
# start JOB NODE: Slurm lists the job from now on, and its batch script runs (its PID in started),
# with a scratch directory of its own; returns once its cluster is up, or has failed.
start() {
    local i
    echo "$1" >> "$test_dir/queue"
    SLURM_JOB_ID=$1 SLURM_JOB_NODELIST=$2 SKIFF_TMP_DIR="$test_dir/scratch-$1" \
        bash "$test_dir/repo/scripts/skiff.slurm" > "$test_dir/$1.log" 2>&1 &
    started=$!
    for i in $(seq 1 600); do
        up "$1" && return 0
        kill -0 "$started" 2>/dev/null || return 1
        sleep 0.1
    done
    return 1
}
# sums JOB NODE: the checksum of each file of the job's folder, or that it is missing.
sums() {
    local file folder="$HOME/.skiff/clusters/$1"
    for file in kubeconfig tls/server-ca.crt tls/client-ca.crt ".certs/$2/kubelet.key" ".certs/$2/kubelet.crt"; do
        if [ -f "$folder/$file" ]; then echo "$file $(cksum < "$folder/$file")"; else echo "$file missing"; fi
    done
}
# answers SOCKET JOB WORD: a request to slirp4netns's API that carries WORD, sent to SOCKET, is
# answered by the job's own slirp4netns.
answers() {
    local reply
    [ -S "$1" ] || return 1
    reply=$(printf '{"execute": "list_hostfwd", "arguments": {"probe": "%s"}}' "$3" | socat -t 2 - "UNIX-CONNECT:$1" 2>/dev/null) || true
    [[ "$reply" == *'"return"'* ]] && grep -qF -- "$3" "$test_dir/fake-$2/requests" 2>/dev/null
}
# socket_of JOB: the API socket the job's slirp4netns was told to make.
socket_of() { sed -n 's/.*--api-socket \([^ ]*\) .*/\1/p' "$test_dir/fake-$1/args" 2>/dev/null || true; }
# the node of each job, and its address
node_of() { case "$1" in 4101) echo node-a ;; *) echo node-b ;; esac; }
address_of() { case "$1" in 4101) echo 192.0.2.1 ;; *) echo 192.0.2.2 ;; esac; }

start 4101 node-a || true
first=$started
first_sums=$(sums 4101 node-a)
start 4102 node-b || true
second=$started

# (1) The second job of the user is not refused, and both clusters run.
if up 4101 && up 4102 && ! grep -q 'already running' "$test_dir/4102.log"; then
    pass "(1) a second job of the user is not refused, and both clusters run"
else
    fail "(1) the clusters: job 4101's output: $(tail -n 5 "$test_dir/4101.log" 2>&1); job 4102's: $(tail -n 5 "$test_dir/4102.log" 2>&1)"
fi
for job in 4101 4102; do
    folder="$HOME/.skiff/clusters/$job"
    node=$(node_of "$job")
    # (2) Each bubble sees its job's folder as /var/lib/skiff and the state directory as /root/.skiff,
    # and its slirp4netns makes its socket in the folder.
    run="$test_dir/apptainer-$job/instance-run"
    if grep -qF -- "--bind $folder:/var/lib/skiff " "$run" 2>/dev/null && grep -qF -- "--bind $HOME/.skiff:/root/.skiff " "$run" \
        && grep -qF -- "--env SKIFF_SLIRP_API=/var/lib/skiff/slirp-bubble1.sock " "$run" && [ "$(socket_of "$job")" = "$folder/slirp-bubble1.sock" ]; then
        pass "(2) job $job's bubble has its own folder as /var/lib/skiff, where its slirp4netns's socket is"
    else
        fail "(2) job $job's bubble was given: $(cat "$run" 2>&1); its slirp4netns: $(cat "$test_dir/fake-$job/args" 2>&1)"
    fi
    # (3) The folder is the user's alone, and holds the job's own kubeconfig, CAs, node certificate
    # and key, and slirp4netns's socket, which answers; each slirp4netns got its node's two forwards.
    mode=$(ls -ld "$folder" 2>/dev/null) || true
    if [[ "$mode" == drwx------* ]] && grep -qx "server: https://$(address_of "$job"):6443" "$folder/kubeconfig" 2>/dev/null \
        && grep -qx "cluster of job $job" "$folder/kubeconfig" && grep -qx "server-ca of job $job" "$folder/tls/server-ca.crt" \
        && grep -qx "client-ca of job $job" "$folder/tls/client-ca.crt" && grep -qx "kubelet key of $node" "$folder/.certs/$node/kubelet.key" \
        && grep -qx "kubelet certificate of $node, signed by the server-ca of job $job" "$folder/.certs/$node/kubelet.crt" \
        && answers "$folder/slirp-bubble1.sock" "$job" "probe-3-$job"; then
        pass "(3) job $job's folder is the user's alone, with its own credentials, certificate and socket"
    else
        fail "(3) job $job's folder: ${mode:-missing}; $(ls -lAR "$folder" 2>&1)"
    fi
    if [ "$(grep -c '"host_port": 10250' "$test_dir/fake-$job/requests" 2>/dev/null)" = 1 ] && [ "$(grep -c '"host_port": 6443' "$test_dir/fake-$job/requests" 2>/dev/null)" = 1 ]; then
        pass "(3) job $job's slirp4netns got the forwards of its node, the kubelet and the API"
    else
        fail "(3) job $job's slirp4netns was asked: $(cat "$test_dir/fake-$job/requests" 2>&1)"
    fi
done
# (4) Job 4102 changed nothing of job 4101: its files, and its slirp4netns still answers on the socket it made.
if [ "$(sums 4101 node-a)" = "$first_sums" ] && [[ "$first_sums" != *missing* ]] && answers "$(socket_of 4101)" 4101 probe-4; then
    pass "(4) the second cluster changed nothing of the first"
else
    fail "(4) job 4101's files were: $first_sums; they are: $(sums 4101 node-a); its socket $(socket_of 4101) answers: $(answers "$(socket_of 4101)" 4101 probe-4 && echo yes || echo no)"
fi
# (5) Nothing of a cluster is in the state directory itself.
left=""
for file in kubeconfig tls .certs; do [ ! -e "$HOME/.skiff/$file" ] || left="$left $file"; done
for file in "$HOME/.skiff"/slirp-*.sock; do [ ! -e "$file" ] || left="$left ${file##*/}"; done
if [ -z "$left" ]; then pass "(5) nothing of a cluster is directly in ~/.skiff"; else fail "(5) in ~/.skiff:$left"; fi

# (6) Job 4101 is told to end: its folder and its lease go, and job 4102 runs on as it was.
second_sums=$(sums 4102 node-b)
kill -TERM "$first" 2>/dev/null || true
rc=0; wait "$first" || rc=$?
if [ "$rc" -eq 143 ] && grep -q 'Cluster cleanup complete.' "$test_dir/4101.log" && [ ! -e "$HOME/.skiff/clusters/4101" ] && [ ! -e "$HOME/.skiff/launcher/4101.lease" ]; then
    pass "(6) the first job ends, and its folder and lease go with it"
else
    fail "(6) the first job ended with $rc: $(tail -n 5 "$test_dir/4101.log" 2>&1); left: $(ls -A "$HOME/.skiff/clusters/4101" "$HOME/.skiff/launcher" 2>&1)"
fi
if [ "$(sums 4102 node-b)" = "$second_sums" ] && [[ "$second_sums" != *missing* ]] && answers "$HOME/.skiff/clusters/4102/slirp-bubble1.sock" 4102 probe-6; then
    pass "(6) the second cluster's files and socket are as they were"
else
    fail "(6) job 4102's files were: $second_sums; they are: $(sums 4102 node-b)"
fi
lease1=$(cat "$HOME/.skiff/launcher/4102.lease" 2>/dev/null) || true; sleep 2.2; lease2=$(cat "$HOME/.skiff/launcher/4102.lease" 2>/dev/null) || true
if [[ "$lease1" =~ ^[0-9]+$ && "$lease2" =~ ^[0-9]+$ ]] && [ "$lease2" -gt "$lease1" ] && kill -0 "$second" 2>/dev/null && up 4102; then
    pass "(6) the second job's supervisor lives and renews its lease"
else
    fail "(6) job 4102's lease was '$lease1', then '$lease2': $(tail -n 5 "$test_dir/4102.log" 2>&1)"
fi

# (7) Job 4102 ends too: no cluster's folder is left.
kill -TERM "$second" 2>/dev/null || true
rc=0; wait "$second" || rc=$?
if [ "$rc" -eq 143 ] && [ -d "$HOME/.skiff/clusters" ] && [ -z "$(ls -A "$HOME/.skiff/clusters")" ]; then
    pass "(7) once both jobs have ended, no cluster's folder is left"
else
    fail "(7) the second job ended with $rc; left: $(ls -A "$HOME/.skiff/clusters" 2>&1)"
fi

if [ "$failures" -gt 0 ]; then
    echo "skiff-clusters: $failures check(s) failed" >&2
    exit 1
fi
echo "skiff-clusters: all checks passed"
