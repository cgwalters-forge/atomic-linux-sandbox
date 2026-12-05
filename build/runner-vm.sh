#!/usr/bin/bash
# The runner VM's layer (Containerfile.runner-vm): the drop-ins under
# custom/runner-vm (see drop-ins.sh) and checksum-pinned releases of
# forgejo-runner, the GitHub Actions runner and agentic-job.

set -euo pipefail

# shellcheck source=build/drop-ins.sh
source /ctx/build/drop-ins.sh

FORGEJO_RUNNER_VERSION='13.2.1'
FORGEJO_RUNNER_SHA256='bb369fe1ecb50fdc983c0b1d993f19b0920df6e5864511892b3cdbf16d858b34'
ACTIONS_RUNNER_VERSION='2.338.2'
ACTIONS_RUNNER_SHA256='baebf204307bac6193480852732f0aba2ae97b6c5597c244f4d5558390147c40'
AGENTIC_JOB_VERSION='v0.6.22'
AGENTIC_JOB_SHA256='7131acb86d58924bc54486245933b786359eaa09ac476dc8b12b5a45221c2609'

workdir=$(mktemp -d)
trap 'rm -rf "${workdir}"' EXIT

# Downloads URL to workdir/NAME and checks it against SHA256.
fetch() {
	local url=$1 sha256=$2 name=$3
	curl --fail --location --proto '=https' --tlsv1.2 --retry 5 --retry-all-errors \
		--connect-timeout 20 --output "${workdir}/${name}" "${url}"
	if ! printf '%s  %s\n' "${sha256}" "${workdir}/${name}" | sha256sum --check --status; then
		echo "error: ${url} does not have SHA-256 ${sha256}" >&2
		return 1
	fi
}

apply_drop_ins /ctx/custom/runner-vm

fetch "https://code.forgejo.org/forgejo/runner/releases/download/v${FORGEJO_RUNNER_VERSION}/forgejo-runner-${FORGEJO_RUNNER_VERSION}-linux-amd64" \
	"${FORGEJO_RUNNER_SHA256}" forgejo-runner
install --mode=0755 "${workdir}/forgejo-runner" /usr/bin/forgejo-runner

fetch "https://github.com/cgwalters-forge/agentic-job/releases/download/${AGENTIC_JOB_VERSION}/agentic-job-x86_64-unknown-linux-musl" \
	"${AGENTIC_JOB_SHA256}" agentic-job
install --mode=0755 "${workdir}/agentic-job" /usr/bin/agentic-job

# The runner writes into its own directory, so actions-runner-job copies
# this read-only tree to /var at each start.
fetch "https://github.com/actions/runner/releases/download/v${ACTIONS_RUNNER_VERSION}/actions-runner-linux-x64-${ACTIONS_RUNNER_VERSION}.tar.gz" \
	"${ACTIONS_RUNNER_SHA256}" actions-runner.tar.gz
install -d /usr/lib/actions-runner
tar -xzf "${workdir}/actions-runner.tar.gz" -C /usr/lib/actions-runner --no-same-owner

forgejo-runner --version
agentic-job --version
