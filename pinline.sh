#!/bin/bash

usage() {
    echo 'Usage: pinline.sh [--dry-run] [--cpus 0,2-5,32] IFACE [IFACE ...]'
}

error() {
    printf 'pinline: %s\n' "$*" >&2
}

cpu_list() {
    awk -v online="$1" -v selected="$2" '
        function expand(list, check,    n,i,r,j,lo,hi) {
            n = split(list, ranges, ",")
            for (i = 1; i <= n; i++) {
                if (ranges[i] !~ /^[0-9]+(-[0-9]+)?$/) exit 1
                split(ranges[i], r, "-")
                lo = r[1]+0
                hi = r[2] == "" ? lo : r[2]+0
                if (lo > hi) exit 1
                for (j = lo; j <= hi; j++) {
                    if (!check) available[j] = 1
                    else {
                        if (!(j in available) || seen[j]++) exit 1
                        printf "%d ", j
                    }
                }
            }
        }
        BEGIN { expand(online, 0); expand(selected, 1) }
    '
}

vectors() {
    local net=$1 driver=''
    if [[ -L $net/device/driver ]]; then
        driver=$(readlink "$net/device/driver") || return 1
        driver=${driver##*/}
    fi

    # ice gives you ice-eth0-TxRx-0, igb can just give you eth0-rx-0
    awk -v dev="${net##*/}" -v driver="$driver" '
        $1 ~ /^[0-9]+:$/ && $(NF-1) !~ /,$/ {
            label = $NF
            if (!match(tolower(label), /-(rx|tx|txrx)-[0-9]+$/)) next
            name = substr(label, 1, RSTART-1)
            if (name != dev && (driver == "" || name != driver "-" dev)) next
            sub(/:$/, "", $1)
            sub(/^.*-/, "", label)
            print $1, $NF, label
        }
    ' "$2/interrupts"
}

owns_irq() {
    local actions=$1/kernel/irq/$2/actions
    [[ ! -e $actions || ( -r $actions && $(< "$actions") == "$3" ) ]]
}

pin() {
    local proc=$1 sys=$2 irq=$3 label=$4 from=$5 to=$6
    local file=$proc/irq/$irq/smp_affinity_list
    owns_irq "$sys" "$irq" "$label" || return 1
    [[ -r $file && $(< "$file") == "$from" ]] || return 1
    [[ $from != "$to" ]] || return 0

    # bash can write the newline separately and procfs gives you EINVAL on the second write
    printf '%s' "$to" > "$file" && [[ $(< "$file") == "$to" ]]
}

main() {
    local proc=$1 sys=$2 dry=0 selected='' online expanded dev net rows
    local irq label vector cpu file old actual effective i j n=0
    local -a cpus irqs labels targets previous seen
    shift 2
    while (( $# )); do
        case $1 in
            --dry-run) dry=1 ;;
            --cpus)
                if [[ ! ${2-} =~ ^[0-9,-]+$ ]]; then usage >&2; return 2; fi
                selected=$2
                shift ;;
            -h|--help) usage; return 0 ;;
            --) shift; break ;;
            -*) usage >&2; return 2 ;;
            *) break ;;
        esac
        shift
    done
    if (( ! $# )); then usage >&2; return 2; fi

    IFS= read -r online < "$sys/devices/system/cpu/online" || return 1
    expanded=$(cpu_list "$online" "${selected:-$online}") || {
        error "expected distinct online CPUs (online $online)"; return 2
    }
    read -r -a cpus <<< "$expanded"
    if (( ${#cpus[@]} == 0 )); then error 'no online CPUs'; return 1; fi

    # check eth1 for vectors before touching eth0
    for dev in "$@"; do
        net=$sys/class/net/$dev
        if [[ ! $dev =~ ^[a-zA-Z0-9_.-]+$ || $dev == . || $dev == .. || ! -d $net ]]; then
            error "invalid or missing interface $dev"; return 1
        fi
        rows=$(vectors "$net" "$proc") || return 1
        if [[ -z $rows ]]; then error "no supported queue IRQs for $dev"; return 1; fi
        while read -r irq label vector; do
            if [[ -d $net/device/msi_irqs && ! -e $net/device/msi_irqs/$irq ]]; then
                error "IRQ $irq does not belong to $dev"; return 1
            fi
            if [[ -n ${seen[irq]-} ]]; then error "duplicate IRQ $irq"; return 1; fi
            if ! owns_irq "$sys" "$irq" "$label"; then
                error "IRQ $irq changed or is shared"; return 1
            fi
            seen[irq]=1
            cpu=${cpus[10#$vector % ${#cpus[@]}]}
            file=$proc/irq/$irq/smp_affinity_list
            if [[ ! -r $file ]]; then error "cannot read $file"; return 1; fi
            old=$(< "$file") || return 1
            if [[ -z $old ]]; then error "empty affinity for IRQ $irq"; return 1; fi
            if [[ $dry == 0 && $old != "$cpu" && ! -w $file ]]; then
                error "cannot write $file"; return 1
            fi
            irqs[n]=$irq
            labels[n]=$label
            targets[n]=$cpu
            previous[n]=$old
            n=$((n+1))
        done <<< "$rows"
    done

    if pgrep -x irqbalance >/dev/null 2>&1; then
        echo 'pinline: irqbalance is running and may move these IRQs' >&2
    fi
    for ((i=0; i<n; i++)); do
        irq=${irqs[i]}
        cpu=${targets[i]}
        old=${previous[i]}
        printf '%s IRQ %s  %s -> %s\n' "${labels[i]}" "$irq" "$old" "$cpu"
        if (( dry )); then continue; fi
        if ! pin "$proc" "$sys" "$irq" "${labels[i]}" "$old" "$cpu"; then
            error "could not pin IRQ $irq to CPU $cpu"
            # leave the irq alone if irqbalance already moved it
            for ((j=i-1; j>=0; j--)); do
                [[ ${targets[j]} != "${previous[j]}" ]] || continue
                pin "$proc" "$sys" "${irqs[j]}" "${labels[j]}" "${targets[j]}" "${previous[j]}" ||
                    printf 'pinline: could not restore IRQ %s\n' "${irqs[j]}" >&2
            done
            return 1
        fi
    done
    if (( dry )); then return 0; fi

    # the write can stick before the next irq lands on that cpu
    local waited=0
    for ((i=0; i<n; i++)); do
        irq=${irqs[i]}
        cpu=${targets[i]}
        effective=$proc/irq/$irq/effective_affinity_list
        if [[ -r $effective ]]; then
            IFS= read -r actual < "$effective" || return 1
            if [[ $actual != "$cpu" && $waited == 0 ]]; then
                sleep 1
                waited=1
                IFS= read -r actual < "$effective" || return 1
            fi
            if [[ $actual != "$cpu" ]]; then
                printf 'pinline: IRQ %s effective affinity is still %s\n' "$irq" "$actual" >&2
            fi
        fi
    done
    return 0
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main /proc /sys "$@"
fi
