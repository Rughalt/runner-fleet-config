#!/usr/bin/env bash
set -Eeuo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
cd "$work"
mkdir -p shim host fixture/bin
export WORK="$work"
export FIXTURE_LOG="$work/events"
export PATH="$work/shim:/usr/bin:/bin"
# Run the actual entry point against isolated paths and a synthetic Ubuntu host.
sed -e 's/\$EUID -eq 0/1 -eq 1/' \
  -e "s|/etc/os-release|$work/host/os-release|g" \
  -e "s|/etc/runner-fleet-config|$work/host/state|g" \
  -e "s|/opt/actions-runner|$work/host/runner|g" \
  -e "s|/opt/hostedtoolcache|$work/host/toolcache|g" \
  -e "s|/etc/sudoers.d/|$work/host/|g" \
  -e "s|/run/lock/runner-fleet-potato.lock|$work/host/potato.lock|g" \
  "$root/provision-potato-runner.sh" >provision.sh
printf 'ID=ubuntu\n' >host/os-release
cat > shim/exec-fake <<'SH'
#!/usr/bin/env bash
set -Eeuo pipefail
cmd="${0##*/}"
[[ ! -v GH_TOKEN ]] || { echo "PAT leaked to $cmd" >&2; exit 97; }
printf '%s %s\n' "$cmd" "$*" >>"$FIXTURE_LOG"
case "$cmd" in
  apt-get)
    if [[ " $* " == *' docker.io '* ]]; then
      [[ " $* " == *' --no-remove '* ]]
      ln -s exec-fake "$WORK/shim/docker"
    fi
    ;;
  getent|id|usermod|chown|docker) ;;
  dpkg-query) exit 1 ;;
  dpkg) printf 'amd64\n' ;;
  systemctl)
    [[ "${1:-}" != cat && "${BROKEN_DOCKER:-0}" != 1 ]]
    ;;
  install)
    args=()
    while (($#)); do
      case "$1" in
        -o|-g) shift 2 ;;
        *) args+=("$1"); shift ;;
      esac
    done
    /usr/bin/install "${args[@]}"
    ;;
  runuser)
    shift 3
    "$@"
    ;;
  curl)
    [[ "$*" != *FAKE_PAT* && "$*" != *BAD_PAT* ]]
    if [[ " $* " == *' --config - '* ]]; then
      IFS= read -r auth
      [[ "$auth" == 'header = "Authorization: Bearer FAKE_PAT"' ]]
    fi
    u=''
    for arg; do [[ "$arg" != https://* ]] || u="$arg"; done
    case "$u" in
      https://api.github.com/repos/actions/runner/releases/latest)
        jq -nc --arg digest "$(cut -d' ' -f1 "$WORK/digest")" \
          '{tag_name:"v1.2.3",assets:[{name:"actions-runner-linux-x64-1.2.3.tar.gz",browser_download_url:"https://github.com/download-fixture",digest:("sha256:"+$digest)}]}' ;;
      https://github.com/download-fixture) cp "$WORK/runner.tar.gz" "${@: -1}" ;;
      https://api.github.com/repos/queen/hers|https://api.github.com/repos/queen/other)
        printf '{"private":%s}\n' "${PRIVATE_REPO:-true}" ;;
      */actions/runners\?*)
        dir="$WORK/host/runner"
        [[ "$u" != */queen/other/* ]] || dir+="-repos/queen/other"
        if [[ -f "$dir/.runner" ]]; then
          printf '{"total_count":1,"runners":[{"name":"zimniok","id":123,"status":"online"}]}\n'
        else
          printf '{"total_count":0,"runners":[]}\n'
        fi ;;
      */actions/runners/registration-token) printf '{"token":"fixture-registration-token"}\n' ;;
      */actions/runners/123) [[ " $* " == *' -X DELETE '* ]] ;;
      *) printf 'Unexpected URL: %s\n' "$u" >&2; exit 96 ;;
    esac
    ;;
  *) exit 98 ;;
esac
SH
chmod +x shim/exec-fake
for name in apt-get getent id usermod chown dpkg-query dpkg systemctl install runuser curl; do ln -s exec-fake "shim/$name"; done
cat >fixture/config.sh <<'SH'
#!/usr/bin/env bash
set -Eeuo pipefail
[[ ! -v GH_TOKEN ]]
printf 'config %s\n' "$*" >>"$FIXTURE_LOG"
url='' name=''
while (($#)); do
  case "$1" in
    --url) url="$2"; shift ;;
    --name) name="$2"; shift ;;
  esac
  shift
done
jq -nc --arg n "$name" --arg u "$url" '{agentName:$n,gitHubUrl:$u}' >.runner
SH
cat >fixture/svc.sh <<'SH'
#!/usr/bin/env bash
set -eu
printf 'svc %s\n' "$*" >>"$FIXTURE_LOG"
if [[ "$1" == install ]]; then
  echo "actions.runner.fixture.${PWD##*/}.service" >.service
fi
SH
printf '#!/bin/sh\nexit 0\n' >fixture/bin/installdependencies.sh
chmod +x fixture/{config.sh,svc.sh,bin/installdependencies.sh}
tar czf runner.tar.gz -C fixture .
sha256sum runner.tar.gz >digest
cat >fix-runner-tools.sh <<'SH'
write_apply_runner_env_script() {
  printf '#!/bin/sh\nexit 0\n' >"$1"
  chmod +x "$1"
}
SH
printf '#!/bin/sh\necho tune >>"$FIXTURE_LOG"\n' >apply-docker-limits.sh
chmod +x apply-docker-limits.sh
: >"$FIXTURE_LOG"

run_repo() {
  GH_TOKEN=FAKE_PAT GITHUB_REPO="${REPO:-queen/hers}" RUNNER_NAME=zimniok bash ./provision.sh "$@"
}
must_fail() {
  if "$@" >out 2>&1; then echo "Expected failure: $*" >&2; exit 1; fi
}
must_fail env PRIVATE_REPO=false GH_TOKEN=FAKE_PAT GITHUB_REPO=queen/hers bash ./provision.sh
grep -q 'Repository must be confirmed private' out
! grep -q 'docker.io' "$FIXTURE_LOG"

run_repo
jq -e '.github_repo == "queen/hers" and .org == "" and .name == "zimniok"' host/state/potato-runner.json >/dev/null
grep -q 'install -y --no-install-recommends --no-remove docker.io' "$FIXTURE_LOG"
grep -q 'systemctl enable --now docker.service' "$FIXTURE_LOG"
grep -q '/repos/queen/hers/actions/runners/registration-token' "$FIXTURE_LOG"
grep '^config ' "$FIXTURE_LOG" | grep -q -- '--url https://github.com/queen/hers'
! grep '^config ' "$FIXTURE_LOG" | grep -q -- '--runnergroup'
! grep -q 'FAKE_PAT' "$FIXTURE_LOG"

: >"$FIXTURE_LOG"
run_repo
! grep -qE 'docker.io|^tune$|registration-token' "$FIXTURE_LOG"
must_fail env REPO=queen/other GH_TOKEN=FAKE_PAT GITHUB_REPO=queen/other RUNNER_NAME=zimniok bash ./provision.sh
grep -q 'GitHub scope differs' out
must_fail env REPO=queen/other GH_TOKEN=FAKE_PAT GITHUB_REPO=queen/other RUNNER_NAME=zimniok bash ./provision.sh --cleanup
grep -q 'GitHub scope differs' out
! grep -q 'queen/other/actions' "$FIXTURE_LOG"

must_fail run_repo --add-repo
must_fail run_repo --add-repo queen/..
must_fail run_repo --add-repo QUEEN/HERS
must_fail env PRIVATE_REPO=false GH_TOKEN=FAKE_PAT bash ./provision.sh --add-repo queen/other
grep -q 'Repository must be confirmed private' out
: >"$FIXTURE_LOG"
GH_TOKEN=FAKE_PAT GITHUB_REPO=queen/hers bash ./provision.sh --add-repo Queen/Other
jq -e '.github_repo == "queen/other" and .name == "zimniok"' host/state/repos/queen/other/potato-runner.json >/dev/null
grep '^config ' "$FIXTURE_LOG" | grep -q -- '--url https://github.com/queen/other .*--name zimniok'
run_repo --add-repo queen/other
[[ "$(grep -c /registration-token "$FIXTURE_LOG")" == 1 ]]
if grep -Eq '^apt-get|^tune$|^usermod|docker.service' "$FIXTURE_LOG"; then exit 1; fi
bash ./provision.sh --restart queen/other
grep -qx 'systemctl restart actions.runner.fixture.other.service' "$FIXTURE_LOG"
must_fail run_repo --cleanup
grep -q 'Remove additional runners' out
run_repo --cleanup queen/other
grep -q -- '-X DELETE .*repos/queen/other/actions/runners/123' "$FIXTURE_LOG"
[[ ! -e host/runner-repos/queen/other && -s host/runner/.runner ]]
must_fail bash ./provision.sh --status queen/other
: >"$FIXTURE_LOG"
run_repo --cleanup
grep -q -- '-X DELETE .*repos/queen/hers/actions/runners/123' "$FIXTURE_LOG"
[[ ! -e host/state/potato-runner.json && -x shim/docker ]]

: >"$FIXTURE_LOG"
GH_TOKEN=FAKE_PAT ORG=dragonshorn RUNNER_NAME=zimniok RUNNER_GROUP=Fast bash ./provision.sh
grep -q '/orgs/dragonshorn/actions/runners/registration-token' "$FIXTURE_LOG"
grep '^config ' "$FIXTURE_LOG" | grep -q -- '--runnergroup Fast'
! grep -q 'docker.io' "$FIXTURE_LOG"
grep -qx tune "$FIXTURE_LOG"
jq 'del(.github_repo)' host/state/potato-runner.json >old.json
mv old.json host/state/potato-runner.json
GH_TOKEN=FAKE_PAT ORG=dragonshorn RUNNER_NAME=zimniok bash ./provision.sh --cleanup
grep -q -- '-X DELETE .*orgs/dragonshorn/actions/runners/123' "$FIXTURE_LOG"

: >"$FIXTURE_LOG"
must_fail env BROKEN_DOCKER=1 GH_TOKEN=FAKE_PAT GITHUB_REPO=queen/hers RUNNER_NAME=zimniok bash ./provision.sh
grep -q 'Docker exists but is not active' out
! grep -qE 'docker.io|enable --now docker' "$FIXTURE_LOG"

rm shim/docker
: >"$FIXTURE_LOG"
must_fail env INSTALL_DOCKER=0 GH_TOKEN=FAKE_PAT GITHUB_REPO=queen/hers RUNNER_NAME=zimniok bash ./provision.sh
grep -q 'Docker is missing and INSTALL_DOCKER=0' out
! grep -q 'docker.io' "$FIXTURE_LOG"
echo "OK: repository registration, resume, cleanup; legacy org, PAT and Docker safeguards."
