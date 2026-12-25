#!/bin/bash
# ==============================================================================
# web.sh.tpl - Apache for both sites (Terraform templatefile, cloud-init)
#
# One page, index.html, filled in per request by Apache's server-side
# includes (mod_include):
#
#   Host                                 which site this is (aws-saml or
#                                        aws-oidc) and so which login
#   Cf-Access-Authenticated-User-Email   who Access signed in, added by
#                                        Cloudflare on every request
#
# A script on the page also asks Access who signed in
# (/cdn-cgi/access/get-identity, answered by Cloudflare's edge, never by
# this server) and shows the login type and AD groups it reports.
#
# /health answers the ALB's health check.
# ==============================================================================

set -euo pipefail

exec > >(tee -a /var/log/cf-wkc-web.log) 2>&1

export DEBIAN_FRONTEND=noninteractive
for i in 1 2 3 4 5; do
  apt-get update -y && apt-get install -y apache2 && break
  echo "apt attempt $i failed; retrying"; sleep 15
done

a2enmod include >/dev/null

echo ok > /var/www/html/health

# The <!--#...--> lines are Apache's. The email_off comments stop
# Cloudflare's Email Obfuscation (on by default) from replacing the
# address with "[email protected]"; Cloudflare strips the comments.
cat > /var/www/html/index.html <<'HTML'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<!--#if expr='%%{HTTP_HOST} =~ /^${saml_fqdn}/' -->
<!--#set var="LOGIN" value="SAML" --><!--#set var="ACCENT" value="#3fb950" -->
<!--#else -->
<!--#set var="LOGIN" value="OpenID Connect" --><!--#set var="ACCENT" value="#58a6ff" -->
<!--#endif -->
<title>cf-wkc <!--#echo var="HTTP_HOST" --></title>
<style>
  body { margin: 0; min-height: 100vh; display: flex; align-items: flex-start;
         justify-content: center; background: #0d1117; color: #e6edf3;
         font-family: -apple-system, "Segoe UI", Helvetica, Arial,
         sans-serif; }
  /* Sized in vw so the page fills the window at any size (shown on video). */
  main { width: 92vw; padding: 3vw 0; }
  h1 { font-size: max(24px, 4.2vw); margin: 0 0 1vw; white-space: nowrap; }
  .lock { color: <!--#echo var="ACCENT" -->; }
  p { font-size: max(15px, 1.6vw); color: #8b949e; line-height: 1.5; }
  .flow { font-size: max(16px, 1.8vw); margin: 2vw 0; color: #e6edf3; }
  .flow b { color: <!--#echo var="ACCENT" -->; }
  table { border-collapse: collapse; font-size: max(15px, 1.5vw); }
  td { padding: 6px 32px 6px 0; }
  td:first-child { color: #8b949e; }
</style>
</head>
<body>
<main>
  <h1><span class="lock">&#128274;</span> <!--#echo var="HTTP_HOST" --></h1>
  <p>Signed in by Cloudflare Access over <!--#echo var="LOGIN" -->, with
     Keycloak as the identity provider. Keycloak is private: its name,
     ${keycloak}, resolves to an internal load balancer that only this
     VPC, and devices on Cloudflare WARP, can reach.</p>
  <div class="flow">Browser <b>&mdash;<!--#echo var="LOGIN" -->&rarr;</b>
     Cloudflare Access <b>&mdash;tunnel&rarr;</b> cloudflared
     <b>&mdash;HTTPS&rarr;</b> internal ALB <b>&mdash;HTTP&rarr;</b> Apache</div>
  <table>
    <tr><td>Access login</td><td id="login"><!--#echo var="LOGIN" --></td></tr>
    <tr><td>Signed in as</td><td id="user"><!--email_off--><!--#echo var="HTTP_CF_ACCESS_AUTHENTICATED_USER_EMAIL" --><!--/email_off--></td></tr>
    <tr><td>Identity provider type</td><td id="idp">&hellip;</td></tr>
    <tr><td>AD groups (from Keycloak)</td><td id="groups">&hellip;</td></tr>
    <tr><td>Cloudflare request (CF-Ray)</td><td id="cf_ray"><!--#echo var="HTTP_CF_RAY" --></td></tr>
  </table>
</main>
<script>
  // What Access itself recorded at sign-in. The SAML "groups" attribute
  // (Keycloak's role list: the AD groups plus Keycloak's own built-in
  // roles, which are filtered out here) lands in "groups".
  fetch("/cdn-cgi/access/get-identity", { credentials: "same-origin" })
    .then(r => r.json())
    .then(id => {
      document.getElementById("idp").textContent =
        (id.idp && id.idp.type) || "?";
      let g = id.groups || [];
      if (!Array.isArray(g)) g = [g];
      g = g.filter(x => !/^(default-roles-|offline_access|uma_authorization|manage-account|view-profile)/.test(x));
      document.getElementById("groups").textContent = g.join(", ") || "none";
    })
    .catch(() => {
      document.getElementById("idp").textContent = "unavailable";
      document.getElementById("groups").textContent = "unavailable";
    });
</script>
</body>
</html>
HTML

cat > /etc/apache2/conf-available/cf-wkc.conf <<'CONF'
<Directory /var/www/html>
    Options +Includes
    AddOutputFilter INCLUDES .html
</Directory>
CONF
a2enconf cf-wkc >/dev/null

systemctl enable apache2
systemctl restart apache2
echo "NOTE: Bootstrap complete."
