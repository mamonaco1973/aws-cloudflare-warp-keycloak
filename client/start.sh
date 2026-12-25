#!/bin/bash
# ==============================================================================
# start.sh - start the client's services (run by warp_client.sh)
#
#   dbus      warp-svc talks to warp-cli over the system bus
#   warp-svc  the WARP daemon; enrolls from /var/lib/cloudflare-warp/mdm.xml
#   Xvfb :99  a 1920x1080 display for the browser screenshots
# ==============================================================================

set -euo pipefail

mkdir -p /run/dbus
pgrep -x dbus-daemon >/dev/null || dbus-daemon --system --fork
pgrep -x warp-svc >/dev/null \
  || nohup warp-svc > /var/log/warp-svc.log 2>&1 &
pgrep -x Xvfb >/dev/null \
  || nohup Xvfb :99 -screen 0 1920x1080x24 -nolisten tcp \
       > /var/log/xvfb.log 2>&1 &
sleep 2
echo "NOTE: dbus, warp-svc and Xvfb are running."
