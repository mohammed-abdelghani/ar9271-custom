#!/usr/bin/env bash
# debugfs-export.sh — sample ath9k_htc debugfs knobs into CSV or JSON.
#
# Usage:
#   sudo ./scripts/debugfs-export.sh                 # one JSON snapshot to stdout
#   sudo ./scripts/debugfs-export.sh --csv FILE      # append CSV rows (header auto)
#   sudo ./scripts/debugfs-export.sh --csv FILE -i 5 # every 5s until Ctrl-C
#   sudo ./scripts/debugfs-export.sh --json          # one JSON snapshot
#
# Reads debugfs only. Knob reads are live WMI queries, so keep intervals
# >= 1s. The 'status' file is cached bookkeeping and costs nothing.
set -u

CSV=""; INTERVAL=0
while [ $# -gt 0 ]; do
	case "$1" in
	--csv) CSV="$2"; shift 2 ;;
	-i|--interval) INTERVAL="$2"; shift 2 ;;
	--json) shift ;;
	-h|--help) sed -n '2,12p' "$0"; exit 0 ;;
	*) echo "unknown arg: $1" >&2; exit 2 ;;
	esac
done

[ "$(id -u)" -eq 0 ] || { echo "FATAL: run with sudo — debugfs needs root" >&2; exit 2; }

IFACE=$(find /sys/class/net -mindepth 1 -maxdepth 1 -name 'wlx*' -printf '%f\n' 2>/dev/null | sort | head -1)
[ -n "$IFACE" ] || { echo "FATAL: no wlx* interface" >&2; exit 2; }
D=$(ls -d /sys/kernel/debug/ieee80211/phy*/ath9k_htc 2>/dev/null | head -1)
[ -n "$D" ] && [ -f "$D/status" ] || { echo "FATAL: ath9k_htc debugfs dir not found ('$D')" >&2; exit 2; }

# Extract "key=value" for $2 from text on stdin; empty if absent.
kv() { grep -oE "(^|[ ,:])$2=[^ ,)]+" | head -1 | sed "s/^.*$2=//;s/[^0-9.eE+-].*//"; }

sample() {
	local s ack baw txp rcp nf
	s=$(cat "$D/status" 2>/dev/null)
	ack=$(cat "$D/ack_timeout" 2>/dev/null)
	baw=$(cat "$D/baw" 2>/dev/null)
	txp=$(cat "$D/txpower" 2>/dev/null)
	rcp=$(cat "$D/rc_profile" 2>/dev/null)
	nf=$(cat "$D/nf" 2>/dev/null)

	# status file (cached bookkeeping)
	printf 'fw_version=%s\n'  "$(printf '%s' "$s" | kv fw_version)"
	printf 'channel=%s\n'     "$(printf '%s' "$s" | kv channel)"
	printf 'freq_mhz=%s\n'    "$(printf '%s' "$s" | grep -oE 'freq=[0-9]+' | head -1 | cut -d= -f2)"
	printf 'tx_seq_id=%s\n'   "$(printf '%s' "$s" | kv tx_seq_id)"
	printf 'last_seq_id=%s\n' "$(printf '%s' "$s" | kv last_seq_id)"
	printf 'cmd_timeouts=%s\n' "$(printf '%s' "$s" | kv cmd_timeouts)"
	printf 'rsp_count=%s\n'   "$(printf '%s' "$s" | kv rsp_count)"
	printf 'ping_pong=%s\n'    "$(printf '%s' "$s" | kv pong)"
	printf 'ping_ms=%s\n'     "$(printf '%s' "$s" | kv last_ms)"
	printf 'ack_override=%s\n' "$(printf '%s' "$s" | kv override)"
	# live knob reads (WMI round trips)
	printf 'ack_timeout=%s\n' "$(printf '%s' "$ack" | kv ack_timeout)"
	printf 'baw=%s\n'        "$(printf '%s' "$baw" | kv baw)"
	printf 'txpower=%s\n'    "$(printf '%s' "$txp" | kv tx_power)"
	printf 'rc_step=%s\n'    "$(printf '%s' "$rcp" | head -1 | kv step_dn_inc)"
	printf 'rc_fixed=%s\n'   "$(printf '%s' "$rcp" | head -1 | kv fixed_rate)"
	printf 'nf_dbm=%s\n'     "$(printf '%s' "$nf" | kv noise_floor)"
	printf 'ts=%s\n'         "$(date +%s)"
}

FIELDS="ts fw_version channel freq_mhz tx_seq_id last_seq_id cmd_timeouts rsp_count ping_pong ping_ms ack_override ack_timeout baw txpower rc_step rc_fixed nf_dbm"

kv_get() { printf '%s\n' "$1" | grep -oE "^$2=[^ ]+" | head -1 | cut -d= -f2; }

field_value() { # field_value <dump> <field>
	kv_get "$1" "$2"
}

emit_csv_header() {
	local first=1 f
	for f in $FIELDS; do
		[ $first -eq 0 ] && printf ','
		printf '%s' "$f"; first=0
	done
	printf '\n'
}

emit_csv_row() {
	local dump="$1" f v first=1
	for f in $FIELDS; do
		[ $first -eq 0 ] && printf ','
		first=0
		printf '%s' "$(field_value "$dump" "$f")"
	done
	printf '\n'
}

emit_json() {
	local dump="$1" f v first=1
	printf '{'
	for f in $FIELDS; do
		[ $first -eq 0 ] && printf ','
		first=0
		v=$(field_value "$dump" "$f")
		printf '"%s":"%s"' "$f" "${v:-}"
	done
	printf '}\n'
}

CSV_INIT=0
while :; do
	DUMP=$(sample)
	if [ -n "$CSV" ]; then
		if [ ! -s "$CSV" ]; then emit_csv_header > "$CSV"; fi
		emit_csv_row "$DUMP" >> "$CSV"
	else
		emit_json "$DUMP"
	fi
	[ "$INTERVAL" -gt 0 ] || break
	sleep "$INTERVAL"
done
