#!/bin/bash
# ==============================================================================
# warp_client.sh - the lab's WARP device: a throwaway container
#
#   ./warp_client.sh up       build the image, start the container, enroll
#                             it with the lab's service token, connect
#   ./warp_client.sh down     delete its WARP registration, then the
#                             container and the image
#   ./warp_client.sh connect | disconnect | status
#   ./warp_client.sh exec CMD...   run a command inside it
#
# Why a container: it is a device OUTSIDE the VPC with its own network
# namespace. WARP rewrites routes inside it and nowhere else, so this
# machine's own connectivity is never touched, and "down" leaves nothing
# installed.
#
# The enrollment file (MDM) holds the service token's ID and secret; it is
# written into the container through stdin and never touches this disk.
# ==============================================================================

set -euo pipefail

cd "$(dirname "$0")"
source ./lab.env

name=cf-wkc-client
image=cf-wkc-client:latest
lab=aws-cloudflare-warp-keycloak

warp() { docker exec "${name}" warp-cli --accept-tos "$@"; }

running() {
  [[ "$(docker inspect -f '{{.State.Running}}' "${name}" 2>/dev/null)" == "true" ]]
}

wait_status() {
  local want=$1 s=""
  for _ in $(seq 1 30); do
    s=$(warp status 2>/dev/null | tr -d '\r' | head -n 1 || true)
    [[ "${s}" == *"${want}"* ]] && return 0
    sleep 3
  done
  echo "ERROR: WARP is not ${want}: ${s:-no answer}"
  return 1
}

case "${1:-}" in
  up)
    echo "NOTE: Building the WARP client image (cached after the first run)."
    docker build -q -t "${image}" --label "lab=${lab}" client >/dev/null

    if ! running; then
      docker rm -f "${name}" >/dev/null 2>&1 || true
      # NET_ADMIN and /dev/net/tun let WARP make its tunnel inside the
      # container's own network namespace.
      docker run -d --name "${name}" --hostname "${name}" \
        --label "lab=${lab}" \
        --cap-add NET_ADMIN --device /dev/net/tun \
        --sysctl net.ipv4.conf.all.src_valid_mark=1 \
        "${image}" >/dev/null
    fi

    # Enrollment: Zero Trust team plus the service token, as an MDM file.
    outputs=$(terraform -chdir=02-servers output -json)
    jq -r '"<dict>
  <key>organization</key><string>\(.team_name.value)</string>
  <key>auth_client_id</key><string>\(.device_token.value.client_id)</string>
  <key>auth_client_secret</key><string>\(.device_token.value.client_secret)</string>
  <key>auto_connect</key><integer>1</integer>
  <key>onboarding</key><false/>
</dict>"' <<<"${outputs}" \
      | docker exec -i "${name}" sh -c \
          'mkdir -p /var/lib/cloudflare-warp && umask 077 &&
           cat > /var/lib/cloudflare-warp/mdm.xml'

    docker exec "${name}" /usr/local/bin/start.sh >/dev/null
    warp connect >/dev/null 2>&1 || true
    wait_status Connected
    echo "NOTE: WARP client ${name} is enrolled and connected."
    ;;

  down)
    if running; then
      warp registration delete >/dev/null 2>&1 || true
    fi
    docker rm -f "${name}" >/dev/null 2>&1 || true
    docker rmi -f "${image}" >/dev/null 2>&1 || true
    echo "NOTE: WARP client removed (registration, container, image)."
    ;;

  connect)
    warp connect >/dev/null
    wait_status Connected
    ;;

  disconnect)
    warp disconnect >/dev/null
    wait_status Disconnected
    ;;

  status)
    warp status
    ;;

  exec)
    shift
    docker exec -i "${name}" "$@"
    ;;

  *)
    echo "Usage: $0 up|down|connect|disconnect|status|exec CMD..." >&2
    exit 2
    ;;
esac
