#!/bin/bash
# ==============================================================================
# validate.sh - prove the hook: a WARP device outside the VPC reaches the
#               private Keycloak, so SAML works from anywhere, and OIDC
#               still fails
#
#   Tunnel            healthy; its public routes are the two sites and a
#                     404, and its one private route is the VPC's CIDR
#   aws-saml gate     without a session, each site redirects to Access
#   aws-oidc gate
#   Keycloak DNS      its record in the Cloudflare zone is DNS-only, and
#                     public DNS answers only 10.x addresses
#   Keycloak outside  from this machine (no WARP) it cannot be reached
#   Nothing public    the ALB is internal and no instance in the VPC has
#                     a public IP
#   SAML login        Cloudflare's SAML login points at the private SSO URL
#                     and holds the certificate Keycloak signs with
#   OIDC login        Cloudflare's OIDC login points at the private token
#                     URL
#   WARP setup        enrollment admits the lab's token; the lab's device
#                     profile includes only the VPC CIDR, Traffic only;
#                     the Gateway proxy handles TCP
#   WARP client       the client container is registered and connected
#   Keycloak via WARP from the client, Keycloak resolves to 10.x and its
#                     realm's discovery document loads
#   SAML jsmith       signed in end to end FROM THE WARP CLIENT: Keycloak
#                     accepts the AD password, the browser posts a signed
#                     assertion to Access, the site's page comes back
#   SAML identity     what Access recorded: a saml login, jsmith's email
#                     and the AD group apache-users
#   SAML rpatel       signs in to Keycloak, and Access refuses him
#   OIDC jsmith       WARP up, Keycloak signs him in, and Access's callback
#                     STILL fails: WARP carries the device's traffic, not
#                     Cloudflare's servers' call to the token URL
#   WARP off          the same client, disconnected: Keycloak times out
#
# The client is a container on this machine (warp_client.sh): a device
# outside the VPC whose only way to 10.0.0.x is WARP.
# ==============================================================================

set -euo pipefail

cd "$(dirname "$0")"

source ./lab.env

export AWS_DEFAULT_REGION="us-east-1"
export AWS_REGION="us-east-1"

if [[ -z "${CLOUDFLARE_API_TOKEN:-}" ]]; then
  echo "ERROR: CLOUDFLARE_API_TOKEN is not set; several checks read the"
  echo "       tunnel and Access from the Cloudflare API."
  exit 1
fi

# ------------------------------------------------------------------------------
# Lab values
# ------------------------------------------------------------------------------

outputs=$(terraform -chdir=02-servers output -json 2>/dev/null || echo '{}')
out() { jq -r "$1 // empty" <<<"${outputs}"; }

tunnel_id=$(out .tunnel_id.value)
if [[ -z "${tunnel_id}" ]]; then
  echo "ERROR: The lab is not deployed. Run ./apply.sh first."
  exit 1
fi

account_id=$(out .account_id.value)
team=$(out .team_domain.value)
kc_fqdn=$(out .keycloak_fqdn.value)
issuer=$(out .issuer.value)
saml_fqdn=$(out '.sites.value["aws-saml"].fqdn')
oidc_fqdn=$(out '.sites.value["aws-oidc"].fqdn')
vpc_id=$(out .vpc_id.value)
vpc_cidr=$(out .vpc_cidr.value)
profile_id=$(out .device_profile_id.value)

cf_api() {
  curl -sS --max-time 20 -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
    "https://api.cloudflare.com/client/v4/accounts/${account_id}/$1"
}

echo ""
echo "============================================================"
echo "WARP + Private Keycloak + Cloudflare Access - Validation"
echo "============================================================"
echo ""
printf "NOTE: %-13s %s\n" "aws-saml:" "https://${saml_fqdn}/  (SAML)"
printf "NOTE: %-13s %s\n" "aws-oidc:" "https://${oidc_fqdn}/  (OIDC)"
printf "NOTE: %-13s %s\n" "Keycloak:" "${issuer}"
printf "NOTE: %-13s %s\n" "Team domain:" "${team}"
printf "NOTE: %-13s %s\n" "WARP route:" "${vpc_cidr} -> tunnel ${tunnel_id:0:8}"
echo ""

failed=0
n=0

result() {
  local name=$1 detail=$2 ok=$3 status=PASS
  n=$((n + 1))
  if [[ "${ok}" != "yes" ]]; then
    status=FAIL
    failed=$((failed + 1))
  fi
  printf "%-2s %-17s %-52s %s\n" "${n}" "${name}" "${detail:0:52}" "${status}"
}

printf "%-2s %-17s %-52s %s\n" "#" "Check" "Result" "Status"
printf "%-2s %-17s %-52s %s\n" "--" "----------------" \
  "---------------------------------------------------" "------"

# ==============================================================================
# CLOUDFLARE'S SIDE
# ==============================================================================

# ------------------------------------------------------------------------------
# Tunnel: healthy, two public routes, one private route (the VPC)
# ------------------------------------------------------------------------------

ok=no
status=$(cf_api "cfd_tunnel/${tunnel_id}" | jq -r '.result.status // "unknown"')
# Hostnames sorted, the catch-all ("*") last.
hosts=$(cf_api "cfd_tunnel/${tunnel_id}/configurations" \
  | jq -r '[.result.config.ingress[]? | .hostname // "~"] | sort | join(" ")
           | sub("~"; "*")')
want=$(printf '%s\n' "${saml_fqdn}" "${oidc_fqdn}" | sort | tr '\n' ' ')
private=$(cf_api "teamnet/routes?tunnel_id=${tunnel_id}&is_deleted=false" \
  | jq -r '[.result[]?.network] | join(" ")')
if [[ "${status}" != "healthy" ]]; then
  detail="tunnel is ${status}"
elif [[ "${hosts}" != "${want}*" ]]; then
  detail="routes: ${hosts}"
elif [[ "${private}" != "${vpc_cidr}" ]]; then
  detail="private routes: ${private:-none}"
else
  detail="healthy; 2 sites + 404; private ${vpc_cidr}"
  ok=yes
fi
result "Tunnel" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# Access gate: no session -> redirect to the team domain
# ------------------------------------------------------------------------------

for site in aws-saml aws-oidc; do
  fqdn=$(out ".sites.value[\"${site}\"].fqdn")
  ok=no
  read -r code location < <(curl -s -o /dev/null --max-time 20 \
    -w '%{http_code} %{redirect_url}\n' "https://${fqdn}/" || echo "000 -")
  if [[ "${code}" == "302" && "${location}" == "https://${team}/"* ]]; then
    detail="302 to ${team}"
    ok=yes
  else
    detail="${code} ${location}"
  fi
  result "${site} gate" "${detail}" "${ok}"
done

# ==============================================================================
# KEYCLOAK IS PRIVATE
# ==============================================================================

# ------------------------------------------------------------------------------
# DNS: public name, private answers
# ------------------------------------------------------------------------------
# The record is in the Cloudflare zone and must be DNS-only: proxied, the
# answer would be Cloudflare's edge, not the ALB.
# ------------------------------------------------------------------------------

ok=no
kc_proxied=$(curl -sS --max-time 20 \
  -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
  "https://api.cloudflare.com/client/v4/zones?name=${CF_ZONE}" \
  | jq -r '.result[0].id' \
  | xargs -I{} curl -sS --max-time 20 \
      -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
      "https://api.cloudflare.com/client/v4/zones/{}/dns_records?name=${kc_fqdn}" \
  | jq -r '.result[0].proxied | if . == null then "missing" else tostring end')
answers=$(dig +short A "${kc_fqdn}" @1.1.1.1 | grep -E '^[0-9.]+$' | sort \
  | tr '\n' ' ' | sed 's/ $//' || true)
if [[ "${kc_proxied}" != "false" ]]; then
  detail="Cloudflare record proxied=${kc_proxied}"
elif [[ -z "${answers}" ]]; then
  detail="no answer from public DNS"
elif grep -qvE '^10\.' <<<"$(tr ' ' '\n' <<<"${answers}")"; then
  detail="public address in ${answers}"
else
  detail="DNS-only; ${answers} (1.1.1.1)"
  ok=yes
fi
result "Keycloak DNS" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# From the internet: no connection at all
# ------------------------------------------------------------------------------

ok=no
rc=0
curl -s -o /dev/null --connect-timeout 8 --max-time 10 \
  "https://${kc_fqdn}/realms/${issuer##*/}/.well-known/openid-configuration" \
  || rc=$?
if [[ "${rc}" -eq 0 ]]; then
  detail="REACHABLE from this machine"
else
  detail="unreachable from here (curl exit ${rc}: no route)"
  ok=yes
fi
result "Keycloak outside" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# Nothing public: internal ALB, no public IPs
# ------------------------------------------------------------------------------

ok=no
scheme=$(aws elbv2 describe-load-balancers --names cf-wkc-internal \
  --query "LoadBalancers[0].Scheme" --output text)
public_ips=$(aws ec2 describe-instances \
  --filters "Name=vpc-id,Values=${vpc_id}" \
            "Name=instance-state-name,Values=pending,running" \
  --query "Reservations[].Instances[].PublicIpAddress" --output text)
instances=$(aws ec2 describe-instances \
  --filters "Name=vpc-id,Values=${vpc_id}" \
            "Name=instance-state-name,Values=pending,running" \
  --query "length(Reservations[].Instances[])" --output text)
if [[ "${scheme}" != "internal" ]]; then
  detail="ALB is ${scheme}"
elif [[ -n "${public_ips// /}" && "${public_ips}" != "None" ]]; then
  detail="public IP(s): ${public_ips}"
else
  detail="ALB internal; ${instances} instances, 0 public IPs"
  ok=yes
fi
result "Nothing public" "${detail}" "${ok}"

# ==============================================================================
# THE TWO ACCESS LOGINS
# ==============================================================================

idp() {
  cf_api "access/identity_providers/$(out ".sites.value[\"$1\"].idp_id")" \
    | jq '.result // {}'
}

ok=no
saml=$(idp aws-saml)
cert=$(jq -r '.config.idp_public_certs[0] // empty' <<<"${saml}" | tr -d '\n ')
cert_sha=$(printf '%s' "${cert}" | sha256sum | cut -d' ' -f1)
if [[ "$(jq -r .type <<<"${saml}")" != "saml" ]]; then
  detail="type is $(jq -r .type <<<"${saml}")"
elif [[ "$(jq -r .config.sso_target_url <<<"${saml}")" != "$(out .saml_sso_url.value)" ]]; then
  detail="SSO URL is $(jq -r .config.sso_target_url <<<"${saml}")"
elif [[ "${cert_sha}" != "$(out .saml_cert_sha256.value)" ]]; then
  detail="signing certificate does not match Keycloak's"
else
  detail="saml; SSO URL on ${kc_fqdn}; cert pinned"
  ok=yes
fi
result "SAML login" "${detail}" "${ok}"

ok=no
oidc=$(idp aws-oidc)
token_url=$(jq -r '.config.token_url // empty' <<<"${oidc}")
if [[ "$(jq -r .type <<<"${oidc}")" != "oidc" ]]; then
  detail="type is $(jq -r .type <<<"${oidc}")"
elif [[ "${token_url}" != "$(out .oidc_token_url.value)" ]]; then
  detail="token URL is ${token_url}"
else
  detail="oidc; token URL on ${kc_fqdn}"
  ok=yes
fi
result "OIDC login" "${detail}" "${ok}"

# ==============================================================================
# WARP: THE ACCOUNT SIDE
# ==============================================================================

ok=no
enroll=$(cf_api "access/apps" | jq -c '[.result[]? | select(.type == "warp")]')
# Cloudflare names the enrollment app itself ("Warp Login App"); the
# lab's is the one carrying the lab's policies.
enroll_name=$(jq -r '[.[0].policies[]?.name | select(startswith("cf-wkc"))]
                     | length | tostring' <<<"${enroll}")
profile=$(cf_api "devices/policy/${profile_id}" | jq '.result // {}')
include=$(jq -r '[.include[]?.address] | join(" ")' <<<"${profile}")
mode=$(jq -r '.service_mode_v2.mode // empty' <<<"${profile}")
tcp=$(cf_api "devices/settings" | jq -r '.result.gateway_proxy_enabled // false')
if [[ "${enroll_name}" -lt 1 ]]; then
  detail="no device enrollment app with the lab's policies"
elif [[ "${include}" != "${vpc_cidr}" ]]; then
  detail="profile include: ${include:-none}"
elif [[ "${mode}" != "warp_tunnel_only" ]]; then
  detail="profile mode: ${mode:-none}"
elif [[ "${tcp}" != "true" ]]; then
  detail="Gateway TCP proxy is off"
else
  detail="enroll ok; ${vpc_cidr} only; Traffic only; TCP on"
  ok=yes
fi
result "WARP setup" "${detail}" "${ok}"

# ==============================================================================
# WARP: THE CLIENT DEVICE
# ==============================================================================

ok=no
warp_state=$(./warp_client.sh status 2>/dev/null | tr -d '\r' | head -n 1 || true)
registered=$(cf_api "devices?per_page=100" \
  | jq -r '[.result[]? | select(.name == "cf-wkc-client")] | length')
if [[ "${warp_state}" != *Connected* ]]; then
  detail="client: ${warp_state:-not running}"
elif [[ "${registered}" -lt 1 ]]; then
  detail="client connected but not registered at Cloudflare"
else
  detail="cf-wkc-client registered; WARP connected"
  ok=yes
fi
result "WARP client" "${detail}" "${ok}"

# kc_from_client: "IP|issuer" as the client sees Keycloak, or nothing.
kc_from_client() {
  ./warp_client.sh exec sh -c "
    ip=\$(getent ahostsv4 '${kc_fqdn}' | awk 'NR==1 {print \$1}')
    doc=\$(curl -s --max-time 10 '${issuer}/.well-known/openid-configuration')
    echo \"\${ip}|\${doc}\"" 2>/dev/null || true
}

ok=no
seen=$(kc_from_client)
seen_ip=${seen%%|*}
seen_issuer=$(jq -r '.issuer // empty' <<<"${seen#*|}" 2>/dev/null || true)
if [[ "${seen_ip}" == 10.* && "${seen_issuer}" == "${issuer}" ]]; then
  detail="${kc_fqdn%%.*} -> ${seen_ip}; discovery read"
  ok=yes
else
  detail="from the client: ${seen_ip:-no address} ${seen_issuer:-no document}"
fi
result "Keycloak via WARP" "${detail}" "${ok}"

# ==============================================================================
# THE SIGN-INS, FROM THE WARP CLIENT
# ==============================================================================
#
# signin.py runs inside the client container, each time with a fresh
# cookie jar; the AD user and password go in on stdin.
#
# One attempt per test, never a retry, and a pause between them: Access
# answers bursts of sign-ins from one address with a 429 challenge page
# that only a JavaScript browser can pass.
# ==============================================================================

signin() {
  local url=$1 user=$2 secret
  secret=$(aws secretsmanager get-secret-value \
    --secret-id "$(out ".user_secrets.value.${user}")" \
    --query SecretString --output text)
  jq -r '.username, .password' <<<"${secret}" \
    | ./warp_client.sh exec python3 -I -c "$(cat signin.py)" "${url}" \
      2>/dev/null | tail -n 1 || true
}

saml_ok=$(signin "https://${saml_fqdn}/" jsmith)
sleep 15
saml_no=$(signin "https://${saml_fqdn}/" rpatel)
sleep 15
oidc_run=$(signin "https://${oidc_fqdn}/" jsmith)
for v in saml_ok saml_no oidc_run; do
  jq -e . >/dev/null 2>&1 <<<"${!v}" || printf -v "${v}" '%s' '{}'
done

# ------------------------------------------------------------------------------
# SAML, jsmith: the page
# ------------------------------------------------------------------------------

ok=no
res=$(jq -r '.result // "none"' <<<"${saml_ok}")
sigs=$(jq -r '.assertion.signatures // 0' <<<"${saml_ok}")
if [[ "${res}" == "page" && "${sigs}" -ge 1 ]]; then
  detail="Keycloak -> signed assertion (${sigs} sig) -> page"
  ok=yes
else
  detail="${res}: $(jq -r '.detail // .callback.text // ""' <<<"${saml_ok}")"
fi
result "SAML jsmith" "${detail}" "${ok}"

ok=no
id_type=$(jq -r '.identity.idp.type // empty' <<<"${saml_ok}")
id_email=$(jq -r '.identity.email // empty' <<<"${saml_ok}")
id_groups=$(jq -r '[.identity.groups // [] | .[]] | join(",")' <<<"${saml_ok}")
if [[ "${id_type}" == "saml" && "${id_email}" == jsmith@* \
      && ",${id_groups}," == *",apache-users,"* ]]; then
  detail="saml, ${id_email}, apache-users"
  ok=yes
else
  detail="type=${id_type:-?} email=${id_email:-?} groups=${id_groups:-?}"
fi
result "SAML identity" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# SAML, rpatel: Keycloak says yes, Access says no
# ------------------------------------------------------------------------------

ok=no
res=$(jq -r '.result // "none"' <<<"${saml_no}")
if [[ "${res}" == "denied" && "$(jq -r .keycloak_login <<<"${saml_no}")" == "true" ]]; then
  detail="Keycloak signed him in; Access refused him"
  ok=yes
else
  detail="${res}: $(jq -r '.detail // ""' <<<"${saml_no}")"
fi
result "SAML rpatel" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# OIDC, jsmith: Keycloak says yes, Cloudflare cannot finish
# ------------------------------------------------------------------------------

ok=no
res=$(jq -r '.result // "none"' <<<"${oidc_run}")
cb_status=$(jq -r '.callback.status // empty' <<<"${oidc_run}")
if [[ "${res}" == "callback_error" && "$(jq -r .keycloak_login <<<"${oidc_run}")" == "true" ]]; then
  detail="Keycloak signed in; callback failed (${cb_status})"
  ok=yes
elif [[ "${res}" == "page" ]]; then
  detail="OIDC WORKED: Cloudflare reached Keycloak"
else
  detail="${res}: $(jq -r '.detail // ""' <<<"${oidc_run}")"
fi
result "OIDC jsmith" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# WARP off: the same device, no way in
# ------------------------------------------------------------------------------

ok=no
if ./warp_client.sh disconnect >/dev/null 2>&1; then
  off_rc=0
  ./warp_client.sh exec curl -s -o /dev/null --connect-timeout 8 \
    --max-time 10 "${issuer}/.well-known/openid-configuration" \
    >/dev/null 2>&1 || off_rc=$?
  if [[ "${off_rc}" -ne 0 ]]; then
    detail="disconnected: Keycloak times out (curl exit ${off_rc})"
    ok=yes
  else
    detail="disconnected, yet Keycloak answered"
  fi
else
  detail="could not disconnect the client"
fi
./warp_client.sh connect >/dev/null 2>&1 || true
result "WARP off" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# What Cloudflare said
# ------------------------------------------------------------------------------

echo ""
echo "NOTE: The OIDC sign-in's last hops (from the WARP client, WARP up):"
jq -r '.hops[-3:][]? | "NOTE:   " + .' <<<"${oidc_run}"
echo "NOTE: Cloudflare's page at the callback:"
jq -r '(.callback.title // "") + ": " + (.callback.text // "")' <<<"${oidc_run}" \
  | fold -s -w 70 | sed 's/^/NOTE:   /'
echo ""

# ------------------------------------------------------------------------------
# The lab user's laptop, if one may enroll: reported, not checked (it may
# not be enrolled yet). Counts only; the email is never printed.
# ------------------------------------------------------------------------------

lab_email=$(sed -n 's/^warp_user_email *= *"\(.*\)"/\1/p' \
  02-servers/warp_user.auto.tfvars 2>/dev/null || true)
if [[ -n "${lab_email}" ]]; then
  laptops=$(cf_api "devices?per_page=100" | jq -r --arg e "${lab_email}" \
    '[.result[]? | select((.user.email // "") == $e)
      | "\(.name) (\(.os_version // .device_type // "?"), last seen \(.last_seen // "?"))"]
     | if length == 0 then "none yet" else join("; ") end')
  echo "NOTE: Laptop(s) enrolled by the lab user: ${laptops}"
fi
echo "NOTE: Sign in yourself on an enrolled device with:"
echo "NOTE:   ./get_password.sh jsmith  (in apache-users)"
echo "NOTE:   ./get_password.sh rpatel  (not in it)"
echo ""

if [[ ${failed} -gt 0 ]]; then
  echo "ERROR: ${failed} of ${n} checks failed."
  exit 1
fi
echo "NOTE: All ${n} checks passed."
