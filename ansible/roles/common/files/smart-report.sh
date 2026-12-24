#!/usr/bin/env bash
# Managed by Ansible (role common). Reads the SMART state of every SATA, USB
# and NVMe disk and writes the result as annotations on this node's own
# Node object. The homelab-healthcheck CronJob reads them and alerts
# (k8s/infrastructure/homelab-healthcheck.yaml).
#
# Usage: smart-report <expected number of disks> <max bad sectors>
# DRY_RUN=1 only prints the result.
set -uo pipefail

expected=$1
max_bad=$2
KUBECONFIG_FILE=/var/lib/rancher/k3s/agent/kubelet.kubeconfig

problems=()
seen=0

while read -r name type tran; do
  [ "$type" = disk ] || continue
  case "$tran" in sata | usb | nvme) ;; *) continue ;; esac
  seen=$((seen + 1))

  json=$(timeout 60 smartctl --json=c -i -H -A "/dev/$name")
  # Prints nothing for a healthy disk. Attributes: 5 = reallocated,
  # 197 = pending, 198 = uncorrectable sectors. The exit status is a bit
  # mask, 16 = a prefail attribute is at or below its threshold.
  result=$(jq -r --arg d "$name" --argjson max "$max_bad" '
    "\($d) (\(.model_name // "unknown model"))" as $disk
    | [ (if .smart_status.passed == null then "no SMART health status"
         elif .smart_status.passed then empty
         else "SMART health FAILED" end),
        (if ((.smartctl.exit_status // 0) / 16 | floor) % 2 == 1
         then "prefail attribute below threshold" else empty end),
        (.ata_smart_attributes.table[]?
         | select((.id == 5 or .id == 197 or .id == 198) and .raw.value > $max)
         | "\(.name)=\(.raw.value)"),
        (.nvme_smart_health_information_log.media_errors // 0
         | select(. > $max) | "media_errors=\(.)") ]
    | if length > 0 then "\($disk): \(join(", "))" else "healthy" end
  ' <<<"$json" 2>/dev/null)

  case "$result" in
    healthy) ;;
    "") problems+=("$name: smartctl returned nothing usable") ;;
    *) problems+=("$result") ;;
  esac
done < <(lsblk -dn -o NAME,TYPE,TRAN)

# A dead disk often just disappears.
[ "$seen" -ge "$expected" ] || problems+=("only $seen of $expected disks found")

if [ "${#problems[@]}" -eq 0 ]; then
  status=ok
  message="$seen disk(s) healthy"
else
  status=fail
  message=$(printf '%s; ' "${problems[@]}")
  message=${message%; }
fi

echo "$status: $message"
[ -z "${DRY_RUN:-}" ] || exit 0

# The kubelet's own credentials: they may only change this node.
k3s kubectl --kubeconfig "$KUBECONFIG_FILE" annotate node "$(hostname)" --overwrite \
  "homelab.local/smart-status=$status" \
  "homelab.local/smart-message=$message" \
  "homelab.local/smart-checked-at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
