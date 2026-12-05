#!/usr/bin/bash
# The runner VM (Containerfile.runner-vm) end to end: a disposable Forgejo
# in a podman container dispatches a workflow, then a `bcvk ephemeral` VM of
# IMAGE, given the runner registration on a read-only mount, must run it
# with forgejo-runner-job.service and power itself off. Forgejo and the
# VM's container share a podman network of their own, and the guest
# reaches Forgejo at its address there through QEMU's user network. (bcvk
# passes --dns to podman, which rules out --network container:NAME.)
#
# Usage: runner-vm-test.sh IMAGE (e.g. localhost/atomic-linux:runner-vm)
# Environment: BCVK, PODMAN; RUNNER_VM_TIMEOUT_SECS (900), the budget from
# boot to poweroff; FORGEJO_TIMEOUT_SECS (300), for Forgejo to start.

set -euo pipefail

image="${1:?usage: $0 IMAGE}"
BCVK="${BCVK:-bcvk}"
PODMAN="${PODMAN:-podman}"
readonly RUNNER_VM_TIMEOUT_SECS="${RUNNER_VM_TIMEOUT_SECS:-900}"
readonly FORGEJO_TIMEOUT_SECS="${FORGEJO_TIMEOUT_SECS:-300}"
# Forgejo v17.0.1 (rootless), as tests/k3s-ci/pods.yaml pins it.
readonly FORGEJO_IMAGE=data.forgejo.org/forgejo/forgejo@sha256:5ef02fbcf22beef56b8c844952ffad58cfe177b6f98e46e6abb5df90b88dc8d3
# `admin` is a name Forgejo reserves.
readonly FORGEJO_ADMIN=ci-admin
readonly FORGEJO_REPO="${FORGEJO_ADMIN}/ci"
readonly WORKFLOW=hello.yml

run_id=$(</proc/sys/kernel/random/uuid)
net="atomic-linux-runner-vm-net-${run_id:0:8}"
forgejo="atomic-linux-runner-vm-forgejo-${run_id:0:8}"
vm="atomic-linux-runner-vm-${run_id:0:8}"
work=$(mktemp -d)
created_net=0

cleanup() {
	local status=$?
	"${PODMAN}" rm --force --ignore "${vm}" "${forgejo}" >/dev/null || status=1
	if ((created_net)); then
		"${PODMAN}" network rm "${net}" >/dev/null || status=1
	fi
	rm -rf "${work}"
	exit "${status}"
}
trap cleanup EXIT

"${PODMAN}" network create "${net}" >/dev/null
created_net=1
"${PODMAN}" run --detach --name "${forgejo}" --network "${net}" --publish 127.0.0.1::3000 \
	--env FORGEJO__security__INSTALL_LOCK=true "${FORGEJO_IMAGE}" >/dev/null
forgejo_ip=$("${PODMAN}" inspect "${forgejo}" --format "{{ (index .NetworkSettings.Networks \"${net}\").IPAddress }}")
if [[ -z "${forgejo_ip}" ]]; then
	echo "error: Forgejo has no address on ${net}" >&2
	exit 1
fi
forgejo_guest_url="http://${forgejo_ip}:3000/"
port=$("${PODMAN}" port "${forgejo}" 3000/tcp)
port=${port##*:}
deadline=$((SECONDS + FORGEJO_TIMEOUT_SECS))
until curl --fail --silent --max-time 5 --output /dev/null "http://127.0.0.1:${port}/api/healthz"; do
	if ((SECONDS >= deadline)); then
		"${PODMAN}" logs "${forgejo}" >&2 || true
		echo "error: Forgejo did not become healthy within ${FORGEJO_TIMEOUT_SECS}s" >&2
		exit 1
	fi
	sleep 2
done

# The CLI prints the generated password; nobody needs it.
"${PODMAN}" exec "${forgejo}" forgejo admin user create --username "${FORGEJO_ADMIN}" \
	--email "${FORGEJO_ADMIN}@example.org" --random-password --must-change-password=false --admin >/dev/null
token=$("${PODMAN}" exec "${forgejo}" forgejo admin user generate-access-token --username "${FORGEJO_ADMIN}" \
	--token-name runner-vm --scopes all --raw)
# In a file, so the token is in no command line.
(
	umask 077
	printf 'Authorization: token %s\n' "${token}" >"${work}/auth"
)

# The API: METHOD PATH [JSON]. Prints the answer, or Forgejo's error on stderr.
api() {
	local answer
	if ! answer=$(curl --fail-with-body --silent --show-error --max-time 30 --header @"${work}/auth" \
		--header 'Content-Type: application/json' --request "$1" "http://127.0.0.1:${port}/api/v1$2" ${3:+--data "$3"}); then
		printf 'error: %s %s: %s\n' "$1" "$2" "${answer}" >&2
		return 1
	fi
	printf '%s\n' "${answer}"
}

api POST /user/repos '{"name": "ci", "auto_init": true, "default_branch": "main"}' >/dev/null
# The job proves it ran in the runner VM, as the unprivileged runner user.
# shellcheck disable=SC2016 # expanded by the job's shell
workflow=$(printf '%s\n' 'on:' '  workflow_dispatch:' 'jobs:' '  hello:' '    runs-on: runner-vm' '    steps:' \
	'      - shell: sh' \
	'        run: grep -q atomic-linux-runner-vm /usr/share/ublue-os/image-info.json && test "$(id -un)" = runner' |
	base64 -w0)
api POST "/repos/${FORGEJO_REPO}/contents/.forgejo/workflows/${WORKFLOW}" \
	"{\"content\": \"${workflow}\", \"branch\": \"main\"}" >/dev/null
registration=$(api POST "/repos/${FORGEJO_REPO}/actions/runners" '{"name": "runner-vm", "ephemeral": true}')
mkdir "${work}/config"
(
	umask 077
	jq -r --arg url "${forgejo_guest_url}" '"runner:\n  capacity: 1\n  fetch_interval: 1s\n  labels: [\"runner-vm:host\"]\ncache:\n  enabled: false\nserver:\n  connections:\n    ci:\n      url: \($url)\n      uuid: \(.uuid)\n      token: \(.token)"' \
		<<<"${registration}" >"${work}/config/forgejo-runner.yml"
)
run=$(api POST "/repos/${FORGEJO_REPO}/actions/workflows/${WORKFLOW}/dispatches" \
	'{"ref": "main", "return_run_info": true}' | jq -er .id)

# Returns once the guest powers off; the timeout catches a VM that stays up.
start=${SECONDS}
if ! timeout --kill-after=10 "${RUNNER_VM_TIMEOUT_SECS}" "${BCVK}" ephemeral run --rm --name "${vm}" \
	--network "${net}" --ro-bind "${work}/config:runner-config" --memory 4G "${image}"; then
	echo "error: the runner VM failed or did not power off within ${RUNNER_VM_TIMEOUT_SECS}s" >&2
	exit 1
fi
echo "runner VM powered off after $((SECONDS - start))s"

# The runner reports the result as it exits; allow the server a moment.
for _ in $(seq 1 30); do
	status=$(api GET "/repos/${FORGEJO_REPO}/actions/runs/${run}" | jq -r .status)
	case "${status}" in
	success) break ;;
	failure | cancelled | skipped)
		echo "error: workflow run ${run} ended ${status}" >&2
		exit 1
		;;
	esac
	sleep 2
done
if [[ "${status}" != success ]]; then
	echo "error: workflow run ${run} is still ${status}" >&2
	exit 1
fi
echo "runner VM test passed: one Forgejo job ran, then the VM powered off"
