#!/bin/bash
set -eu

cd "$(dirname "$0")/.."
source ./pinline.sh

root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
proc=$root/proc
sys=$root/sys
mkdir -p "$proc" "$sys/devices/system/cpu" "$sys/class/net/eth0" "$sys/class/net/vlan.7"
echo '0-1,32,64,128-129' > "$sys/devices/system/cpu/online"
ice=$sys/class/net/enp4s0/device
mkdir -p "$ice/msi_irqs"
ln -s /drivers/ice "$ice/driver"
touch "$ice/msi_irqs/81" "$ice/msi_irqs/82"
cat > "$proc/interrupts" <<'IRQS'
           CPU0 CPU1
 40:         12    7   PCI-MSI 524288-edge eth0-TxRx-0
 43:          9    7   PCI-MSI 524289-edge eth0-rx-2
 47:          0    0   PCI-MSI 524290-edge eth0-tx-2
 48:          0    0   PCI-MSI 524291-edge eth0-rx-08
 50:          4    1   PCI-MSI 524292-edge eth01-rx-1
 51:          4    1   PCI-MSI 524293-edge eth0-admin-1
 52:          4    1   PCI-MSI 524294-edge other, eth0-rx-1
 53:          4    1   PCI-MSI 524295-edge eth0-rx-1, other
 54:          4    1   PCI-MSI 524296-edge unrelated-eth0-rx-2
 55:          4    1   PCI-MSI 524297-edge eth0-tx-1-extra
 70:          0    0   PCI-MSI 524298-edge vlan.7-RX-3
 71:          0    0   PCI-MSI 524299-edge vlanX7-RX-1
 81:          0    0   PCI-MSI 524300-edge ice-enp4s0-TxRx-4
 82:          0    0   PCI-MSI 524301-edge ice-enp4s0-TxRx-5
IRQS

for irq in 40 43 47 48 70 81 82; do
    mkdir -p "$proc/irq/$irq"
    echo 0-129 > "$proc/irq/$irq/smp_affinity_list"
done

run() { main "$proc" "$sys" "$@"; }
fail() { echo "failed: $*" >&2; exit 1; }
reject() {
    if run "$@" > "$root/out" 2>&1; then fail "accepted $*"; fi
}
expect() {
    local actual
    actual=$(cat "$proc/irq/$1/smp_affinity_list")
    [[ $actual == "$2" ]] || fail "IRQ $1 got $actual, expected $2"
}

run --dry-run eth0 vlan.7 enp4s0 > "$root/plan"
[[ $(wc -l < "$root/plan") -eq 7 ]] || fail 'unexpected vector count'
grep -q '^eth0-rx-2 IRQ 43  0-129 -> 32$' "$root/plan"
expect 43 0-129

reject
reject --unknown eth0
reject eth0 ../net
reject eth0 missing
reject eth0 eth0
reject --cpus
for list in 0-2 2 32,32 32-1 "0," -1 1--2 0,,1 1x; do
    reject --cpus "$list" eth0
done
mkdir "$sys/class/net/lo"
reject eth0 lo
rm "$ice/msi_irqs/82"
reject eth0 enp4s0
touch "$ice/msi_irqs/82"
mv "$proc/irq/82" "$root/82"
reject eth0 enp4s0
mv "$root/82" "$proc/irq/82"
mkdir -p "$sys/kernel/irq/40"
echo 'another-device' > "$sys/kernel/irq/40/actions"
reject eth0
echo 'eth0-TxRx-0' > "$sys/kernel/irq/40/actions"
expect 40 0-129
expect 43 0-129

# fail on irq 47 after 2 writes, then do it again with irq 40 moved to cpu 64
for moved in no yes; do
    (
        # shellcheck disable=SC2329
        owns_irq() {
            if [[ $2 == 47 && $(< "$proc/irq/43/smp_affinity_list") == 32 ]]; then
                if [[ $moved == yes ]]; then echo 64 > "$proc/irq/40/smp_affinity_list"; fi
                return 1
            fi
            return 0
        }
        reject eth0
    )
    grep -q 'could not pin IRQ 47' "$root/out"
    if [[ $moved == yes ]]; then
        expect 40 64
        grep -q 'could not restore IRQ 40' "$root/out"
        echo 0-129 > "$proc/irq/40/smp_affinity_list"
    else
        expect 40 0-129
    fi
    expect 43 0-129
    expect 47 0-129
done

echo 0 > "$proc/irq/81/effective_affinity_list"
run eth0 vlan.7 enp4s0 > "$root/applied" 2> "$root/log"
cmp "$root/plan" "$root/applied"
grep -q 'IRQ 81 effective affinity is still 0' "$root/log"
expect 40 0
expect 43 32
expect 47 32
expect 48 32
expect 70 64
expect 81 128
expect 82 129

run --cpus 64,0-1,32 eth0 vlan.7 > /dev/null
expect 40 64
expect 43 1
expect 47 1
expect 48 64
expect 70 32
run --cpus 128 eth0 > /dev/null
expect 40 128
expect 48 128
run --cpus 128 eth0 > "$root/again"
grep -q '^eth0-tx-2 IRQ 47  128 -> 128$' "$root/again"

echo 'pinline tests passed'
