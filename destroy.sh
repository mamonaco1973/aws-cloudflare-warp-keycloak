#!/bin/bash
# ==============================================================================
# destroy.sh - tear down the WARP + private Keycloak lab
#
# Reverse order:
#
#   WARP devices  the client container (its registration, container and
#                 image), then any device still registered through the
#                 lab's service token or the lab user's one-time PIN
#   02-servers    Keycloak, Apache, the connector, the internal ALB and
#                 its certificate, the tunnel and its private route, the
#                 Access logins, policies and apps, the device enrollment
#                 app, the device profile, the service token, the DNS
#                 records, the secrets
#   01-directory  the domain controller, the AD secrets, NAT and the VPC
#   Gateway proxy the account's device settings, put back exactly as
#                 they were before apply, if apply had to change them
#                 (warp_settings.sh)
#
# Secrets are made with no recovery window, so they go at once and their
# fixed names are free for the next build.
#
# Then it looks for anything left, by name and tag rather than from
# state, in AWS, at Cloudflare (WARP devices included) and in Docker. The
# Cloudflare zone, its other records and the Zero Trust organization are
# never touched.
# Safe to rerun.
# ==============================================================================

set -euo pipefail

cd "$(dirname "$0")"

export AWS_DEFAULT_REGION="us-east-1"
# AWS_REGION, if set in the caller's shell, overrides AWS_DEFAULT_REGION.
export AWS_REGION="us-east-1"

source ./lab.env

./check_env.sh > /dev/null

cf_account=$(curl -sS --max-time 20 \
  -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
  "https://api.cloudflare.com/client/v4/zones?name=${CF_ZONE}" \
  | jq -r '.result[0].account.id')

cf_api() {
  local method=$1 path=$2
  curl -sS --max-time 30 -X "${method}" \
    -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
    "https://api.cloudflare.com/client/v4/accounts/${cf_account}/${path}"
}

# The lab user's email, if a laptop was allowed to enroll. Read from the
# git-ignored tfvars file; never printed.
lab_email=$(sed -n 's/^warp_user_email *= *"\(.*\)"/\1/p' \
  02-servers/warp_user.auto.tfvars 2>/dev/null || true)

# lab_devices: the IDs of WARP devices this lab registered, the client
# container (by its name) and the lab user's laptop (by email). The older
# /devices API finds them but cannot delete them; the same ID deletes the
# device's registration and its physical-device record.
lab_devices() {
  cf_api GET "devices?per_page=100" | jq -r --arg e "${lab_email}" '
    .result[]?
    | select(.name == "cf-wkc-client"
             or ($e != "" and (.user.email // "") == $e))
    | .id'
}

# ==============================================================================
# PHASE 1: WARP DEVICES
# ==============================================================================
#
# Before Terraform: a device registered with the lab's service token
# outlives the token, so it is removed first, while it can still be found.
# ==============================================================================

echo "NOTE: Removing the WARP client and the lab's device registrations."
./warp_client.sh down
for id in $(lab_devices); do
  cf_api DELETE "devices/registrations/${id}" >/dev/null || true
  cf_api DELETE "devices/physical-devices/${id}" >/dev/null || true
done

# ==============================================================================
# PHASE 2: 02-servers
# ==============================================================================
#
# Cloudflare keeps the connector's connections open for a minute or two
# after the instance is gone and refuses to delete the tunnel until they
# close (error 1022). Everything else is gone by then, so waiting and
# running destroy again finishes the job.
# ==============================================================================

terraform -chdir=02-servers init -input=false > /dev/null
if [[ -n "$(terraform -chdir=02-servers state list 2>/dev/null)" ]]; then
  echo "NOTE: Destroying Keycloak, the sites, the tunnel and Access."
  for attempt in 1 2 3 4; do
    if terraform -chdir=02-servers destroy -auto-approve -input=false; then
      break
    fi
    if [[ "${attempt}" -eq 4 ]]; then
      echo "ERROR: terraform destroy failed four times; rerun destroy.sh."
      exit 1
    fi
    echo "NOTE: Retrying in 60s (the tunnel may still show connections)."
    sleep 60
  done
else
  echo "NOTE: 02-servers has nothing deployed."
fi

# ==============================================================================
# PHASE 3: 01-directory
# ==============================================================================

terraform -chdir=01-directory init -input=false > /dev/null
if [[ -n "$(terraform -chdir=01-directory state list 2>/dev/null)" ]]; then
  echo "NOTE: Destroying the domain controller and the network."
  terraform -chdir=01-directory destroy -auto-approve -input=false
else
  echo "NOTE: 01-directory has nothing deployed."
fi

# ==============================================================================
# PHASE 4: THE ACCOUNT'S DEVICE SETTINGS (GATEWAY PROXY)
# ==============================================================================

./warp_settings.sh restore

# ==============================================================================
# VERIFY: NOTHING LEFT BEHIND
# ==============================================================================

echo "NOTE: Checking for anything the lab left behind."

lab=aws-cloudflare-warp-keycloak

zones=$(curl -sS --max-time 20 \
  -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
  "https://api.cloudflare.com/client/v4/zones?name=${CF_ZONE}")
account_id=$(jq -r '.result[0].account.id' <<<"${zones}")
cf_zone_id=$(jq -r '.result[0].id' <<<"${zones}")

cf_get() {
  curl -sS --max-time 20 -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
    "https://api.cloudflare.com/client/v4/$1"
}

# ec2_exists ARN: true if EC2 still has the resource. Types the lab does
# not make are assumed to exist, so they are reported.
ec2_exists() {
  local id=${1##*/} kind
  kind=${1#*:ec2:*:*:}
  kind=${kind%%/*}
  case "${kind}" in
    subnet)           aws ec2 describe-subnets --subnet-ids "${id}" ;;
    vpc)              aws ec2 describe-vpcs --vpc-ids "${id}" ;;
    security-group)   aws ec2 describe-security-groups --group-ids "${id}" ;;
    route-table)      aws ec2 describe-route-tables --route-table-ids "${id}" ;;
    internet-gateway) aws ec2 describe-internet-gateways \
                        --internet-gateway-ids "${id}" ;;
    elastic-ip)       aws ec2 describe-addresses --allocation-ids "${id}" ;;
    volume)           aws ec2 describe-volumes --volume-ids "${id}" ;;
    dhcp-options)     aws ec2 describe-dhcp-options --dhcp-options-ids "${id}" ;;
    network-interface) aws ec2 describe-network-interfaces \
                        --network-interface-ids "${id}" ;;
    *)                true ;;
  esac >/dev/null 2>&1
}

leftovers() {
  # AWS: anything tagged with the lab (default_tags in both stages). The
  # tag index lags deletes by minutes, so EC2 hits are confirmed with EC2
  # itself: terminated instances, deleted NAT gateways and anything EC2
  # no longer has tags for do not count.
  aws resourcegroupstaggingapi get-resources \
    --tag-filters "Key=lab,Values=${lab}" \
    --query "ResourceTagMappingList[].ResourceARN" --output text \
    | tr '\t' '\n' | sed '/^$/d' | while read -r arn; do
      id=${arn##*/}
      case "${arn}" in
        *":instance/"*)
          state=$(aws ec2 describe-instances --instance-ids "${id}" \
            --query "Reservations[0].Instances[0].State.Name" \
            --output text 2>/dev/null || echo gone)
          [[ "${state}" =~ ^(terminated|gone|None)$ ]] && continue ;;
        *":natgateway/"*)
          state=$(aws ec2 describe-nat-gateways --nat-gateway-ids "${id}" \
            --query "NatGateways[0].State" --output text \
            2>/dev/null || echo gone)
          [[ "${state}" =~ ^(deleted|gone|None)$ ]] && continue ;;
        *":ec2:"*)
          # Ask EC2 for the resource itself: deleted subnets, volumes and
          # others keep their tags for a while after they are gone.
          ec2_exists "${arn}" || continue ;;
        *":secret:"*)
          aws secretsmanager describe-secret --secret-id "${arn}" \
            >/dev/null 2>&1 || continue ;;
      esac
      echo "AWS ${arn}"
    done

  # By name, for what the tag search may not list.
  aws secretsmanager list-secrets \
    --filters Key=name,Values=cf-wkc- \
    --query "SecretList[].Name" --output text | tr '\t' '\n' \
    | sed '/^$/d; s/^/AWS secret /'
  aws ssm get-parameter --name /cf-wkc/tunnel-token >/dev/null 2>&1 \
    && echo "AWS SSM parameter /cf-wkc/tunnel-token"
  aws iam list-roles --query "Roles[?starts_with(RoleName, 'cf-wkc-')].RoleName" \
    --output text | tr '\t' '\n' | sed '/^$/d; s/^/AWS IAM role /'

  # Cloudflare
  cf_get "accounts/${account_id}/cfd_tunnel?is_deleted=false&name=cf-wkc" \
    | jq -r '.result[]? | "Cloudflare tunnel \(.name) \(.id)"'
  cf_get "accounts/${account_id}/access/apps" \
    | jq -r '.result[]? | select(.name | startswith("cf-wkc ")) | "Access app \(.name)"'
  cf_get "accounts/${account_id}/access/policies" \
    | jq -r '.result[]? | select(.name | startswith("cf-wkc:")) | "Access policy \(.name)"'
  cf_get "accounts/${account_id}/access/identity_providers" \
    | jq -r '.result[]? | select(.name | contains("cf-wkc lab")) | "Access login \(.name)"'
  cf_get "accounts/${account_id}/teamnet/routes?is_deleted=false" \
    | jq -r '.result[]? | select((.comment // "") | contains("aws-cloudflare-warp-keycloak"))
             | "Tunnel route \(.network)"'
  cf_get "accounts/${account_id}/devices/policies" \
    | jq -r '.result[]? | select((.name // "") | startswith("cf-wkc"))
             | "Device profile \(.name)"'
  cf_get "accounts/${account_id}/access/service_tokens" \
    | jq -r '.result[]? | select(.name | startswith("cf-wkc")) | "Service token \(.name)"'
  [[ -n "$(lab_devices)" ]] && echo "WARP device registration(s) of the lab"
  [[ -f .state/device-settings.json ]] \
    && echo "Device settings not restored (.state/device-settings.json)"
  # None existed before the lab, so any device enrollment app is left over.
  cf_get "accounts/${account_id}/access/apps" \
    | jq -r '.result[]? | select(.type == "warp") | "Device enrollment app \(.name)"' 

  # Docker
  docker ps -a --filter label=lab=aws-cloudflare-warp-keycloak -q \
    | sed 's/^/Docker container /'
  docker images --filter label=lab=aws-cloudflare-warp-keycloak -q \
    | sed 's/^/Docker image /'

  cf_get "zones/${cf_zone_id}/dns_records?per_page=500" \
    | jq -r --arg kc "${KEYCLOAK_HOST}" '.result[]?
             | select(.name | test("(^|\\.)(aws-saml|aws-oidc|" + $kc + ")\\."))
             | "DNS record \(.type) \(.name)"'
  return 0
}

left=""
for _ in $(seq 1 8); do
  left=$(leftovers | sed '/^$/d')
  [[ -z "${left}" ]] && break
  sleep 15
done

if [[ -n "${left}" ]]; then
  echo "ERROR: Still present:"
  sed 's/^/       /' <<<"${left}"
  exit 1
fi

echo "NOTE: Nothing left in AWS, Cloudflare or Docker."
echo "NOTE: Teardown complete."
