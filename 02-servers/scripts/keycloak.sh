#!/bin/bash
# ==============================================================================
# keycloak.sh - Keycloak bootstrap (Terraform templatefile, run by cloud-init)
# ------------------------------------------------------------------------------
#   1. Docker, jq, the AWS CLI.
#   2. Secrets: admin password, OIDC client secret, SAML signing key,
#      svc-keycloak bind password.
#   3. Pin the domain controller's LDAPS certificate as the trust store.
#   4. Write the realm import and start Keycloak with --import-realm.
#   5. Install the SAML signing key as the realm's active RS256 key.
#
# Why step 5 is not in the import: the import would put the private key
# in a file on disk, and a realm that imports its own key providers must
# also list every generated key Keycloak needs (HMAC, AES). Added through
# the admin API, the key comes straight from Secrets Manager and the
# realm keeps the keys a new realm always gets.
#
# Log: /root/userdata.log
# ==============================================================================

set -euo pipefail

LOG=/root/userdata.log
touch "$LOG"
chmod 600 "$LOG"
exec > >(tee -a "$LOG" | logger -t user-data -s 2>/dev/console) 2>&1
trap 'echo "ERROR at line $LINENO: $BASH_COMMAND"' ERR

echo "user-data start: $(date -Is)"

KC_IMAGE="quay.io/keycloak/keycloak:${keycloak_version}"
KC_URL="${keycloak_url}"
REALM="${realm}"
DC_FQDN="${dc_fqdn}"
export AWS_DEFAULT_REGION="${region}"

# ------------------------------------------------------------------------------
# 1. Packages
# ------------------------------------------------------------------------------
export DEBIAN_FRONTEND=noninteractive
for i in 1 2 3 4 5; do
  apt-get update -y && apt-get install -y docker.io jq openssl && break
  echo "apt attempt $i failed; retrying"; sleep 15
done
systemctl enable --now docker

# Snaps install their commands in /snap/bin, which cloud-init leaves off
# PATH. snapd can time out reaching the Snap Store early in first boot.
export PATH="$PATH:/snap/bin"
for i in $(seq 1 30); do
  snap install aws-cli --classic && break
  echo "aws-cli snap attempt $i failed; retrying"; sleep 10
done

# ------------------------------------------------------------------------------
# 2. Secrets
# ------------------------------------------------------------------------------
secret() {
  aws secretsmanager get-secret-value --secret-id "$1" \
    --query SecretString --output text | jq -r "$2"
}

ADMIN_PW="$(secret '${admin_secret}' .password)"
CLIENT_SECRET="$(secret '${client_secret}' .client_secret)"
BIND_PW="$(secret '${bind_secret}' .password)"

# ------------------------------------------------------------------------------
# 3. Trust the DC's LDAPS certificate
# ------------------------------------------------------------------------------
# Samba makes a self-signed CA and server certificate when it provisions.
# Keycloak only talks LDAPS, so it has to trust that certificate; the DC
# is in this VPC, so take what it presents on 636 and pin it.
# ------------------------------------------------------------------------------
mkdir -p /opt/keycloak/truststore /opt/keycloak/import

for i in $(seq 1 60); do
  if openssl s_client -connect "$DC_FQDN:636" -servername "$DC_FQDN" -showcerts \
       </dev/null 2>/dev/null \
     | awk '/BEGIN CERTIFICATE/,/END CERTIFICATE/' > /opt/keycloak/truststore/ad.pem \
     && [ -s /opt/keycloak/truststore/ad.pem ]; then
    echo "LDAPS certificate from $DC_FQDN after $i attempt(s)"
    break
  fi
  echo "waiting for LDAPS on $DC_FQDN:636"; sleep 10
done
[ -s /opt/keycloak/truststore/ad.pem ] || { echo "no LDAPS certificate from $DC_FQDN"; exit 1; }

# ------------------------------------------------------------------------------
# 4. Realm import + start Keycloak
# ------------------------------------------------------------------------------
echo "${realm_json_b64}" | base64 -d \
  | jq --arg bind "$BIND_PW" --arg secret "$CLIENT_SECRET" --arg oidc '${oidc_client_id}' '
      (.clients[] | select(.clientId == $oidc) | .secret) = $secret
      | .components["org.keycloak.storage.UserStorageProvider"][0].config.bindCredential = [$bind]
    ' > /opt/keycloak/import/realm.json

# The container runs as uid 1000.
chown -R 1000:1000 /opt/keycloak
chmod 600 /opt/keycloak/import/realm.json

for i in 1 2 3 4 5; do
  docker pull "$KC_IMAGE" && break
  echo "docker pull attempt $i failed; retrying"; sleep 15
done

# HTTP on 8080 behind the ALB, which ends TLS with the ACM certificate.
# --proxy-headers=xforwarded: trust the ALB's X-Forwarded-Proto, so
# Keycloak builds https:// URLs and sslRequired=external is satisfied.
docker rm -f keycloak >/dev/null 2>&1 || true
docker run -d --name keycloak --restart unless-stopped \
  -p 8080:8080 -p 9000:9000 \
  -v /opt/keycloak/import:/opt/keycloak/data/import:ro \
  -v /opt/keycloak/truststore:/opt/keycloak/conf/truststores:ro \
  -e KC_BOOTSTRAP_ADMIN_USERNAME=admin \
  -e KC_BOOTSTRAP_ADMIN_PASSWORD="$ADMIN_PW" \
  "$KC_IMAGE" start \
    --db=dev-file \
    --http-enabled=true \
    --http-port=8080 \
    --proxy-headers=xforwarded \
    --hostname="$KC_URL" \
    --health-enabled=true \
    --truststore-paths=/opt/keycloak/conf/truststores/ad.pem \
    --import-realm

echo "waiting for Keycloak to report ready"
for i in $(seq 1 90); do
  if curl -fsS http://localhost:9000/health/ready >/dev/null 2>&1; then
    echo "Keycloak ready after $((i * 5))s"
    break
  fi
  sleep 5
done
curl -fsS http://localhost:9000/health/ready >/dev/null

# ------------------------------------------------------------------------------
# 5. The SAML signing key
# ------------------------------------------------------------------------------
# Priority 200 beats the generated key (100), so this key signs every
# RS256 signature in the realm: SAML responses and assertions, and OIDC
# tokens too. Cloudflare holds its certificate (access.tf).
# ------------------------------------------------------------------------------
kcadm() { docker exec -i keycloak /opt/keycloak/bin/kcadm.sh "$@"; }

kcadm config credentials --server http://localhost:8080 --realm master \
  --user admin --password "$ADMIN_PW"

KEY_NAME=cloudflare-saml-signing
if [ "$(kcadm get components -r "$REALM" -q name="$KEY_NAME" | jq length)" = "0" ]; then
  aws secretsmanager get-secret-value --secret-id '${saml_key_secret}' \
    --query SecretString --output text \
  | jq --arg realm "$REALM" --arg name "$KEY_NAME" '{
      name: $name,
      providerId: "rsa",
      providerType: "org.keycloak.keys.KeyProvider",
      parentId: $realm,
      config: {
        priority: ["200"], enabled: ["true"], active: ["true"],
        algorithm: ["RS256"],
        privateKey: [.private_key], certificate: [.certificate]
      }
    }' \
  | kcadm create components -r "$REALM" -f -
fi

echo "realm keys:"
kcadm get keys -r "$REALM" \
  | jq -r '.keys[] | "  \(.algorithm) \(.providerPriority) \(.kid)"'

echo "user-data complete: $(date -Is)"
