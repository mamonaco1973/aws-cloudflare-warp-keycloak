#!/bin/bash
# ==============================================================================
# apply.sh - build the WARP + private Keycloak lab, end to end
#
#   1  01-directory  VPC (private subnets, NAT), the mini-AD domain
#                    controller, the AD users and their passwords
#   2  Gateway       the account's Gateway proxy for TCP, which WARP-to-
#                    tunnel traffic needs: turned on only if it is off,
#                    after saving the settings (warp_settings.sh)
#   3  02-servers    Keycloak federated to AD, the internal ALB, Apache,
#                    the connector, ONE tunnel with the sites AND a private
#                    route to the VPC, the SAML and OIDC Access logins, and
#                    what WARP devices need (enrollment, device profile)
#   4  WARP client   a throwaway container outside the VPC, enrolled with
#                    the lab's service token (warp_client.sh)
#
# Then it waits for Keycloak and the tunnel and runs validate.sh, which
# signs in from the WARP client: SAML succeeds, OIDC still fails at
# Cloudflare's callback, and with WARP off Keycloak is out of reach.
#
# Needs AWS credentials, CLOUDFLARE_API_TOKEN and Docker (check_env.sh).
# Idempotent: a rerun changes nothing.
# ==============================================================================

set -euo pipefail

cd "$(dirname "$0")"

export AWS_DEFAULT_REGION="us-east-1"
# AWS_REGION, if set in the caller's shell, overrides AWS_DEFAULT_REGION.
export AWS_REGION="us-east-1"

source ./lab.env
source ./ssm.sh

./check_env.sh

# ==============================================================================
# PHASE 1: NETWORK AND DIRECTORY
# ==============================================================================
#
# The mini-AD module waits for the domain controller's own "ready" report,
# so when this returns, LDAPS and the demo users are there.
# ==============================================================================

echo "NOTE: Building the network and the AD domain controller."
terraform -chdir=01-directory init -input=false
terraform -chdir=01-directory apply -auto-approve -input=false

# ==============================================================================
# PHASE 2: THE ACCOUNT'S GATEWAY PROXY FOR TCP
# ==============================================================================

./warp_settings.sh enable

# ==============================================================================
# PHASE 3: KEYCLOAK, THE SITES, THE TUNNEL, ACCESS AND WARP
# ==============================================================================

echo "NOTE: Building Keycloak, the sites, the tunnel and Access."
terraform -chdir=02-servers init -input=false
terraform -chdir=02-servers apply -auto-approve -input=false

outputs=$(terraform -chdir=02-servers output -json)
out() { jq -r "$1" <<<"${outputs}"; }

# ==============================================================================
# WAIT FOR THE BACKENDS
# ==============================================================================
#
# Healthy targets mean Keycloak answers /health/ready and Apache serves
# /health. aws elbv2 wait polls for up to 10 minutes per target group.
# ==============================================================================

for tg in keycloak web; do
  echo "NOTE: Waiting for the ${tg} target to pass its health check."
  if ! aws elbv2 wait target-in-service \
      --target-group-arn "$(out ".target_groups.value.${tg}")"; then
    echo "ERROR: The ${tg} target group has no healthy target."
    exit 1
  fi
done

# ==============================================================================
# WAIT FOR KEYCLOAK'S BOOTSTRAP
# ==============================================================================
#
# Keycloak reports ready before its user data has installed the SAML
# signing key; until then it signs with a key Cloudflare does not know.
# ==============================================================================

echo "NOTE: Waiting for Keycloak to install the SAML signing key."
kc_id=$(out .instances.value.keycloak)
done_kc=no
for _ in $(seq 1 60); do
  if ssm_online "${kc_id}" && ssm_run "${kc_id}" AWS-RunShellScript \
      "grep -q 'user-data complete' /root/userdata.log" >/dev/null 2>&1; then
    done_kc=yes
    break
  fi
  sleep 10
done
if [[ "${done_kc}" != yes ]]; then
  echo "ERROR: Keycloak's bootstrap did not finish. Over SSM:"
  echo "       sudo tail -50 /root/userdata.log"
  exit 1
fi
echo "NOTE: Keycloak is configured."

# ==============================================================================
# WAIT FOR THE TUNNEL
# ==============================================================================
#
# Until cloudflared has connected, Cloudflare answers the sites with
# error 1033. Polls for up to 10 minutes.
# ==============================================================================

echo "NOTE: Waiting for the cloudflared connector to bring the tunnel up."
account_id=$(out .account_id.value)
tunnel_id=$(out .tunnel_id.value)
status=unknown
for _ in $(seq 1 60); do
  status=$(curl -sS --max-time 20 \
    -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
    "https://api.cloudflare.com/client/v4/accounts/${account_id}/cfd_tunnel/${tunnel_id}" \
    | jq -r '.result.status // "unknown"')
  [[ "${status}" == "healthy" ]] && break
  sleep 10
done
if [[ "${status}" != "healthy" ]]; then
  echo "ERROR: The tunnel is ${status}. Check the connector over SSM:"
  echo "       /var/log/cf-wkc-connector.log, docker ps"
  exit 1
fi
echo "NOTE: Tunnel is healthy."

# ==============================================================================
# PHASE 4: THE WARP CLIENT
# ==============================================================================

./warp_client.sh up

# ==============================================================================
# A LAPTOP, OPTIONALLY
# ==============================================================================
#
# With warp_user_email set (02-servers/warp_user.auto.tfvars), that person
# can enroll their own device by one-time PIN.
# ==============================================================================

if [[ -s 02-servers/warp_user.auto.tfvars ]]; then
  echo "NOTE: To enroll a laptop: install the Cloudflare One (WARP) client,"
  echo "NOTE: choose Log in to Cloudflare Zero Trust, team name"
  echo "NOTE: $(out .team_name.value), then the one-time PIN sent to the"
  echo "NOTE: lab user's email."
fi

./validate.sh
