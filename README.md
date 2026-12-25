# Cloudflare WARP + a Private Keycloak: SAML From Anywhere, OIDC Still Fails

A Keycloak with no internet exposure can be the identity provider for
Cloudflare Access over **SAML**, because the browser carries the signed
assertion. Without WARP, that only works for browsers inside the private
network.

This lab adds **Cloudflare WARP**. A device anywhere, enrolled in the
Zero Trust organization, reaches the private Keycloak through the
tunnel's **private-network route**. So SAML sign-in works from anywhere,
and the Keycloak still has no public address.

| From a device outside the VPC | Result |
|---|---|
| WARP off: open `keycloak-private.<zone>` | times out (it resolves to `10.x`) |
| WARP on: open `keycloak-private.<zone>` | Keycloak answers, through the tunnel |
| WARP on: `aws-saml.<zone>` | signs in to Keycloak, shows the page |
| WARP on: `aws-oidc.<zone>` | signs in to Keycloak, then **Cloudflare fails at its callback** |

**Why OIDC still fails:** WARP routes the *device's* traffic. OIDC needs
*Cloudflare's own servers* to call Keycloak's token endpoint, to exchange
the code the browser brought back. Those servers are not WARP devices and
still have no route to `10.x`. With SAML, Cloudflare never calls Keycloak:
it checks the assertion's signature against a certificate it was given
at setup.

The OIDC failure looks like this:

```
GET  keycloak-private.<zone>/realms/mcloud/protocol/openid-connect/auth   200
POST keycloak-private.<zone>/realms/mcloud/login-actions/authenticate     302 (code)
GET  <team>.cloudflareaccess.com/cdn-cgi/access/callback                  400
     "Authentication error: Failed to fetch user/group information
      from the identity provider"
```

## What it builds

```
       WARP device (laptop or the lab's client container)
         | split tunnel: ONLY 10.0.0.0/24 goes through WARP
         v
   +----------------------------------------------------+
   |  Cloudflare: Access (team domain, callback), WARP   |
   +----------------------------------------------------+
         ^  tunnel (cloudflared dials out)
         |  public routes: aws-saml, aws-oidc
         |  private route: 10.0.0.0/24
   +-----|----------------- VPC 10.0.0.0/24 (private) ------------------+
   |  cloudflared ---> internal ALB :443                                |
   |                    |  aws-saml / aws-oidc -> Apache                |
   |                    |  keycloak-private     -> Keycloak --LDAPS--> AD DC
   |  NAT gateway: the only way out. Nothing comes in but the tunnel.   |
   +--------------------------------------------------------------------+
```

**01-directory**
- VPC with private subnets only (the NAT gateway sits in a public subnet
  by itself)
- mini-AD: a Samba 4 domain controller with users jsmith, edavis, rpatel
  and akumar. jsmith and edavis are in the AD group `apache-users`.
- the AD passwords, in Secrets Manager

**02-servers**
- **Keycloak 26**, federated to AD over LDAPS, with two clients for
  Cloudflare: an OIDC client and a SAML client. The SAML client signs
  responses and assertions with a key pair Terraform made.
- **One internal ALB** with one ACM certificate for all three names. By
  host name it serves Keycloak (`keycloak-private.<zone>`) and both sites
  (Apache).
- **Keycloak's name is DNS-only.** It is a Cloudflare CNAME to the internal
  ALB, so public DNS answers with `10.x` and nothing on the internet can
  connect.
- **cloudflared** in Docker on its own instance, with its token in SSM
  Parameter Store.
- **One tunnel** with two public routes (the sites) and **one private
  route**, the VPC's CIDR (`warp.tf`).
- **Two Access logins** to the same Keycloak (SAML and OIDC), and one
  Access application per site, each with a single login and a policy that
  admits the AD group `apache-users`.
- **What WARP devices need** (`warp.tf`):
  - **A service token** that the lab's client container enrolls with.
  - **A one-time PIN login**, for a person's laptop, created only when
    `warp_user_email` is set.
  - **The device enrollment rule.** It admits only that token and that one
    email, and offers only the one-time PIN, never the private Keycloak.
    A device can't reach Keycloak until it is enrolled.
  - **A lab-only device profile.** It matches just the token and that
    email. Split tunnel is in **include** mode with only the VPC CIDR, in
    **Traffic only** mode, so the device keeps its own DNS and the rest of
    its traffic.

**The WARP client container** (`warp_client.sh`, `client/`)
- Ubuntu with the Cloudflare WARP client, Google Chrome and a 1920x1080
  virtual display. It is a device outside the VPC with its own network
  namespace, so WARP never changes the host's routes.
- It enrolls with the service token through an MDM file written over
  stdin, so the token secret never touches the disk.

## Prerequisites

- AWS credentials (us-east-1).
- A domain on **Cloudflare** (`CF_ZONE` in `lab.env`) that public DNS
  delegates to Cloudflare, with **Zero Trust** set up once in the
  dashboard (a team name and the Free plan).
- `CLOUDFLARE_API_TOKEN` exported, with these permissions:
  - Zone > DNS > Edit
  - Account > Cloudflare Tunnel > Edit
  - Account > Access: Apps and Policies > Edit
  - Account > Access: Organizations, Identity Providers, and Groups > Edit
  - Account > Zero Trust > Edit
- `aws`, `terraform`, `jq`, `curl`, `dig`, and Docker usable by your user.
- Optional, to enroll your own laptop: put your email in
  `02-servers/warp_user.auto.tfvars`. That file is git-ignored and holds
  one line:

  ```
  warp_user_email = "you@example.com"
  ```

`./check_env.sh` checks all of this. It also refuses to build over a
device enrollment app or one-time PIN login the lab did not create.

## Account-wide settings

The lab creates or changes these, and puts each back on destroy:

| Setting | What the lab does |
|---|---|
| Device enrollment app (Access app of type `warp`, one per account) | creates it with the lab's two policies; deletes it on destroy |
| One-time PIN login (one per account) | creates it if `warp_user_email` is set; deletes it on destroy |
| Gateway proxy for TCP (device settings) | turns it on only if it is off, after saving the settings; restores them exactly on destroy (`warp_settings.sh`) |

The account's default device profile, DNS settings and other apps are not
touched.

## Build

```bash
export CLOUDFLARE_API_TOKEN=...
./apply.sh
```

The build takes about **15–25 minutes**:

1. The network and the domain controller (the controller provisions Samba
   and reboots).
2. The Gateway proxy check.
3. Keycloak, the sites, the tunnel and Access. Keycloak bootstraps after
   Terraform returns.
4. The WARP client container. The first build of its image takes a few
   minutes; later builds use the cache.

`apply.sh` waits for each step, then runs `validate.sh`.

## Validate

`./validate.sh` runs 16 checks. The device-side ones run in the WARP
client container:

- The tunnel is healthy, with the two sites and the private route
  `10.0.0.0/24`.
- Both sites redirect to Access.
- Keycloak's record is DNS-only, and public DNS answers `10.x`.
- From this machine, which has no WARP, Keycloak is unreachable.
- The ALB is internal and no instance has a public IP.
- Both Access logins point at the private Keycloak.
- WARP setup: enrollment admits the lab's token, the profile includes
  only the VPC CIDR in Traffic-only mode, and the TCP proxy is on.
- The client is registered and connected, and reaches Keycloak at `10.x`.
- **SAML jsmith** signs in end to end from the client. Access records a
  `saml` login and the AD group `apache-users`.
- **SAML rpatel** signs in to Keycloak, and Access refuses him.
- **OIDC jsmith**, with WARP up: Keycloak signs him in, and Access's
  callback returns 400.
- **WARP off:** the same client, disconnected, times out on Keycloak.

It prints Cloudflare's OIDC error page. If a lab user's laptop may
enroll, it also reports whether one has; it never prints the email.

## Try it on your laptop

1. Set `warp_user_email` (see Prerequisites) and run `./apply.sh`.
2. Install the Cloudflare One (WARP) client.
3. Open it and choose **Log in to Cloudflare Zero Trust**.
4. Enter the team name that `apply.sh` prints.
5. Enter your email, then the one-time PIN Cloudflare sends.
6. Once connected, the client shows **Traffic only**, with only the lab
   CIDR in its routes.
7. Open `https://aws-saml.<zone>/` and sign in as `jsmith` (password:
   `./get_password.sh jsmith`). The page shows the `saml` login and the AD
   groups.
8. Open `https://aws-oidc.<zone>/`. Keycloak signs you in, then Cloudflare
   shows the authentication error.
9. Turn WARP off and open `https://keycloak-private.<zone>/`. It times
   out.

## Cost

About **$0.18/hour** while it runs (us-east-1 on-demand):

| Item | $/hour |
|---|---|
| NAT gateway + its public IPv4 | 0.050 |
| Keycloak, t3.medium | 0.042 |
| Internal ALB (+ minimal LCU) | 0.030 |
| Domain controller, t3.small | 0.021 |
| Apache + connector, 2 x t3.micro | 0.021 |
| EBS (about 50 GB gp3), Secrets Manager | 0.012 |

The WARP client container runs on your machine. Cloudflare Tunnel,
Access and WARP (Zero Trust Free plan, up to 50 users), DNS and the ACM
certificate add nothing.

## Teardown

```bash
./destroy.sh
```

It tears down in this order:

1. The WARP client: its registration, container and image. Then any device
   still registered through the lab's token or the lab user's email.
2. 02-servers. If Cloudflare still sees the connector's connections, it
   retries the tunnel delete.
3. 01-directory.
4. The device settings, put back exactly if apply had changed them.

Then it searches AWS (by the `lab` tag and by name), Cloudflare (WARP
devices, routes and profiles included) and Docker for anything left, and
fails if it finds any.

Secrets are created with no recovery window, so their names are free at
once. The Cloudflare zone, its other records and the Zero Trust
organization are never touched.

## Files

| Path | What |
|---|---|
| `lab.env` | the Cloudflare zone and Keycloak's host name |
| `apply.sh`, `destroy.sh`, `check_env.sh`, `validate.sh` | build, teardown, prerequisites, checks |
| `warp_client.sh`, `client/` | the WARP client container |
| `warp_settings.sh` | the account's Gateway proxy switch: save, enable, restore |
| `signin.py` | the browser stand-in validate.sh runs on the WARP client |
| `ssm.sh` | SSM Run Command helper (Keycloak's bootstrap wait) |
| `get_password.sh` | prints lab passwords from Secrets Manager |
| `01-directory/` | VPC, NAT, mini-AD, AD secrets |
| `02-servers/` | Keycloak, ALB, certificate, Apache, connector, tunnel, Access, WARP |
