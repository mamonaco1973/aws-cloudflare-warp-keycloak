#!/bin/bash
# ==============================================================================
# check_env.sh - confirm tools, Docker, the AWS login, and the Cloudflare
#                token, zone and Zero Trust organization
#
# The lab needs:
#
#   AWS credentials        the usual profile or environment, us-east-1
#   CLOUDFLARE_API_TOKEN   exported in the shell (the provider reads it
#                          from there), with
#                            Zone     DNS                            Edit
#                            Account  Cloudflare Tunnel              Edit
#                            Account  Access: Apps and Policies      Edit
#                            Account  Access: Organizations,
#                                     Identity Providers, and Groups Edit
#                            Account  Zero Trust                     Edit
#                          (Gateway proxy, device profile, devices)
#   CF_ZONE                an active Cloudflare zone that public DNS is
#                          delegated to (otherwise ACM's validator, which
#                          uses public DNS, never sees the record)
#   Zero Trust             set up once in the dashboard (a team name and
#                          a plan; Free is enough)
#
# Read-only. Edit permissions can only be proven by writing, so a token
# that can read but not edit shows up at apply time.
# ==============================================================================

set -euo pipefail

source "$(dirname "$0")/lab.env"

echo "NOTE: Validating that required commands are found in your PATH."
# docker runs the WARP client container (warp_client.sh).
commands=("aws" "terraform" "jq" "curl" "dig" "docker")

all_found=true
for cmd in "${commands[@]}"; do
  if ! command -v "$cmd" &> /dev/null; then
    echo "ERROR: $cmd is not found in the current PATH."
    all_found=false
  else
    echo "NOTE: $cmd is found in the current PATH."
  fi
done

if [ "$all_found" = true ]; then
  echo "NOTE: All required commands are available."
else
  echo "ERROR: One or more commands are missing."
  exit 1
fi

# ------------------------------------------------------------------------------
# AWS
# ------------------------------------------------------------------------------

echo "NOTE: Checking AWS cli connection."

if ! aws sts get-caller-identity --query "Account" --output text > /dev/null; then
  echo "ERROR: Failed to connect to AWS. Check your credentials."
  exit 1
fi
echo "NOTE: Successfully logged into AWS."

# ------------------------------------------------------------------------------
# The Cloudflare token
# ------------------------------------------------------------------------------

echo "NOTE: Checking the Cloudflare API token."

if [[ -z "${CLOUDFLARE_API_TOKEN:-}" ]]; then
  echo "ERROR: CLOUDFLARE_API_TOKEN is not set. Create an API token with"
  echo "       Zone > DNS > Edit for ${CF_ZONE} and export it:"
  echo "         export CLOUDFLARE_API_TOKEN=..."
  exit 1
fi

# ------------------------------------------------------------------------------
# The zone, as the token sees it
# ------------------------------------------------------------------------------
# Listing zones by name works for user and account tokens alike, and an
# empty answer means the token was not given this zone.
# ------------------------------------------------------------------------------

zones=$(curl -sS --max-time 20 --retry 3 --retry-all-errors \
  -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
  "https://api.cloudflare.com/client/v4/zones?name=${CF_ZONE}")

if [[ "$(jq -r '.success' <<<"${zones}")" != "true" ]]; then
  echo "ERROR: Cloudflare rejected the token:"
  jq -r '.errors[] | "       \(.code) \(.message)"' <<<"${zones}"
  exit 1
fi

zone_status=$(jq -r '.result[0].status // empty' <<<"${zones}")
if [[ -z "${zone_status}" ]]; then
  echo "ERROR: The token cannot see a zone named ${CF_ZONE}."
  echo "       Check CF_ZONE in lab.env and the token's zone resources."
  exit 1
fi
if [[ "${zone_status}" != "active" ]]; then
  echo "ERROR: Cloudflare zone ${CF_ZONE} is ${zone_status}, not active."
  echo "       Point the registrar's name servers at Cloudflare first."
  exit 1
fi
echo "NOTE: The token can see Cloudflare zone ${CF_ZONE} (active)."

# ------------------------------------------------------------------------------
# Zero Trust: the organization, tunnels, Access apps, identity providers
# ------------------------------------------------------------------------------
# Each list call needs the matching account permission. The organization
# exists only once Zero Trust has been set up in the dashboard; its
# auth_domain is <team>.cloudflareaccess.com.
# ------------------------------------------------------------------------------

account_id=$(jq -r '.result[0].account.id' <<<"${zones}")

cf_get() {
  curl -sS --max-time 20 --retry 3 --retry-all-errors -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
    "https://api.cloudflare.com/client/v4/accounts/${account_id}/$1"
}

team=$(cf_get "access/organizations" | jq -r '.result.auth_domain // empty')
if [[ -z "${team}" ]]; then
  echo "ERROR: No Zero Trust organization found for this account, or the"
  echo "       token lacks Access: Organizations, Identity Providers, and"
  echo "       Groups. Set up Zero Trust in the dashboard (team name, Free"
  echo "       plan) and check the token."
  exit 1
fi
echo "NOTE: Zero Trust team domain is ${team}."

perm_ok=true
for check in "cfd_tunnel?is_deleted=false|Cloudflare Tunnel" \
             "access/apps|Access: Apps and Policies" \
             "access/identity_providers|Access: Organizations, Identity Providers, and Groups" \
             "devices/settings|Zero Trust" \
             "devices/policies|Zero Trust"; do
  path=${check%%|*}
  perm=${check#*|}
  if [[ "$(cf_get "${path}" | jq -r '.success')" != "true" ]]; then
    echo "ERROR: The token cannot read ${path%%\?*}: add Account > ${perm} > Edit."
    perm_ok=false
  fi
done
if [[ "${perm_ok}" != true ]]; then
  exit 1
fi
echo "NOTE: The token can read tunnels, Access, Gateway and device settings."

# ------------------------------------------------------------------------------
# Account-wide pieces the lab creates
# ------------------------------------------------------------------------------
# An account has at most one device enrollment app (an Access app of type
# warp) and one one-time PIN login. The lab creates both and deletes both
# on destroy, which only restores the account if neither existed before.
# So it refuses to build over ones that are not its own. Cloudflare names
# the enrollment app itself, so the lab's is the one with cf-wkc policies.
# ------------------------------------------------------------------------------

foreign=$(
  cf_get "access/apps" | jq -r '.result[]?
    | select(.type == "warp")
    | select([.policies[]?.name | select(startswith("cf-wkc"))] | length == 0)
    | "device enrollment app \"\(.name)\""'
  cf_get "access/identity_providers" | jq -r '.result[]?
    | select(.type == "onetimepin" and (.name | contains("cf-wkc") | not))
    | "one-time PIN login \"\(.name)\""'
)
if [[ -n "${foreign}" ]]; then
  echo "ERROR: The account already has:"
  sed 's/^/         /' <<<"${foreign}"
  echo "       This lab creates its own and deletes it on destroy; it will"
  echo "       not take over or delete one it did not make."
  exit 1
fi
echo "NOTE: No device enrollment app or one-time PIN login is in the way."

if ! docker info >/dev/null 2>&1; then
  echo "ERROR: Docker is installed but not usable by this user."
  exit 1
fi
echo "NOTE: Docker is usable for the WARP client container."

# ------------------------------------------------------------------------------
# Public delegation
# ------------------------------------------------------------------------------
# The records only count if public DNS asks Cloudflare: ACM's validator
# and browsers never see a zone the domain is not delegated to.
# ------------------------------------------------------------------------------

cf_ns=$(jq -r '.result[0].name_servers[]' <<<"${zones}" | sort)
public_ns=$(dig +short NS "${CF_ZONE}" | sed 's/\.$//' | sort)
if [[ "${cf_ns}" != "${public_ns}" ]]; then
  echo "ERROR: Public DNS for ${CF_ZONE} is not delegated to Cloudflare."
  echo "       Cloudflare: $(echo ${cf_ns})"
  echo "       Public:     $(echo ${public_ns:-none})"
  exit 1
fi
echo "NOTE: ${CF_ZONE} is served by $(echo ${cf_ns})."
