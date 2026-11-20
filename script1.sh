#!/bin/bash
# =====================================================================
# Prime Bank - diagnostic for Red Hat server 192.168.100.74
# Why it does not send logs to the on-prem logger 192.168.100.42
# (it keeps trying to reach 192.168.100.68 instead).
#
# READ-ONLY: changes nothing on the server.
# Only with --test it sends ONE harmless test line to the logger.
#
# Usage:   sudo bash primebank-check-74.sh          (checks only)
#          sudo bash primebank-check-74.sh --test   (checks + test message)
# Output:  screen + /tmp/primebank-check-74-<date>.txt
# =====================================================================

LOGGER_IP="192.168.100.42"
WRONG_IP="192.168.100.68"
THIS_IP="192.168.100.74"
OUT="/tmp/primebank-check-74-$(date +%F-%H%M%S).txt"

if [ "$(id -u)" -ne 0 ]; then echo "Run as root: sudo bash $0"; exit 1; fi
if ! hostname -I | grep -qw "$THIS_IP"; then
  echo "WRONG SERVER: this is not $THIS_IP (IPs here: $(hostname -I))"; exit 1
fi

exec > >(tee "$OUT") 2>&1

echo "================ $(hostname)  $(date '+%F %T %Z') ================"

echo
echo "== 1. System"
echo "   OS:        $(. /etc/os-release 2>/dev/null; echo "$PRETTY_NAME")"
echo "   hostname:  $(hostname)    FQDN: $(hostname -f 2>/dev/null)"
echo "   IPs:       $(hostname -I)"
echo "   disk /:    $(df -h / | awk 'NR==2{print $5" used, "$4" free"}')"
echo "   time sync: $(timedatectl show -p NTPSynchronized --value 2>/dev/null)   now: $(date -u '+%T UTC')"

echo
echo "== 2. Who tries to reach $WRONG_IP / talks to the logger $LOGGER_IP (watching 60 s)"
SEEN=""
for i in $(seq 1 12); do
  L=$(ss -tanup 2>/dev/null | grep -E "${WRONG_IP//./\\.}|${LOGGER_IP//./\\.}")
  [ -n "$L" ] && SEEN="$SEEN"$'\n'"$L"
  sleep 5
done
if [ -n "$SEEN" ]; then
  echo "$SEEN" | awk 'NF {printf "   %-5s %-10s %-22s -> %-22s %s\n", $1, $2, $5, $6, $7}' | sort -u
else
  echo "   no connection to $WRONG_IP or $LOGGER_IP seen in 60 s"
fi

echo
echo "== 3. Log agents / services running"
systemctl list-units --type=service --state=running --no-pager --plain 2>/dev/null \
  | grep -iE 'agent|eagle|beat|fluent|vector|nxlog|syslog|audit|collector|wazuh|ossec|splunk' \
  | awk '{printf "   %-40s %s\n", $1, $4}'

echo
echo "== 4. Config files mentioning $WRONG_IP or $LOGGER_IP"
timeout 120 grep -rIlsE "${WRONG_IP//./\\.}|${LOGGER_IP//./\\.}" /etc /opt /usr/local /var/lib 2>/dev/null | head -n 20 | while read -r f; do
  echo "   $f"
  grep -nE "${WRONG_IP//./\\.}|${LOGGER_IP//./\\.}" "$f" | head -n 3 | sed 's/^/      /'
done

echo
echo "== 5. rsyslog"
echo "   rsyslog: $(systemctl is-active rsyslog 2>/dev/null)"
echo "   forwarding rules:"
grep -rnE 'omfwd|omrelp|@@?[0-9a-zA-Z]|target=' /etc/rsyslog.conf /etc/rsyslog.d/ 2>/dev/null | grep -vE ':\s*#' | sed 's/^/     /' | head -n 10

echo
echo "== 6. auditd (source of the Linux security logs)"
echo "   auditd: $(systemctl is-active auditd 2>/dev/null)"
echo "   audit syslog plugin: $(grep -hE '^\s*active' /etc/audit/plugins.d/syslog.conf /etc/audisp/plugins.d/syslog.conf 2>/dev/null | head -n 1)"

echo
echo "== 7. Network path to the logger"
if timeout 3 bash -c "</dev/tcp/$LOGGER_IP/514" 2>/dev/null; then
  echo "   TCP 514 to $LOGGER_IP: OPEN"
else
  echo "   TCP 514 to $LOGGER_IP: BLOCKED / unreachable"
fi
echo "   route to logger: $(ip route get $LOGGER_IP 2>/dev/null | head -n 1)"
echo "   firewalld: $(systemctl is-active firewalld 2>/dev/null)   SELinux: $(getenforce 2>/dev/null)"

echo
echo "== 8. Recent agent / rsyslog errors (last 2 hours)"
journalctl --since "-2h" --no-pager 2>/dev/null | grep -iE "$WRONG_IP|refused|unreachable|timed out|connection.*fail" | tail -n 8 | cut -c1-170 | sed 's/^/   /'

if [ "$1" = "--test" ]; then
  echo
  echo "== 9. Test message to the logger"
  if logger -n "$LOGGER_IP" -P 514 -T -t eagleye-test "hello from $(hostname) $THIS_IP at $(date -u +%T)" 2>&1; then
    echo "   sent. On the logger check: tail -n 2 /var/log/primebank-custom/redhat-192.168.100.74.log"
  fi
fi

echo
echo "================ done. Saved to $OUT ================"