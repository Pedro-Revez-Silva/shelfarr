#!/bin/sh
set -eu

image="${1:-shelfarr-libation-companion:smoke}"
script_dir="$(CDPATH='' cd -- "$(dirname "$0")" && pwd)"
service_dir="$(dirname "${script_dir}")"
suffix="$$"
container="shelfarr-libation-rootsquash-${suffix}"
config_volume="shelfarr-libation-rootsquash-config-${suffix}"
control_volume="shelfarr-libation-rootsquash-control-${suffix}"
books_volume="shelfarr-libation-rootsquash-books-${suffix}"

if ! docker image inspect "${image}" >/dev/null 2>&1; then
  docker build --quiet -t "${image}" "${service_dir}" >/dev/null
fi

cleanup() {
  status="$?"
  if [ "${status}" -ne 0 ] && docker inspect "${container}" >/dev/null 2>&1; then
    docker logs "${container}" >&2 || true
  fi
  docker rm -f "${container}" >/dev/null 2>&1 || true
  docker volume rm "${config_volume}" "${control_volume}" "${books_volume}" >/dev/null 2>&1 || true
}
trap cleanup EXIT INT TERM

stop_container() {
  docker rm -f "${container}" >/dev/null 2>&1 || true
}

volume_shell() {
  docker run --rm --entrypoint /bin/sh \
    -v "${config_volume}:/config:nocopy" \
    -v "${control_volume}:/control:nocopy" \
    -v "${books_volume}:/data:nocopy" \
    "${image}" -c "$1"
}

permission_volumes() {
  docker run --rm --entrypoint /bin/sh \
    -v "${config_volume}:/config:nocopy" \
    -v "${control_volume}:/control:nocopy" \
    -v "${books_volume}:/data:nocopy" \
    "${image}" -c \
    'chown 568:568 /config /control /data && chmod 0700 /config /control && chmod 0750 /data'
}

run_squashed_detached() {
  chown_policy="$1"
  stop_container
  docker run -d \
    --name "${container}" \
    --cap-drop=DAC_OVERRIDE \
    --cap-drop=DAC_READ_SEARCH \
    --cap-drop=CHOWN \
    --cap-drop=FOWNER \
    -e PUID=568 \
    -e PGID=568 \
    -e CHOWN_ON_START="${chown_policy}" \
    -p 127.0.0.1::8080 \
    -v "${config_volume}:/config:nocopy" \
    -v "${control_volume}:/control:nocopy" \
    -v "${books_volume}:/data:nocopy" \
    "${image}" >/dev/null
}

run_squashed_expect_fail() {
  chown_policy="$1"
  expected_pattern="$2"
  error_message="$3"
  stop_container
  docker run -d \
    --name "${container}" \
    --cap-drop=DAC_OVERRIDE \
    --cap-drop=DAC_READ_SEARCH \
    --cap-drop=CHOWN \
    --cap-drop=FOWNER \
    -e PUID=568 \
    -e PGID=568 \
    -e CHOWN_ON_START="${chown_policy}" \
    -v "${config_volume}:/config:nocopy" \
    -v "${control_volume}:/control:nocopy" \
    -v "${books_volume}:/data:nocopy" \
    "${image}" >/dev/null
  attempt=0
  while [ "$(docker inspect -f '{{.State.Running}}' "${container}")" = "true" ]; do
    attempt=$((attempt + 1))
    if [ "${attempt}" -ge 15 ]; then
      docker logs "${container}" >&2 || true
      stop_container
      echo "${error_message}" >&2
      exit 1
    fi
    sleep 1
  done
  exit_code="$(docker inspect -f '{{.State.ExitCode}}' "${container}")"
  output="$(docker logs "${container}" 2>&1)"
  stop_container
  if [ "${exit_code}" -eq 0 ]; then
    echo "${error_message}" >&2
    exit 1
  fi
  if ! printf '%s\n' "${output}" | grep -Fq "${expected_pattern}"; then
    echo "${error_message} (expected '${expected_pattern}', got: ${output})" >&2
    exit 1
  fi
}

wait_for_health() {
  if [ "$(docker inspect -f '{{.State.Running}}' "${container}")" != "true" ]; then
    docker logs "${container}" >&2
    exit 1
  fi
  port="$(docker port "${container}" 8080/tcp | sed 's/.*://')"
  attempt=0
  until curl --fail --silent "http://127.0.0.1:${port}/health" >/dev/null; do
    attempt=$((attempt + 1))
    if [ "${attempt}" -ge 30 ] || [ "$(docker inspect -f '{{.State.Running}}' "${container}")" != "true" ]; then
      docker logs "${container}" >&2
      exit 1
    fi
    sleep 1
  done
}

assert_health_ok() {
  health_json="$(curl --fail --silent "http://127.0.0.1:${port}/health")"
  printf '%s' "${health_json}" | grep -q '"status":"ok"'
}

assert_owner_marker() {
  path="$1"
  marker="${path%/}/.shelfarr-companion-owner"
  owner="$(docker exec -u 568:568 "${container}" stat -c '%u:%g' "${marker}")"
  test "${owner}" = "568:568"
  mode="$(docker exec -u 568:568 "${container}" stat -c '%a' "${marker}")"
  test "${mode}" = "600"
  value="$(docker exec -u 568:568 "${container}" sed -n '1p' "${marker}")"
  test "${value}" = "568:568"
}

assert_private_file() {
  path="$1"
  owner="$(docker exec -u 568:568 "${container}" stat -c '%u:%g' "${path}")"
  test "${owner}" = "568:568"
  mode="$(docker exec -u 568:568 "${container}" stat -c '%a' "${path}")"
  test "${mode}" = "600"
}

marker_inode() {
  path="$1"
  docker exec -u 568:568 "${container}" stat -c '%i' "${path%/}/.shelfarr-companion-owner"
}

assert_version_with_token() {
  bearer_token="$1"
  version_response="$(curl --fail --silent -H "Authorization: Bearer ${bearer_token}" "http://127.0.0.1:${port}/version")"
  printf '%s' "${version_response}" | grep -q '"companionVersion"'
}

docker volume create "${config_volume}" >/dev/null
docker volume create "${control_volume}" >/dev/null
docker volume create "${books_volume}" >/dev/null
permission_volumes

run_squashed_detached never
wait_for_health
assert_health_ok
token="$(docker exec -u 568:568 "${container}" sed -n '1p' /control/token)"
assert_version_with_token "${token}"
assert_owner_marker /config
assert_owner_marker /control
assert_owner_marker /data
assert_private_file /config/AccountsSettings.json
assert_private_file /config/Settings.json
assert_private_file /config/LibationContext.db
assert_private_file /control/token
config_inode="$(marker_inode /config)"
control_inode="$(marker_inode /control)"
books_inode="$(marker_inode /data)"

run_squashed_detached never
wait_for_health
assert_health_ok
test "$(marker_inode /config)" = "${config_inode}"
test "$(marker_inode /control)" = "${control_inode}"
test "$(marker_inode /data)" = "${books_inode}"
saved_token="$(docker exec -u 568:568 "${container}" sed -n '1p' /control/token)"
test "${saved_token}" = "${token}"
assert_version_with_token "${token}"

stop_container
volume_shell 'rm -f /config/.shelfarr-companion-owner /control/.shelfarr-companion-owner /data/.shelfarr-companion-owner'
run_squashed_detached auto
wait_for_health
assert_health_ok
assert_owner_marker /config
assert_owner_marker /control
assert_owner_marker /data
if docker logs "${container}" 2>&1 | grep -Fq 'Warning: unable to adjust ownership or mode'; then
  echo "The root-squashed auto startup unexpectedly logged an ownership adjustment warning." >&2
  exit 1
fi
auto_config_inode="$(marker_inode /config)"
auto_control_inode="$(marker_inode /control)"
auto_books_inode="$(marker_inode /data)"

run_squashed_detached auto
wait_for_health
assert_health_ok
test "$(marker_inode /config)" = "${auto_config_inode}"
test "$(marker_inode /control)" = "${auto_control_inode}"
test "$(marker_inode /data)" = "${auto_books_inode}"
test "$(docker exec -u 568:568 "${container}" sed -n '1p' /control/token)" = "${token}"
assert_version_with_token "${token}"

stop_container
volume_shell 'rm -f /data/.shelfarr-companion-owner && printf preserved > /data/sentinel && chown 568:568 /data/sentinel && chmod 0644 /data/sentinel && ln -s /data/sentinel /data/.shelfarr-companion-owner'
run_squashed_expect_fail never "must not be a symbolic link: /data/.shelfarr-companion-owner" "The image unexpectedly accepted a symlinked books ownership marker."
volume_shell 'grep -qx preserved /data/sentinel && stat -c "%a" /data/sentinel | grep -qx 644 && rm -f /data/.shelfarr-companion-owner /data/sentinel && printf "568:568\n" > /data/.shelfarr-companion-owner && chown 568:568 /data/.shelfarr-companion-owner && chmod 0600 /data/.shelfarr-companion-owner'

volume_shell 'rm -f /config/Settings.json && printf preserved > /data/sentinel && chown 568:568 /data/sentinel && chmod 0644 /data/sentinel && ln -s /data/sentinel /config/Settings.json'
run_squashed_expect_fail never "must not be a symbolic link: /config/Settings.json" "The image unexpectedly accepted a symlinked Libation settings file."
volume_shell 'rm -f /config/Settings.json /data/sentinel && printf "{}" > /config/Settings.json && chown 568:568 /config/Settings.json && chmod 0600 /config/Settings.json'

volume_shell 'rm -f /control/token && ln -s /control/missing-token /control/token'
run_squashed_expect_fail never "must not be a symbolic link: /control/token" "The image unexpectedly accepted a dangling symlink companion token."
printf '%s\n' "${saved_token}" | docker run --rm -i --entrypoint /bin/sh -v "${control_volume}:/control:nocopy" "${image}" -c 'rm -f /control/token && cat > /control/token && chown 568:568 /control/token && chmod 0600 /control/token'

volume_shell 'rm -rf /config/shelfarr-companion.aside && mv /config/shelfarr-companion /config/shelfarr-companion.aside && ln -s /data /config/shelfarr-companion'
run_squashed_expect_fail never "must not be a symbolic link: /config/shelfarr-companion" "The image unexpectedly accepted a symlinked companion state directory."
volume_shell 'rm -f /config/shelfarr-companion && mv /config/shelfarr-companion.aside /config/shelfarr-companion'

volume_shell 'rm -f /data/.shelfarr-companion-owner && mkdir /data/.shelfarr-companion-owner && chown 568:568 /data/.shelfarr-companion-owner && chmod 0700 /data/.shelfarr-companion-owner'
run_squashed_expect_fail never "must be a regular file: /data/.shelfarr-companion-owner" "The image unexpectedly accepted a directory books ownership marker."
volume_shell 'rm -rf /data/.shelfarr-companion-owner && printf "568:568\n" > /data/.shelfarr-companion-owner && chown 568:568 /data/.shelfarr-companion-owner && chmod 0600 /data/.shelfarr-companion-owner'

volume_shell 'rm -rf /config/in-progress.aside && mv /config/in-progress /config/in-progress.aside && printf partial > /config/in-progress && chown 568:568 /config/in-progress && chmod 0600 /config/in-progress'
run_squashed_expect_fail never "must be a directory: /config/in-progress" "The image unexpectedly accepted a regular file in place of the in-progress directory."
volume_shell 'rm -f /config/in-progress && mv /config/in-progress.aside /config/in-progress'

volume_shell 'chmod 0644 /control/token'
run_squashed_expect_fail never "must not grant group or world permissions: /control/token" "The image unexpectedly accepted a group/world-readable companion token under root-squashed storage."
volume_shell 'chmod 0600 /control/token'

volume_shell 'chmod 0644 /config/Settings.json'
run_squashed_expect_fail never "must not grant group or world permissions: /config/Settings.json" "The image unexpectedly accepted a group/world-readable Libation settings file under root-squashed storage."
volume_shell 'chmod 0600 /config/Settings.json'

volume_shell 'chmod 0644 /data/.shelfarr-companion-owner'
run_squashed_expect_fail never "must not grant group or world permissions: /data/.shelfarr-companion-owner" "The image unexpectedly accepted a group/world-readable books ownership marker under root-squashed storage."
volume_shell 'chmod 0600 /data/.shelfarr-companion-owner'

volume_shell 'chmod 0755 /config/shelfarr-companion'
run_squashed_expect_fail never "must not grant group or world permissions: /config/shelfarr-companion" "The image unexpectedly accepted a group/world-accessible companion state directory under root-squashed storage."
volume_shell 'chmod 0700 /config/shelfarr-companion'

volume_shell 'rm -f /data/.shelfarr-companion-owner && printf audio > /data/unreadable.m4b && chown 999:999 /data/unreadable.m4b && chmod 0600 /data/unreadable.m4b'
run_squashed_expect_fail never "cannot read and write" "The image unexpectedly accepted an unreadable nested books file under root-squashed storage."
run_squashed_expect_fail always "Failed to adjust Libation books volume tree at /data and CHOWN_ON_START=always is set." "The image unexpectedly tolerated a failed root-squashed tree adjustment with CHOWN_ON_START=always."
volume_shell 'rm -f /data/unreadable.m4b'

echo "Root-squashed NFS entrypoint checks passed."
