# ==============================================================================
# The WARP client device: a throwaway "laptop" in a container
#
# Ubuntu 24.04 with the Cloudflare WARP client, a virtual 1920x1080
# display and Google Chrome, both from their vendors' apt repositories.
# warp_client.sh builds and runs it. The container has its own network
# namespace: WARP changes routes inside it only, never on the host.
# ==============================================================================

FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl gnupg dbus iproute2 dnsutils python3 \
      xvfb xdotool imagemagick fonts-dejavu-core fonts-liberation \
 && curl -fsSL https://pkg.cloudflareclient.com/pubkey.gpg \
      | gpg --dearmor -o /usr/share/keyrings/cloudflare-warp.gpg \
 && echo "deb [signed-by=/usr/share/keyrings/cloudflare-warp.gpg] https://pkg.cloudflareclient.com/ noble main" \
      > /etc/apt/sources.list.d/cloudflare-client.list \
 && curl -fsSL https://dl.google.com/linux/linux_signing_key.pub \
      | gpg --dearmor -o /usr/share/keyrings/google-chrome.gpg \
 && echo "deb [arch=amd64 signed-by=/usr/share/keyrings/google-chrome.gpg] https://dl.google.com/linux/chrome/deb/ stable main" \
      > /etc/apt/sources.list.d/google-chrome.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends cloudflare-warp google-chrome-stable \
 && rm -rf /var/lib/apt/lists/*

COPY start.sh /usr/local/bin/start.sh

# Idle until warp_client.sh has written the enrollment file and runs
# start.sh: warp-svc reads that file when it starts.
CMD ["sleep", "infinity"]
