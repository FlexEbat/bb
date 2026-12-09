#!/usr/bin/env bats
# Slice 12: threat feeds (collector, parsers, normalizer, reputation engine, whitelist, firewall, scheduler).
load helpers

setup() {
	setup_root; topo_up
	cat >"$R/stubs/logger" <<STUB
#!/bin/sh
echo "\$*" >>"$R/logger.log"
STUB
	# no network in the tests: a download always fails (and must not print the URL's secret)
	cat >"$R/stubs/curl" <<'STUB'
#!/bin/sh
exit 6
STUB
	chmod +x "$R/stubs/"*
	export PATH="$R/stubs:$PATH"
	bb __init-config --backend nft --ipv6 yes >/dev/null
	# the DHT part of an update needs a node that resolves without a network
	printf '198.51.100.9:6881\n' >"$BB_CONF_DIR/dht.nodes"
}
teardown() { teardown_root; }

ready() { # backend
	bb __init-config --backend "$1" --ipv6 yes >/dev/null
	bb apply >/dev/null
}
cache() { cat "$BB_STATE_DIR/lists/$1.list"; }
in_set() { # backend fam address
	if [[ $1 == nft ]]; then nft get element inet bb "list$2" "{ $3 }" >/dev/null 2>&1
	else ipset test "bb_list$2" "$3" >/dev/null 2>&1; fi
}
addlist() { # name file [options]
	local n=$1 f=$2; shift 2
	bb list add "$n" "$f" "$@" >/dev/null
}

# ---- parsers -------------------------------------------------------------------------------------
@test "parser: DShield block.txt (start, end, prefix) becomes networks" {
	printf '#\n# DShield.org Recommended Block List\n#\n# Start\tEnd\tNetmask\tAttacks\tName\tCountry\tEmail\n203.0.113.0\t203.0.113.255\t24\t2606\tEXAMPLE-AS\tBG\tabuse@example.net\n198.51.100.0\t198.51.100.255\t24\t2323\tEXAMPLE2\tNL\tnoc@example.org\n' >"$R/block.txt"
	addlist dshield "$R/block.txt" --format dshield
	bb list update dshield >/dev/null
	[ "$(cache dshield)" = "$(printf '198.51.100.0/24\n203.0.113.0/24')" ]
}

@test "parser: Spamhaus DROP JSON (IPv4 and IPv6, metadata line ignored)" {
	printf '{"cidr":"203.0.113.0/24","sblid":"SBL100001","rir":"ripencc"}\n{"cidr":"198.51.100.0/24","sblid":"SBL100002","rir":"arin"}\n{"type":"metadata","timestamp":1765000000,"size":300,"records":2,"copyright":"(c) 2026 The Spamhaus Project SLU, https://www.spamhaus.org/drop/"}\n' >"$R/drop_v4.json"
	printf '{"cidr":"2001:db8:aa::/48","sblid":"SBL100003","rir":"ripencc"}\n{"type":"metadata","timestamp":1765000000,"size":100,"records":1,"copyright":"(c) 2026 The Spamhaus Project SLU"}\n' >"$R/drop_v6.json"
	addlist sp4 "$R/drop_v4.json" --format spamhaus-json
	addlist sp6 "$R/drop_v6.json" --format spamhaus-json
	bb list update >/dev/null
	[ "$(cache sp4)" = "$(printf '198.51.100.0/24\n203.0.113.0/24')" ]
	[ "$(cache sp6)" = "2001:db8:aa::/48" ]
}

csv_fixture() { # file
	cat >"$1" <<'CSV'
################################################################
# abuse.ch ThreatFox IOCs: recent (example data)
################################################################
# "first_seen_utc", "ioc_id", "ioc_value", "ioc_type", "threat_type", "fk_malware", "malware_alias", "malware_printable", "last_seen_utc", "confidence_level", "reference", "tags", "anonymous", "reporter"
"2026-11-01 10:00:00", "1001", "203.0.113.10:443", "ip:port", "botnet_cc", "win.cobalt_strike", "None", "Cobalt Strike", "", "100", "None", "None", "0", "r1"
"2026-11-01 10:05:00", "1002", "198.51.100.20:8080", "ip:port", "botnet_cc", "win.x", "None", "X", "", "50", "None", "None", "0", "r2"
"2026-11-01 10:06:00", "1003", "evil.example", "domain", "botnet_cc", "win.x", "None", "X", "", "100", "None", "None", "0", "r2"
"2026-11-01 10:07:00", "1004", "http://evil.example/x", "url", "payload_delivery", "win.x", "None", "X", "", "100", "None", "None", "0", "r2"
"2026-11-01 10:08:00", "1005", "[2001:db8::7]:443", "ip:port", "botnet_cc", "win.x", "None", "X", "", "90", "None", "None", "0", "r3"
CSV
}

@test "parser: ThreatFox CSV takes ip:port rows above the confidence limit" {
	csv_fixture "$R/tf.csv"
	addlist tf "$R/tf.csv" --format threatfox-csv
	bb list update tf >/dev/null
	[ "$(cache tf)" = "$(printf '2001:db8::7\n203.0.113.10')" ]
	setcfg threatfox_min_confidence 40
	bb list update tf >/dev/null
	[ "$(cache tf)" = "$(printf '198.51.100.20\n2001:db8::7\n203.0.113.10')" ]
}

@test "parser: ThreatFox export zipped, as it is downloaded" {
	command -v zip >/dev/null || skip "zip is not installed"
	command -v unzip >/dev/null || skip "unzip is not installed"
	csv_fixture "$R/full.csv"
	(cd "$R" && zip -q full.csv.zip full.csv)
	addlist tfz "$R/full.csv.zip" --format threatfox-csv --compress zip
	bb list update tfz >/dev/null
	[ "$(cache tfz)" = "$(printf '2001:db8::7\n203.0.113.10')" ]
}

@test "parser: a feed whose format changed is rejected and the old set stays" {
	printf '203.0.113.0\t203.0.113.255\t24\t2606\tX\tBG\ta@b.c\n' >"$R/block.txt"
	addlist ds "$R/block.txt" --format dshield
	bb list update ds >/dev/null
	printf '<html><body>Rate limit exceeded</body></html>\nsomething else\n' >"$R/block.txt"
	run bb list update ds
	[ "$status" -ne 0 ]
	[ "$(cache ds)" = "203.0.113.0/24" ]
	grep -q 'list_rejected name=ds reason=format' "$R/logger.log"
}

# ---- feeds that may be empty (Feodo Tracker is empty while the botnets are down) -------------------
@test "feed: --allow-empty accepts a feed without entries, even after it had some" {
	printf '# Feodo Tracker blocklist\n# generated: 2026-12-08\n203.0.113.5\n' >"$R/feodo.txt"
	addlist feodo "$R/feodo.txt" --allow-empty --group feodo
	bb list update feodo >/dev/null
	[ "$(cache feodo)" = "203.0.113.5" ]
	printf '# Feodo Tracker blocklist\n# generated: 2026-12-09\n# no active botnet C2 servers\n' >"$R/feodo.txt"
	run bb list update feodo
	[ "$status" -eq 0 ]
	[ ! -s "$BB_STATE_DIR/lists/feodo.list" ]
	refute grep -q 'list_rejected' "$R/logger.log"
	# an empty list without the flag is still refused
	addlist plain "$R/feodo.txt"
	run bb list update plain
	[ "$status" -ne 0 ]
}

@test "feed: --allow-empty does not hide an outage or a changed format" {
	printf '203.0.113.5\n' >"$R/feodo.txt"
	addlist feodo "$R/feodo.txt" --allow-empty
	bb list update feodo >/dev/null
	: >"$R/feodo.txt" # nothing at all: not a feed that is empty, a feed that is down
	run bb list update feodo
	[ "$status" -ne 0 ]
	[ "$(cache feodo)" = "203.0.113.5" ]
	printf '<html>Access denied</html>\n' >"$R/feodo.txt"
	run bb list update feodo
	[ "$status" -ne 0 ]
	[ "$(cache feodo)" = "203.0.113.5" ]
	grep -q 'list_rejected name=feodo reason=format' "$R/logger.log"
}

# ---- reputation engine ---------------------------------------------------------------------------
engine_lists() {
	printf '203.0.113.0/25\n' >"$R/sp.txt"
	printf '203.0.113.0/24\n198.51.100.128/25\n' >"$R/ds.txt"
	printf '203.0.113.200\n198.51.100.130\n' >"$R/et.txt"
	printf '198.51.100.128/26\n' >"$R/mix.txt"
	addlist sp "$R/sp.txt" --weight 10 --group sp
	addlist ds "$R/ds.txt" --weight 6 --group ds
	addlist et "$R/et.txt" --weight 5 --group et
	addlist mix "$R/mix.txt" --weight 4 --group mix
	bb list update >/dev/null
}
verdict() { bb rep "$1" | awk '/verdict/'; }

t_engine() { # backend
	ready "$1"
	engine_lists
	[[ $(verdict 203.0.113.5) == *"blocked"* ]]       # sp 10 + ds 6
	[[ $(verdict 203.0.113.140) == *"below the threshold"* ]] # ds 6
	[[ $(verdict 203.0.113.200) == *"blocked"* ]]     # ds 6 + et 5
	[[ $(verdict 198.51.100.130) == *"blocked"* ]]    # ds 6 + et 5 + mix 4
	[[ $(verdict 198.51.100.140) == *"blocked"* ]]    # ds 6 + mix 4: exactly the threshold
	[[ $(verdict 198.51.100.200) == *"below the threshold"* ]]
	[[ $(verdict 198.51.100.100) == *"not listed"* ]]
	in_set "$1" 4 203.0.113.5
	in_set "$1" 4 203.0.113.200
	in_set "$1" 4 198.51.100.140
	refute in_set "$1" 4 203.0.113.140
	refute in_set "$1" 4 198.51.100.200
	refute in_set "$1" 4 198.51.100.100
	# raising the threshold takes the weak confirmations away, lowering it blocks single sources
	setcfg rep_threshold 12
	bb list update --force >/dev/null
	in_set "$1" 4 203.0.113.5
	refute in_set "$1" 4 198.51.100.140
	setcfg rep_threshold 4
	bb list update --force >/dev/null
	in_set "$1" 4 198.51.100.200
}
@test "nft: reputation: weights add up per group, the threshold decides, the set follows" { t_engine nft; }
@test "iptables: reputation: weights add up per group, the threshold decides, the set follows" { t_engine iptables; }

@test "reputation: lists of one group confirm nothing, a report shows how the score came about" {
	ready nft
	printf '203.0.113.0/24\n' >"$R/a.txt"; printf '203.0.113.0/24\n' >"$R/b.txt"
	addlist a "$R/a.txt" --weight 6 --group same
	addlist b "$R/b.txt" --weight 6 --group same
	bb list update >/dev/null
	run bb rep 203.0.113.9
	[[ $output == *"score 6 (blocked from 10)"* && $output == *"listed in a"* && $output == *"listed in b"* ]]
	[[ $output == *"below the threshold"* ]]
	addlist c "$R/a.txt" --weight 6 --group other
	bb list update c >/dev/null
	run bb rep 203.0.113.9
	[[ $output == *"score 12"* && $output == *"blocked"* ]]
}

t_aggregate() { # backend
	ready "$1"
	printf '203.0.113.0/25\n198.51.100.7\n' >"$R/a.txt"
	printf '203.0.113.128/25\n203.0.113.64/26\n198.51.100.7\n' >"$R/b.txt"
	addlist a "$R/a.txt"; addlist b "$R/b.txt"
	bb list update >/dev/null
	# duplicates, nested and adjacent networks of all lists become one
	if [[ $1 == nft ]]; then
		run nft list set inet bb list4
		[[ $output == *"203.0.113.0/24"* && $output == *"198.51.100.7"* ]]
		[ "$(grep -o -E '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(/[0-9]+)?' <<<"$output" | wc -l)" -eq 2 ]
	else
		run ipset save bb_list4
		[[ $output == *"203.0.113.0/24"* && $output == *"198.51.100.7"* ]]
		[ "$(grep -c '^add ' <<<"$output")" -eq 2 ]
	fi
}
@test "nft: aggregation: duplicates, nested and adjacent networks of all lists collapse" { t_aggregate nft; }
@test "iptables: aggregation: duplicates, nested and adjacent networks of all lists collapse" { t_aggregate iptables; }

# ---- whitelist -----------------------------------------------------------------------------------
t_whitelist() { # backend
	ready "$1"
	printf '203.0.113.0/24\n' >"$R/a.txt"
	addlist a "$R/a.txt"
	bb list update >/dev/null
	in_set "$1" 4 203.0.113.5
	bb allow 203.0.113.5 >/dev/null
	bb list update --force >/dev/null
	refute in_set "$1" 4 203.0.113.5
	in_set "$1" 4 203.0.113.4
	in_set "$1" 4 203.0.113.6
	[[ $(verdict 203.0.113.5) == *"allowlisted"* ]]
}
@test "nft: whitelist: an allowlisted address is cut out of the blocked network" { t_whitelist nft; }
@test "iptables: whitelist: an allowlisted address is cut out of the blocked network" { t_whitelist iptables; }

@test "reputation: IPv6 entries are scored and found inside their prefix" {
	ready nft
	printf '2001:db8:aa::/48\n' >"$R/s6.txt"; printf '2001:db8:bb::/48\n' >"$R/d6.txt"
	addlist s6 "$R/s6.txt" --weight 10 --group sp
	addlist d6 "$R/d6.txt" --weight 6 --group ds
	bb list update >/dev/null
	[[ $(verdict 2001:db8:aa::5) == *"blocked"* ]]
	[[ $(verdict 2001:db8:bb::5) == *"below the threshold"* ]]
	[[ $(verdict 2001:db8:cc::5) == *"not listed"* ]]
	in_set nft 6 2001:db8:aa::/48
	refute in_set nft 6 2001:db8:bb::/48
}

# ---- firewall integration ------------------------------------------------------------------------
t_traffic() { # backend: a source alone is not enough, two independent ones block the peer
	ready "$1"
	setcfg mode block
	bb apply >/dev/null
	printf '198.51.100.0/24\n' >"$R/ds.txt"; printf '198.51.100.2\n' >"$R/et.txt"
	addlist ds "$R/ds.txt" --weight 6 --group ds
	bb list update >/dev/null
	assert_reach 198.51.100.2
	addlist et "$R/et.txt" --weight 5 --group et
	bb list update >/dev/null
	assert_blocked 198.51.100.2
	bb allow 198.51.100.2 >/dev/null
	assert_reach 198.51.100.2
}
@test "nft: firewall: the reputation decides what is dropped; the allowlist wins" { t_traffic nft; }
@test "iptables: firewall: the reputation decides what is dropped; the allowlist wins" { t_traffic iptables; }

# ---- presets and secrets -------------------------------------------------------------------------
@test "presets: all feeds are offered, 'add all' leaves out ThreatFox without a key" {
	run bb list preset
	for p in spamhaus-drop spamhaus-dropv6 dshield feodo et-compromised et-block firehol-level1 firehol-level2 threatfox; do
		[[ $output == *"$p "* ]] || { echo "missing $p"; return 1; }
	done
	bb list preset add all >/dev/null
	for p in spamhaus-drop spamhaus-dropv6 dshield feodo et-compromised et-block firehol-level1 firehol-level2; do
		grep -q "^source='https://" "$BB_CONF_DIR/lists.d/$p.conf"
	done
	[ ! -e "$BB_CONF_DIR/lists.d/threatfox.conf" ]
	grep -q "^format='spamhaus-json'" "$BB_CONF_DIR/lists.d/spamhaus-drop.conf"
	grep -q "^format='dshield'" "$BB_CONF_DIR/lists.d/dshield.conf"
	grep -q "^allow_empty='yes'" "$BB_CONF_DIR/lists.d/feodo.conf"
	grep -q "^source='https://feodotracker.abuse.ch/downloads/ipblocklist_recommended.txt'" "$BB_CONF_DIR/lists.d/feodo.conf"
	grep -q "^group='mix'" "$BB_CONF_DIR/lists.d/et-block.conf"
	grep -q "^group='mix'" "$BB_CONF_DIR/lists.d/firehol-level1.conf"
	grep -q "^refresh='24h'" "$BB_CONF_DIR/lists.d/spamhaus-drop.conf"
	# an existing list is left as the user tuned it
	printf '' >/dev/null
	sed -i "s/^weight='6'/weight='9'/" "$BB_CONF_DIR/lists.d/dshield.conf"
	run bb list preset add dshield
	grep -q "^weight='9'" "$BB_CONF_DIR/lists.d/dshield.conf"
	run bb list preset add nonsense
	[ "$status" -ne 0 ]
}

@test "presets: the ThreatFox key is required, kept private, never shown or logged" {
	run bb list preset add threatfox
	[ "$status" -ne 0 ]
	[[ $output == *"Auth-Key"* ]]
	key=abcdEFGH1234abcdEFGH1234abcdEFGH12
	bb list preset add threatfox --key "$key" >/dev/null
	f=$BB_CONF_DIR/lists.d/threatfox.conf
	grep -q "^source='https://threatfox-api.abuse.ch/v2/files/exports/$key/full.csv.zip'" "$f"
	grep -q "^secret='yes'" "$f"; grep -q "^compress='zip'" "$f"; grep -q "^format='threatfox-csv'" "$f"
	[ "$(stat -c %a "$f")" = 600 ]
	run bb list show
	[[ $output == *threatfox* && $output != *"$key"* && $output == *"<hidden>"* ]]
	run bb list update threatfox          # the stub fails the download
	[ "$status" -ne 0 ]
	[[ $output != *"$key"* ]]
	refute grep -q "$key" "$R/logger.log"
	run bb list preset add threatfox --key 'short'
	[ "$status" -ne 0 ]
}

@test "lists: bad options are refused, good ones are stored" {
	: >"$R/x.txt"
	for bad in "--format csv" "--compress gz" "--weight 0" "--weight 101" "--weight x" "--group Bad_Name" "--refresh soon"; do
		run bb list add x "$R/x.txt" $bad
		[ "$status" -ne 0 ] || { echo "accepted: $bad"; return 1; }
	done
	bb list add x "$R/x.txt" --weight 7 --group g1 --refresh 12h --allow-empty --secret >/dev/null
	f=$BB_CONF_DIR/lists.d/x.conf
	grep -q "^weight='7'" "$f"; grep -q "^group='g1'" "$f"; grep -q "^refresh='12h'" "$f"
	grep -q "^allow_empty='yes'" "$f"; grep -q "^secret='yes'" "$f"
	# the plain form keeps the old three lines only
	bb list add y "$R/x.txt" >/dev/null
	[ "$(wc -l <"$BB_CONF_DIR/lists.d/y.conf")" -eq 3 ]
}

# ---- scheduler -----------------------------------------------------------------------------------
@test "scheduler: a list is not downloaded again before its refresh interval, --force and a name do" {
	printf '203.0.113.5\n' >"$R/a.txt"
	addlist a "$R/a.txt" --refresh 6h
	bb list update >/dev/null
	printf '203.0.113.5\n203.0.113.6\n' >"$R/a.txt"
	run bb list update
	[[ $output == *"not due yet"* ]]
	[ "$(cache a)" = "203.0.113.5" ]
	bb list update --force >/dev/null
	[ "$(cache a | wc -l)" -eq 2 ]
	printf '203.0.113.5\n' >"$R/a.txt"
	bb list update a >/dev/null # a list named explicitly is always updated
	[ "$(cache a)" = "203.0.113.5" ]
}

@test "scheduler: the update timer follows update_schedule, a bad value is reported" {
	run bb __unit bb-update.timer
	[[ $output == *"OnCalendar=daily"* ]]
	setcfg update_schedule '*-*-* 03,15:00:00'
	run bb __unit bb-update.timer
	[[ $output == *"OnCalendar=*-*-* 03,15:00:00"* ]]
	setcfg update_schedule 'daily; rm -rf /'
	run bb status
	[[ $output == *update_schedule* ]]
}

# ---- reporting -----------------------------------------------------------------------------------
@test "stats: the feeds are listed with weight, group and age; the report is translated" {
	ready nft
	engine_lists
	run bb stats
	[[ $output == *"Feeds (blocked from a score of 10"* && $output == *"weight 10"* && $output == *"group ds"* ]]
	run bb --lang ru rep 203.0.113.5
	[[ $output == *"Репутация"* && $output == *"блокируется"* ]]
}
