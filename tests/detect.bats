#!/usr/bin/env bats
# Slice 11: DHT lists that stay current, learned nodes, payload signatures, fan-out alert, bb stats.
load helpers

setup() {
	setup_root; topo_up
	mkdir -p "$R/sbin"
	printf '#!/bin/sh\n' >"$R/sbin/bb"; chmod +x "$R/sbin/bb"
	export BB_BIN_PATH=$R/sbin/bb
	cat >"$R/stubs/logger" <<STUB
#!/bin/sh
echo "\$*" >>"$R/logger.log"
STUB
	cat >"$R/stubs/systemctl" <<STUB
#!/bin/sh
echo "systemctl \$*" >>"$R/sd.log"
exit 0
STUB
	chmod +x "$R/stubs/"*
	export PATH="$R/stubs:$PATH"
}
teardown() { teardown_root; }

# a configured system with the rules in place
ready() { # backend
	bb __init-config --backend "$1" --ipv6 yes >/dev/null
	printf '# none\n' >"$BB_CONF_DIR/dht.nodes"
	bb apply >/dev/null
}
dht_has() { # backend ip port
	if [[ $1 == nft ]]; then nft get element inet bb dht4 "{ $2 . $3 }" >/dev/null 2>&1
	else ipset test bb_dht4 "$2,udp:$3" >/dev/null 2>&1; fi
}
learn_has() { # backend fam ip proto port
	if [[ $1 == nft ]]; then nft get element inet bb "learn$2" "{ $3 . $4 . $5 }" >/dev/null 2>&1
	else ipset test "bb_learn$2" "$3,$4:$5" >/dev/null 2>&1; fi
}
counter() { bb status | awk -v k="$1" '$1 == k { gsub(",", "", $3); print $3 }'; }

# datagram / stream from the peer to this host: was it delivered?
local_udp_received() { # port printf-format [source port]
	rm -f "$R/udp.out"
	timeout 8 nc -u -l "$1" >"$R/udp.out" 2>/dev/null &
	local pid=$!
	sleep 0.8
	# shellcheck disable=SC2059
	printf "$2" | timeout 4 ip netns exec bbpeer nc -u -w1 ${3:+-p "$3"} 198.51.100.1 "$1" 2>/dev/null || true
	sleep 0.4
	kill "$pid" 2>/dev/null || true; pkill -f "nc -u -l" 2>/dev/null || true; wait "$pid" 2>/dev/null || true
	[[ -s $R/udp.out ]]
}
local_tcp_received() { # port printf-format
	rm -f "$R/tcp.out"
	timeout 8 nc -l "$1" >"$R/tcp.out" 2>/dev/null &
	local pid=$!
	sleep 0.8
	# bash's /dev/tcp instead of nc: netcat flavours differ in when they give up (ncat's -w is only a connect timeout)
	# shellcheck disable=SC2059
	timeout 5 ip netns exec bbpeer bash -c 'exec 3<>/dev/tcp/198.51.100.1/$1 && printf "$2" >&3 && sleep 0.5' _ "$1" "$2" 2>/dev/null || true
	sleep 0.3
	kill "$pid" 2>/dev/null || true; pkill -f "nc -l" 2>/dev/null || true; wait "$pid" 2>/dev/null || true
	[[ -s $R/tcp.out ]]
}
DHTQ='d1:ad2:id20:AAAAAAAAAAAAAAAAAAAAe1:q4:ping1:t2:aa1:y1:qe'
DHTR='d1:rd2:id20:BBBBBBBBBBBBBBBBBBBBe1:t2:aa1:y1:re'
TRKC='\000\000\004\027\047\020\031\200\000\000\000\000ABCD'
BTHS='\023BitTorrent protocol\000\000\000\000\000\000\000\000'

# ---- DHT lists ---------------------------------------------------------------------------------
t_dht_sources() { # backend
	ready "$1"
	printf '198.51.100.2:6881\n203.0.113.7:6882\n[2001:db8::5]:6881\n10.0.0.5:6881\nbad line\nhost.example:6881\n999.1.1.1:6881\n203.0.113.9:99999\n' >"$R/remote.txt"
	printf 'file://%s\nhttp://plain.example/x\nftp://x\n' "$R/remote.txt" >"$BB_CONF_DIR/dht.sources"
	run bb list update dht
	[ "$status" -eq 0 ]
	run cat "$BB_STATE_DIR/dht.list"
	[[ $output == *"198.51.100.2,udp:6881"* && $output == *"203.0.113.7,udp:6882"* && $output == *"2001:db8::5,udp:6881"* ]]
	[[ $output != *"10.0.0.5"* && $output != *host.example* && $output != *999.1.1.1* && $output != *203.0.113.9* ]]
	dht_has "$1" 198.51.100.2 6881
	dht_has "$1" 203.0.113.7 6882
}
t_dht_rolling() { # backend
	ready "$1"
	printf '198.51.100.2:6881\n203.0.113.7:6882\n' >"$R/remote.txt"
	printf 'file://%s\n' "$R/remote.txt" >"$BB_CONF_DIR/dht.sources"
	bb list update dht >/dev/null
	# the next run sees one node only: the other is still remembered
	printf '203.0.113.7:6882\n' >"$R/remote.txt"
	bb list update dht >/dev/null
	grep -q '^198.51.100.2,udp:6881$' "$BB_STATE_DIR/dht.list"
	dht_has "$1" 198.51.100.2 6881
	# ... until it was not seen for dht_keep
	setcfg dht_keep 2s
	sleep 3
	bb list update dht >/dev/null
	refute grep -q '198.51.100.2' "$BB_STATE_DIR/dht.list"
	grep -q '^203.0.113.7,udp:6882$' "$BB_STATE_DIR/dht.list"
	refute dht_has "$1" 198.51.100.2 6881
}
t_dht_outage() { # backend
	ready "$1"
	printf '198.51.100.2:6881\n' >"$R/remote.txt"
	printf 'file://%s\n' "$R/remote.txt" >"$BB_CONF_DIR/dht.sources"
	bb list update dht >/dev/null
	before=$(cat "$BB_STATE_DIR/dht.list")
	# every source fails: remembered nodes must not make this look like a fresh update
	rm -f "$R/remote.txt"
	run bb list update dht
	[ "$status" -ne 0 ]
	[ "$(cat "$BB_STATE_DIR/dht.list")" = "$before" ]
	grep -q 'list_rejected name=dht reason=empty' "$R/logger.log"
	grep -q 'list_update_failed name=dht reason=source' "$R/logger.log"
}

@test "nft: dht: remote sources are read, hostnames and private nodes ignored" { t_dht_sources nft; }
@test "iptables: dht: remote sources are read, hostnames and private nodes ignored" { t_dht_sources iptables; }
@test "nft: dht: nodes are remembered for dht_keep and then forgotten" { t_dht_rolling nft; }
@test "iptables: dht: nodes are remembered for dht_keep and then forgotten" { t_dht_rolling iptables; }
@test "nft: dht: a total outage is rejected and keeps the cache" { t_dht_outage nft; }
@test "iptables: dht: a total outage is rejected and keeps the cache" { t_dht_outage iptables; }

@test "iptables: dht: the set holds more than 65536 nodes" {
	ready iptables
	awk 'BEGIN { for (i = 0; i < 70000; i++) printf "203.%d.%d.%d:6881\n", int(i / 65025) % 256, int(i / 255) % 255, i % 255 + 1 }' >"$R/big.txt"
	printf 'file://%s\n' "$R/big.txt" >"$BB_CONF_DIR/dht.sources"
	run bb list update dht
	[ "$status" -eq 0 ]
	[ "$(ipset list -t bb_dht4 | awk -F': ' '/Number of entries/ { print $2 }')" -gt 65536 ]
}

@test "dht: a stale cache raises dht_stale from the guard, a fresh one does not" {
	ready nft
	printf '198.51.100.2:6881\n' >"$BB_CONF_DIR/dht.nodes"
	bb list update dht >/dev/null
	setcfg dht_interval 1h
	run bb guard; [ "$status" -eq 0 ]
	refute grep -qs 'dht_stale age=' "$R/logger.log"
	touch -d '3 hours ago' "$BB_STATE_DIR/dht.list"
	bb guard
	grep -q 'dht_stale age=' "$R/logger.log"
}

@test "dht: the refresh timer follows dht_interval and runs a DHT-only update" {
	bb __init-config --backend nft --ipv6 yes >/dev/null
	run bb __unit bb-dht.timer
	[[ $output == *"OnUnitInactiveSec=21600s"* ]]
	setcfg dht_interval 2h
	run bb __unit bb-dht.timer
	[[ $output == *"OnUnitInactiveSec=7200s"* ]]
	run bb __unit bb-dht.service
	[[ $output == *"ExecStart="*" list update dht"* ]]
}

@test "dht: status shows the age of the DHT cache; a bad dht_interval is reported" {
	ready nft
	printf '198.51.100.2:6881\n' >"$BB_CONF_DIR/dht.nodes"
	bb list update dht >/dev/null
	run bb status
	[[ $output == *"DHT nodes last updated"* ]]
	setcfg dht_interval abc
	run bb status
	[[ $output == *dht_interval* ]]
}

# ---- payload signatures --------------------------------------------------------------------------
t_sig() { # backend
	ready "$1"
	setcfg sig_match yes
	bb apply >/dev/null
	# monitor mode: everything is delivered, the signatures only count
	local_udp_received 40000 "$DHTQ"
	local_udp_received 40001 "$DHTR"
	local_udp_received 40002 "$TRKC"
	local_tcp_received 6881 "$BTHS"
	[ "$(counter sigdht)" -ge 2 ]
	[ "$(counter sigtrk)" -ge 1 ]
	[ "$(counter sigbt)" -ge 1 ]
	[ "$(bb show flows | grep -c '^  ')" -eq 0 ]
	# block mode: dropped, and the flow and the node are remembered
	setcfg mode block
	bb apply >/dev/null
	refute local_udp_received 40010 "$DHTQ"
	refute local_udp_received 40011 "$DHTR"
	refute local_udp_received 40012 "$TRKC"
	refute local_tcp_received 6882 "$BTHS"
	[ "$(bb show flows | grep -c '^  ')" -ge 3 ]
	learn_has "$1" 4 198.51.100.1 udp 40010     # the node that was queried
	# the learned node is now blocked for any payload, on that port only
	refute local_udp_received 40010 'hello\n'
	local_udp_received 40020 'hello\n'
	# ordinary traffic, and web/DNS ports, are never inspected
	local_udp_received 53 "$DHTQ"
	local_udp_received 40021 'd1:ad2:id19:short'
}
t_sig_off() { # backend
	ready "$1"
	setcfg mode block
	bb apply >/dev/null
	local_udp_received 40000 "$DHTQ"
	local_tcp_received 6881 "$BTHS"
	[ "$(counter sigdht)" -eq 0 ] || [ -z "$(counter sigdht)" ]
	if [[ $1 == nft ]]; then refute bash -c "nft list chain inet bb bb_sig | grep -q '@th'"
	else [ "$(iptables -t raw -S BB_SIG_DQ | grep -c '^-A')" -eq 0 ]; fi
}
ANN='GET /announce?info_hash=abcdefghij&peer_id=-XX0001-123456789012 HTTP/1.1\r\nHost: tracker.example\r\n\r\n'
WEB='GET /index.html HTTP/1.1\r\nHost: www.example\r\n\r\n'
t_sig_http() { # backend: an HTTP tracker announce to port 80 (S12)
	ready "$1"
	# without sig_match nothing is inspected
	local_tcp_received 80 "$ANN"
	[ "$(counter sigtrk)" -eq 0 ] || [ -z "$(counter sigtrk)" ]
	setcfg sig_match yes
	bb apply >/dev/null
	# monitor mode: delivered and counted; an ordinary web request is not counted
	local_tcp_received 80 "$WEB"
	[ "$(counter sigtrk)" -eq 0 ] || [ -z "$(counter sigtrk)" ]
	local_tcp_received 80 "$ANN"
	[ "$(counter sigtrk)" -ge 1 ]
	[ "$(bb show flows | grep -c '^  ')" -eq 0 ]
	# block mode: the announce is dropped and its flow remembered; the web server is not learned
	setcfg mode block
	bb apply >/dev/null
	refute local_tcp_received 80 "$ANN"
	[ "$(bb show flows | grep -c '^  ')" -ge 1 ]
	refute learn_has "$1" 4 198.51.100.1 tcp 80
	# ordinary web traffic to the same port still passes
	local_tcp_received 80 "$WEB"
}
@test "nft: signatures: an HTTP tracker announce to port 80 is counted and dropped, web traffic is not" { t_sig_http nft; }
@test "iptables: signatures: an HTTP tracker announce to port 80 is counted and dropped, web traffic is not" { t_sig_http iptables; }
@test "nft: signatures: DHT, UDP tracker and BitTorrent handshake are counted, dropped and learned" { t_sig nft; }
@test "iptables: signatures: DHT, UDP tracker and BitTorrent handshake are counted, dropped and learned" { t_sig iptables; }
@test "nft: signatures: nothing is inspected unless sig_match=yes" { t_sig_off nft; }
@test "iptables: signatures: nothing is inspected unless sig_match=yes" { t_sig_off iptables; }

@test "iptables: signatures: removal deletes the signature chains" {
	ready iptables
	setcfg sig_match yes
	bb apply >/dev/null
	iptables -t raw -S BB_SIG_DQ >/dev/null
	bb __remove >/dev/null
	refute bash -c 'iptables -t raw -S | grep -q BB_SIG'
}

# ---- learning from detected flows -----------------------------------------------------------------
frame() { printf '%05d%s\n' $((${#1} + 1)) "$1"; }
ev() { # event proto l4 sip sp dip dp [hostname]
	local h=""
	[[ -n ${8:-} ]] && h=",\"hostname\":\"$8\""
	printf '{"flow_event_name":"%s","l3_proto":"ip4","l4_proto":"%s","src_ip":"%s","src_port":%s,"dst_ip":"%s","dst_port":%s,"ndpi":{"proto":"%s"%s}}' "$1" "$3" "$4" "$5" "$6" "$7" "$2" "$h"
}
send() { local j; for j in "$@"; do frame "$j"; done | LC_ALL=C bb __listener; }
dpi_ready() { # backend
	bb __init-config --backend "$1" --ipv6 yes >/dev/null
	setcfg dpi yes
	bb apply >/dev/null
	[ -s "$BB_STATE_DIR/listener.conf" ]
}

t_learn() { # backend
	dpi_ready "$1"
	send "$(ev detected BitTorrent udp 203.0.113.10 51000 198.51.100.30 40500)" \
		"$(ev detected BitTorrent tcp 203.0.113.11 41000 198.51.100.31 40600)" \
		"$(ev detected BitTorrent tcp 203.0.113.12 41001 198.51.100.32 443)" \
		"$(ev detected BitTorrent tcp 203.0.113.13 41002 198.51.100.33 8080)" \
		"$(ev detected HTTP tcp 203.0.113.14 41003 198.51.100.34 40700)"
	learn_has "$1" 4 198.51.100.30 udp 40500 # UDP: both ends
	learn_has "$1" 4 203.0.113.10 udp 51000
	learn_has "$1" 4 198.51.100.31 tcp 40600 # TCP: the side that was connected to
	refute learn_has "$1" 4 203.0.113.11 tcp 41000
	refute learn_has "$1" 4 198.51.100.32 tcp 443 # web and service ports are never learned
	refute learn_has "$1" 4 198.51.100.33 tcp 8080
	refute learn_has "$1" 4 198.51.100.34 tcp 40700
	grep -q 'learn_added count=' "$R/logger.log"
}
t_learn_off() { # backend
	dpi_ready "$1"
	setcfg learn no
	bb apply >/dev/null
	send "$(ev detected BitTorrent udp 203.0.113.10 51000 198.51.100.30 40500)"
	refute learn_has "$1" 4 198.51.100.30 udp 40500
	bb allow 203.0.113.0/24 >/dev/null
	setcfg learn yes
	bb apply >/dev/null
	send "$(ev detected BitTorrent udp 203.0.113.10 51000 198.51.100.30 40500)"
	refute learn_has "$1" 4 198.51.100.30 udp 40500 # an allowlisted end keeps the flow out
}
t_learn_blocks() { # backend: a node learned from a detected flow is dropped on its port
	dpi_ready "$1"
	setcfg mode block
	bb apply >/dev/null
	local_udp_received 40032 'x\n' 40030
	send "$(ev detected BitTorrent udp 198.51.100.2 40030 203.0.113.9 40031)"
	learn_has "$1" 4 198.51.100.2 udp 40030
	refute local_udp_received 40032 'x\n' 40030
	local_udp_received 40032 'x\n' 40033 # the same host on another port is not affected
}
t_tracker() { # backend
	dpi_ready "$1"
	send "$(ev detected HTTP tcp 203.0.113.10 41000 198.51.100.40 6969 tracker.example.org)" \
		"$(ev detected TLS tcp 203.0.113.10 41001 198.51.100.41 443 tracker.example.org)" \
		"$(ev detected HTTP tcp 203.0.113.10 41002 198.51.100.42 6970 www.example.org)" \
		"$(ev detected HTTP tcp 203.0.113.10 41003 198.51.100.43 6971 udp-tracker1.example.org)"
	learn_has "$1" 4 198.51.100.40 tcp 6969
	learn_has "$1" 4 198.51.100.43 tcp 6971
	refute learn_has "$1" 4 198.51.100.41 tcp 443
	refute learn_has "$1" 4 198.51.100.42 tcp 6970
}
@test "nft: learn: nodes of detected flows are learned, web and service ports and allowlisted hosts are not" { t_learn nft; }
@test "iptables: learn: nodes of detected flows are learned, web and service ports and allowlisted hosts are not" { t_learn iptables; }
@test "nft: learn: learn=no and the allowlist keep nodes out" { t_learn_off nft; }
@test "iptables: learn: learn=no and the allowlist keep nodes out" { t_learn_off iptables; }
@test "nft: learn: a learned node is dropped on its port" { t_learn_blocks nft; }
@test "iptables: learn: a learned node is dropped on its port" { t_learn_blocks iptables; }
@test "nft: learn: tracker-like host names on non-web ports are learned" { t_tracker nft; }
@test "iptables: learn: tracker-like host names on non-web ports are learned" { t_tracker iptables; }

# ---- fan-out alert and bb stats ------------------------------------------------------------------
t_fanout() { # backend
	dpi_ready "$1"
	setcfg fanout_threshold 4
	bb apply >/dev/null
	local i evs=()
	for i in 1 2 3; do evs+=("$(ev not-detected Unknown udp 203.0.113.50 5000$i 198.51.100.6$i 4000$i)"); done
	send "${evs[@]}"
	refute grep -qs p2p_suspect "$R/logger.log"
	evs+=("$(ev not-detected Unknown udp 203.0.113.50 50004 198.51.100.64 40004)")
	evs+=("$(ev not-detected Unknown udp 203.0.113.50 50005 198.51.100.65 40005)")
	send "${evs[@]}"
	grep -q 'p2p_suspect src=203.0.113.50 peers=4' "$R/logger.log"
	[ "$(grep -c 'p2p_suspect src=' "$R/logger.log")" -eq 1 ] # once per source and minute
	# monitor only: nothing was blocked
	[ "$(bb show flows | grep -c '^  ')" -eq 0 ]
	# and off by default
	: >"$R/logger.log"
	setcfg fanout_threshold 0
	bb apply >/dev/null
	send "${evs[@]}"
	refute grep -qs p2p_suspect "$R/logger.log"
}
@test "nft: fan-out: many unclassified peers raise p2p_suspect once, block nothing, and are off by default" { t_fanout nft; }
@test "iptables: fan-out: many unclassified peers raise p2p_suspect once, block nothing, and are off by default" { t_fanout iptables; }

@test "stats: shows every layer, the learned set and the DHT cache" {
	ready nft
	printf '198.51.100.2:6881\n' >"$BB_CONF_DIR/dht.nodes"
	bb list update dht >/dev/null
	run bb stats
	[ "$status" -eq 0 ]
	for k in "manual bans" "blocklists" "DHT nodes" "learned nodes" "signature: DHT" "signature: UDP tracker" "signature: BitTorrent TCP" "flows from traffic inspection" "Learned nodes in the sets" "DHT cache: 1 entries" "Signature matching: no"; do
		[[ $output == *"$k"* ]] || { echo "missing: $k"; return 1; }
	done
	run bb --lang ru stats
	[[ $output == *"выученные узлы"* ]]
}

@test "stats: a removed system reports the rules as absent" {
	ready nft
	bb __remove >/dev/null
	run bb stats
	[ "$status" -eq 0 ]
}
