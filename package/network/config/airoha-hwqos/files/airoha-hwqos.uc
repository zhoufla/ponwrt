#!/usr/bin/ucode
// SPDX-License-Identifier: GPL-2.0-only

import * as fs from 'fs';
import { cursor } from 'uci';

const STATE = '/var/run/airoha-hwqos.json';
const NFT_FILE = '/tmp/etc/airoha-hwqos.nft';
const DSCP_QID_PATH = '/sys/kernel/debug/ppe/dscp_qid';
const PON_DATAPATH = '/sys/kernel/debug/airoha-xpon-pon0/datapath';
const MANAGED_DEVS = [ 'pon0', 'eth0' ];
const DEFAULT_QDISCS = [ 'noqueue', 'mq', 'pfifo_fast', 'fq_codel' ];
const ETS_MIN_QUANTUM = 256;		/* net/sched/sch_ets.c clamp lower bound */
const ETS_MAX_QUANTUM = 1048576;	/* 1 << 20, upper bound */

const CLASS_MAP = {
	cs0: 0,  cs1: 8,  cs2: 16, cs3: 24,
	cs4: 32, cs5: 40, cs6: 48, cs7: 56,
	af11: 10, af12: 12, af13: 14,
	af21: 18, af22: 20, af23: 22,
	af31: 26, af32: 28, af33: 30,
	af41: 34, af42: 36, af43: 38,
	ef: 46, va: 44, le: 1
};

/* Mirrors airoha_ppe_reset_dscp_qid() in 942-net-airoha-ppe-configurable-
 * dscp-qid-map.patch. Everything not listed maps to QID 1.
 */
const QID_UNKNOWN = 1;
const DEFAULT_QID_DSCP = [ 1, 8, 10, 12, 14, 16, 18, 20, 22, 24, 26, 28,
			   30, 32, 34, 36, 38, 40, 44, 46, 48, 56 ];
const DEFAULT_QID_VALUE = [ 0, 0, 2, 2, 2, 2, 3, 3, 3, 4, 4, 4,
			    4, 5, 5, 5, 5, 6, 7, 7, 7, 7 ];

function read_json(path) {
	try { return json(fs.readfile(path) || '{}'); }
	catch (e) { return {}; }
}

function quote(value) {
	return "'" + replace('' + value, "'", "'\\''") + "'";
}

function command(args) {
	let pipe = fs.popen(join(' ', map(args, quote)) + ' 2>&1', 'r');
	if (!pipe)
		return { ok: false, output: 'command-unavailable' };
	let output = trim(pipe.read('all') || '');
	return { ok: pipe.close() == 0, output };
}

function log_msg(msg) {
	command([ 'logger', '-t', 'airoha-hwqos', msg ]);
}

function is_enabled(value) {
	return index([ '1', 'true', 'yes', 'on' ], '' + (value ?? '')) >= 0;
}

function parse_int(value, fallback, low, high) {
	if (value == null || value === '')
		return fallback;
	let s = '' + value;
	if (!match(s, /^[0-9]+$/))
		return null;
	let n = int(s);
	return (n >= low && n <= high) ? n : null;
}

function class_to_dscp(value) {
	if (value == null || value === '')
		return null;
	let s = lc(trim('' + value));
	if (exists(CLASS_MAP, s))
		return CLASS_MAP[s];
	if (match(s, /^[0-9]+$/)) {
		let n = int(s);
		if (n >= 0 && n <= 63)
			return n;
	}
	return null;
}

/* Build the effective DSCP -> QID table: kernel defaults overlaid with the
 * UCI `config dscp` sections. The same table drives the PPE debugfs map and
 * the nft `meta priority set` statements, so both paths agree.
 */
function build_qid_table(uci) {
	let table = [];

	for (let i = 0; i < 64; i++)
		push(table, QID_UNKNOWN);

	for (let i = 0; i < length(DEFAULT_QID_DSCP); i++)
		table[DEFAULT_QID_DSCP[i]] = DEFAULT_QID_VALUE[i];

	let overrides = 0;
	if (uci != null) {
		uci.foreach('airoha-hwqos', 'dscp', (sec) => {
			let dscp = class_to_dscp(sec.dscp);
			let qid = parse_int(sec.qid, null, 0, 7);
			if (dscp != null && qid != null) {
				table[dscp] = qid;
				overrides++;
			}
		});
	}

	return { table, overrides };
}

function detect_pon_channel() {
	let txt = fs.readfile(PON_DATAPATH);
	if (!txt)
		return { channel: 1, detected: false, high_channel: null };

	let best_ch = 1;
	let best_pkts = 0;
	let found = false;
	let high_ch = null;

	for (let line in split(txt, '\n')) {
		let m = match(line, /^channel_([0-9]+)_tx_packets:\s*([0-9]+)/);
		if (!m)
			continue;
		let ch = int(m[1]);
		let pkts = int(m[2]);
		if (pkts > best_pkts || (!found && pkts > 0)) {
			best_ch = ch;
			best_pkts = pkts;
			found = true;
		}
	}

	if (found && best_ch > 3) {
		high_ch = best_ch;
		best_ch = best_ch % 4;
	}

	return { channel: best_ch, detected: found, high_channel: high_ch };
}

function root_qdisc(dev) {
	let res = command([ 'tc', 'qdisc', 'show', 'dev', dev ]);
	if (!res.ok)
		return null;
	for (let line in split(res.output, '\n')) {
		let fields = split(trim(line), /\s+/);
		if (fields[0] != 'qdisc')
			continue;
		if (index(fields, 'root') >= 0)
			return { kind: fields[1], handle: fields[2] };
	}
	return null;
}

function remove_port_qdisc(dev, owned_record) {
	if (!fs.access('/sys/class/net/' + dev))
		return null;
	let root = root_qdisc(dev);
	if (!root)
		return null;
	if (root.kind == 'htb' && root.handle == '1:') {
		if (owned_record == null)
			return 'ownership-conflict';
		let res = command([ 'tc', 'qdisc', 'del', 'dev', dev, 'root', 'handle', '1:' ]);
		return res.ok ? null : 'remove-failed';
	}
	return null;
}

function apply_dscp_map(qid_table) {
	if (!fs.access(DSCP_QID_PATH))
		return { applied: false, reason: 'dscp-qid-unavailable' };

	if (fs.writefile(DSCP_QID_PATH, 'reset\n') == null)
		return { applied: false, reason: 'dscp-qid-write-failed' };

	/* Push the whole 64 entry table so the kernel state and the nft map
	 * can never disagree.
	 */
	let pairs = [];
	for (let dscp = 0; dscp < 64; dscp++)
		push(pairs, sprintf('%d:%d', dscp, qid_table[dscp]));

	if (fs.writefile(DSCP_QID_PATH, join(' ', pairs) + '\n') == null)
		return { applied: false, reason: 'dscp-qid-write-failed' };

	return { applied: true };
}

function build_ets_args(dev, minor_hex, sched_mode, nstrict, wrr_weights) {
	let mode = lc(trim('' + (sched_mode || 'hybrid')));
	let strict_n = 4;

	if (mode == 'strict') {
		strict_n = 8;
	} else if (mode == 'wrr') {
		strict_n = 0;
	} else {
		strict_n = parse_int(nstrict, 4, 0, 8);
		if (strict_n == null)
			strict_n = 4;
		if (strict_n == 7)
			strict_n = 6;
	}

	let wrr_n = 8 - strict_n;
	let priomap = [];
	for (let i = 0; i < wrr_n; i++)
		push(priomap, '' + (strict_n + i));
	for (let i = strict_n - 1; i >= 0; i--)
		push(priomap, '' + i);

	let args = [ 'tc', 'qdisc', 'replace', 'dev', dev, 'parent', '1:' + minor_hex,
		     'handle', '10:', 'ets', 'bands', '8' ];

	if (strict_n > 0) {
		push(args, 'strict');
		push(args, '' + strict_n);
	}

	if (wrr_n > 0) {
		let raw = split(trim(replace('' + (wrr_weights || ''), ',', ' ')), /\s+/);
		let weights = [], minw = 0, maxw = 0;

		for (let i = 0; i < wrr_n; i++) {
			let w = parse_int(raw[i], (i + 1) * 10, 1, 65535);
			push(weights, w ?? ((i + 1) * 10));
		}

		/* sch_ets clamps every quantum into [ETS_MIN_QUANTUM, 1 << 20],
		 * so passing bare percentages (e.g. 10 20 30 40) collapses to an
		 * equal split at 256. Scale the whole ratio up instead: the kernel
		 * normalises quanta into 0..100 weights for the QDMA registers.
		 */
		for (let i = 0; i < length(weights); i++) {
			if (i == 0 || weights[i] < minw) minw = weights[i];
			if (weights[i] > maxw) maxw = weights[i];
		}

		let scale = 1;
		if (minw < ETS_MIN_QUANTUM) {
			scale = int((ETS_MIN_QUANTUM + minw - 1) / minw);
			while (maxw * scale > ETS_MAX_QUANTUM)
				scale--;
			if (scale < 1)
				scale = 1;
		}

		push(args, 'quanta');
		for (let i = 0; i < length(weights); i++)
			push(args, '' + (weights[i] * scale));
	}

	push(args, 'priomap');
	for (let p in priomap)
		push(args, p);

	return { args, strict_n, wrr_n };
}

function has_our_ets(dev) {
	let res = command([ 'tc', 'qdisc', 'show', 'dev', dev ]);
	if (!res.ok)
		return false;
	for (let line in split(res.output, '\n')) {
		let fields = split(trim(line), /\s+/);
		if (fields[0] == 'qdisc' && fields[1] == 'ets' && fields[2] == '10:')
			return true;
	}
	return false;
}

function port_offloaded(dev) {
	let res = command([ 'tc', 'qdisc', 'show', 'dev', dev ]);
	if (!res.ok)
		return false;

	let htb = false, ets = false;
	for (let line in split(res.output, '\n')) {
		let f = split(trim(line), /\s+/);
		if (f[0] != 'qdisc')
			continue;
		if (f[1] == 'htb' && index(f, 'offloaded') >= 0)
			htb = true;
		if (f[1] == 'ets' && index(f, 'offloaded') >= 0)
			ets = true;
	}

	return htb && ets;
}

function apply_port(sec, previous_owned, pon_info) {
	let dev = trim('' + (sec.device || ''));
	if (index(MANAGED_DEVS, dev) < 0)
		return { ok: false, error: 'unsupported-device', device: dev };

	if (!fs.access('/sys/class/net/' + dev))
		return { ok: false, error: 'device-missing', device: dev };

	let rate = parse_int(sec.rate, null, 64, 10000000);
	let quantum = parse_int(sec.quantum, 1514, 512, 65535);
	if (rate == null || quantum == null)
		return { ok: false, error: 'invalid-rate-or-quantum', device: dev };

	let channel = null;
	if (dev == 'pon0' && (sec.channel == null || sec.channel == '' || sec.channel == 'auto')) {
		channel = pon_info.channel;
		if (pon_info.high_channel != null)
			log_msg(sprintf('pon0 active channel %d exceeds QDMA 0..3 range, folded to %d',
					pon_info.high_channel, channel));
	} else if (sec.channel == 'auto') {
		/* eth0 egress channel is the DSA port index of the LAN port that
		 * carries the traffic (lan3 -> 3); it cannot be auto-detected from
		 * the datapath counters, so require an explicit value.
		 */
		return { ok: false, error: 'channel-required', device: dev };
	} else {
		channel = parse_int(sec.channel, 1, 0, 3);
	}
	if (channel == null)
		return { ok: false, error: 'invalid-channel', device: dev };

	let root = root_qdisc(dev);
	let prev = previous_owned[dev];
	if (root && !(root.kind == 'htb' && root.handle == '1:') && index(DEFAULT_QDISCS, root.kind) < 0)
		return { ok: false, error: 'qdisc-conflict', device: dev };

	if (root && root.kind == 'htb' && root.handle == '1:') {
		/* Recover from a previous run that died halfway: the ETS handle
		 * below is our own convention, so it doubles as an ownership mark
		 * even when the state file lost the record.
		 */
		if (prev == null && !has_our_ets(dev))
			return { ok: false, error: 'ownership-conflict', device: dev };
		/* A populated classful qdisc cannot be replaced in place, so tear
		 * it down first: this also clears the driver's qos_channel_map bit
		 * and restores real_num_tx_queues.
		 */
		let del_res = command([ 'tc', 'qdisc', 'del', 'dev', dev, 'root', 'handle', '1:' ]);
		if (!del_res.ok)
			return { ok: false, error: 'remove-failed', device: dev, detail: del_res.output };
	}

	let minor = (channel == 0) ? 4 : channel;
	let minor_hex = sprintf('%x', minor);

	let r1 = command([ 'tc', 'qdisc', 'replace', 'dev', dev, 'root', 'handle', '1:',
			   'htb', 'offload', 'default', minor_hex ]);
	if (!r1.ok)
		return { ok: false, error: 'htb-root-failed', device: dev, detail: r1.output };

	let r2 = command([ 'tc', 'class', 'replace', 'dev', dev, 'parent', '1:',
			   'classid', '1:' + minor_hex, 'htb', 'rate', rate + 'kbit',
			   'quantum', '' + quantum ]);
	if (!r2.ok) {
		command([ 'tc', 'qdisc', 'del', 'dev', dev, 'root', 'handle', '1:' ]);
		return { ok: false, error: 'htb-class-failed', device: dev, detail: r2.output };
	}

	let ets = build_ets_args(dev, minor_hex, sec.sched_mode, sec.nstrict, sec.wrr_weights);
	let r3 = command(ets.args);
	if (!r3.ok) {
		command([ 'tc', 'qdisc', 'del', 'dev', dev, 'root', 'handle', '1:' ]);
		return { ok: false, error: 'ets-failed', device: dev, detail: r3.output };
	}

	/* tc accepts the commands even when the driver declines to offload
	 * (sch_ets just returns early if tc_can_offload() is false), which
	 * would leave a silent software fallback. Only trust the result when
	 * both qdiscs report the offloaded flag.
	 */
	if (!port_offloaded(dev)) {
		command([ 'tc', 'qdisc', 'del', 'dev', dev, 'root', 'handle', '1:' ]);
		return { ok: false, error: 'offload-not-active', device: dev };
	}

	return {
		ok: true,
		device: dev,
		channel: channel,
		minor: minor_hex,
		rate: rate,
		quantum: quantum,
		nstrict: ets.strict_n,
		wrr: ets.wrr_n,
		offloaded: true
	};
}

function split_tokens(val) {
	if (val == null)
		return [];
	let list = (type(val) == 'array') ? val : [ '' + val ];
	let out = [];
	for (let item in list) {
		for (let t in split(trim(replace('' + item, ',', ' ')), /\s+/)) {
			if (t != '')
				push(out, t);
		}
	}
	return out;
}

function valid_ip_token(t) {
	return match(t, /^[0-9a-fA-F:.]+(\/[0-9]{1,3})?$/) != null;
}

function valid_port_token(t) {
	if (!match(t, /^[0-9]+(-[0-9]+)?$/))
		return false;
	let parts = split(t, '-');
	let a = int(parts[0]);
	let b = (length(parts) == 2) ? int(parts[1]) : a;
	return a >= 1 && a <= 65535 && b >= a && b <= 65535;
}

function fmt_set(items) {
	return length(items) == 1 ? items[0] : ('{ ' + join(', ', items) + ' }');
}

function emit_rule_lines(lines, sec, qid_table) {
	if (!is_enabled(sec.enabled))
		return;

	let dscp = class_to_dscp(sec.class);
	if (dscp == null)
		return;

	/* Non-offloaded flows pick their QDMA queue from skb->priority, so the
	 * DSCP mark alone only helps PPE-bound traffic. Tag the priority at the
	 * same time: airoha_dev_select_queue() does priority % 8.
	 */
	let prio = qid_table[dscp] ?? QID_UNKNOWN;

	let proto = lc(trim('' + (sec.proto || 'tcpudp')));
	let sips = split_tokens(sec.src_ip);
	let dips = split_tokens(sec.dest_ip);
	let sports = split_tokens(sec.src_port);
	let dports = split_tokens(sec.dest_port);

	for (let a in sips) { if (!valid_ip_token(a)) return; }
	for (let a in dips) { if (!valid_ip_token(a)) return; }
	for (let p in sports) { if (!valid_port_token(p)) return; }
	for (let p in dports) { if (!valid_port_token(p)) return; }

	let name = replace('' + (sec.name || sec['.name'] || 'rule'), '"', "'");

	if (proto == 'icmp') {
		let sip4 = filter(sips, (a) => index(a, ':') < 0);
		let dip4 = filter(dips, (a) => index(a, ':') < 0);
		let sip6 = filter(sips, (a) => index(a, ':') >= 0);
		let dip6 = filter(dips, (a) => index(a, ':') >= 0);

		if (length(sips) == 0 && length(dips) == 0) {
			push(lines, sprintf('\t\tmeta l4proto icmp ip dscp set %d meta priority set 0:%d counter comment "%s"',
					    dscp, prio, name));
			push(lines, sprintf('\t\tmeta l4proto icmpv6 ip6 dscp set %d meta priority set 0:%d counter comment "%s"',
					    dscp, prio, name));
		} else {
			if ((length(sips) == 0 || length(sip4) > 0) && (length(dips) == 0 || length(dip4) > 0)) {
				let cond = 'meta l4proto icmp';
				if (length(sip4) > 0) cond += ' ip saddr ' + fmt_set(sip4);
				if (length(dip4) > 0) cond += ' ip daddr ' + fmt_set(dip4);
				push(lines, sprintf('\t\t%s ip dscp set %d meta priority set 0:%d counter comment "%s"',
						    cond, dscp, prio, name));
			}
			if ((length(sips) == 0 || length(sip6) > 0) && (length(dips) == 0 || length(dip6) > 0)) {
				let cond = 'meta l4proto icmpv6';
				if (length(sip6) > 0) cond += ' ip6 saddr ' + fmt_set(sip6);
				if (length(dip6) > 0) cond += ' ip6 daddr ' + fmt_set(dip6);
				push(lines, sprintf('\t\t%s ip6 dscp set %d meta priority set 0:%d counter comment "%s"',
						    cond, dscp, prio, name));
			}
		}
		return;
	}

	if (length(sips) == 0 && length(dips) == 0 && length(sports) == 0 && length(dports) == 0)
		return;

	let l4_expr = null;
	if (proto == 'tcp')
		l4_expr = 'meta l4proto tcp';
	else if (proto == 'udp')
		l4_expr = 'meta l4proto udp';
	else if (proto == 'tcpudp')
		l4_expr = 'meta l4proto { tcp, udp }';
	else
		return;

	let sip4 = filter(sips, (a) => index(a, ':') < 0);
	let dip4 = filter(dips, (a) => index(a, ':') < 0);
	let sip6 = filter(sips, (a) => index(a, ':') >= 0);
	let dip6 = filter(dips, (a) => index(a, ':') >= 0);

	// Emit both original and mirrored directions so whichever half triggers
	// nft_flow_offload carries the DSCP before entering PPE.
	let dirs = [
		{ sa4: sip4, da4: dip4, sa6: sip6, da6: dip6, sp: sports, dp: dports },
		{ sa4: dip4, da4: sip4, sa6: dip6, da6: sip6, sp: dports, dp: sports }
	];

	for (let fam in [ 'ip', 'ip6' ]) {
		let need_sa = length(sips) > 0;
		let need_da = length(dips) > 0;
		let fam_sa = (fam == 'ip') ? sip4 : sip6;
		let fam_da = (fam == 'ip') ? dip4 : dip6;
		if (need_sa && length(fam_sa) == 0)
			continue;
		if (need_da && length(fam_da) == 0)
			continue;

		for (let d in dirs) {
			let sa = (fam == 'ip') ? d.sa4 : d.sa6;
			let da = (fam == 'ip') ? d.da4 : d.da6;
			let parts = [ l4_expr ];
			if (length(sa) > 0)
				push(parts, fam + ' saddr ' + fmt_set(sa));
			if (length(da) > 0)
				push(parts, fam + ' daddr ' + fmt_set(da));
			if (length(d.sp) > 0)
				push(parts, 'th sport ' + fmt_set(d.sp));
			if (length(d.dp) > 0)
				push(parts, 'th dport ' + fmt_set(d.dp));
			push(lines, sprintf('\t\t%s %s dscp set %d meta priority set 0:%d counter comment "%s"',
					    join(' ', parts), fam, dscp, prio, name));
		}
	}
}

function apply_nft(uci, trust_lan_dscp, qid_table) {
	let elems = [];
	for (let dscp = 0; dscp < 64; dscp++)
		push(elems, sprintf('%d : 0:%d', dscp, qid_table[dscp]));

	let lines = [
		'table inet airoha_hwqos',
		'delete table inet airoha_hwqos',
		'table inet airoha_hwqos {',
		'\tmap qidmap {',
		'\t\ttype dscp : classid',
		'\t\telements = { ' + join(', ', elems) + ' }',
		'\t}',
		'\tchain mark_dscp {',
		'\t\ttype filter hook forward priority -10; policy accept;'
	];

	if (trust_lan_dscp) {
		/* Preserved LAN markings still have to drive skb->priority, else
		 * the non-offloaded half of those flows falls back to QID 0.
		 */
		push(lines, '\t\tip dscp != cs0 meta priority set ip dscp map @qidmap counter return comment "preserve-lan-dscp-v4"');
		push(lines, '\t\tip6 dscp != cs0 meta priority set ip6 dscp map @qidmap counter return comment "preserve-lan-dscp-v6"');
	}

	let rule_count = 0;
	uci.foreach('airoha-hwqos', 'rule', (sec) => {
		let before = length(lines);
		emit_rule_lines(lines, sec, qid_table);
		if (length(lines) > before)
			rule_count++;
	});

	push(lines, '\t}');
	push(lines, '}');

	fs.mkdir('/tmp/etc');
	fs.writefile(NFT_FILE, join('\n', lines) + '\n');
	let res = command([ 'nft', '-f', NFT_FILE ]);
	return { ok: res.ok, rules: rule_count, output: res.output };
}

function clear_nft() {
	command([ 'nft', 'delete', 'table', 'inet', 'airoha_hwqos' ]);
	if (fs.access(NFT_FILE))
		fs.unlink(NFT_FILE);
}

function save_state(state) {
	if (fs.writefile(STATE + '.new', sprintf('%J\n', state)) != null) {
		fs.chmod(STATE + '.new', 0o600);
		fs.rename(STATE + '.new', STATE);
	}
}

function teardown() {
	let state = read_json(STATE);
	let previous = state.owned || {};
	let errors = {};

	clear_nft();
	if (fs.access(DSCP_QID_PATH))
		fs.writefile(DSCP_QID_PATH, 'reset\n');

	for (let dev in MANAGED_DEVS) {
		let err = remove_port_qdisc(dev, previous[dev]);
		if (err)
			errors[dev] = err;
	}

	save_state({
		enabled: false,
		owned: {},
		errors: errors,
		dscp_map: null,
		nft: null
	});
	return length(keys(errors)) == 0 ? 0 : 1;
}

function start() {
	let uci = cursor();
	let g = uci.get_all('airoha-hwqos', 'global') || {};
	if (!is_enabled(g.enabled ?? '1'))
		return teardown();

	let state = read_json(STATE);
	let previous = state.owned || {};
	let owned = {};
	let errors = {};
	let pon_info = detect_pon_channel();

	let qid = build_qid_table(uci);
	let dscp_res = apply_dscp_map(qid.table);
	dscp_res.overrides = qid.overrides;

	let seen_dev = {};
	uci.foreach('airoha-hwqos', 'port', (sec) => {
		let dev = trim('' + (sec.device || ''));
		if (!is_enabled(sec.enabled))
			return;
		if (seen_dev[dev]) {
			errors[dev] = 'duplicate-device';
			return;
		}
		seen_dev[dev] = true;

		let res = apply_port(sec, previous, pon_info);
		if (res.ok)
			owned[dev] = res;
		else
			errors[dev || sec['.name']] = res.error;
	});

	for (let dev in MANAGED_DEVS) {
		if (!seen_dev[dev]) {
			let err = remove_port_qdisc(dev, previous[dev]);
			if (err)
				errors[dev] = err;
		}
	}

	let nft_res = apply_nft(uci, is_enabled(g.trust_lan_dscp ?? '1'), qid.table);
	if (!nft_res.ok)
		errors['nft'] = nft_res.output || 'nft-apply-failed';

	save_state({
		enabled: true,
		pon_channel: pon_info.channel,
		pon_high_channel: pon_info.high_channel,
		owned: owned,
		errors: errors,
		dscp_map: dscp_res,
		nft: nft_res
	});

	return length(keys(errors)) == 0 ? 0 : 1;
}

/* The PON channel can only be detected once there is live traffic in
 * /sys/kernel/debug/airoha-xpon-pon0/datapath, which is usually not the case
 * when the init script runs at boot. Re-check later and re-apply if it moved.
 */
function rescan() {
	let state = read_json(STATE);
	if (!state.enabled)
		return 0;

	let info = detect_pon_channel();
	if (!info.detected)
		return 0;

	if (info.channel == state.pon_channel && info.high_channel == state.pon_high_channel)
		return 0;

	log_msg(sprintf('PON active channel changed from %s to %d, re-applying',
			state.pon_channel ?? 'unknown', info.channel));
	return start();
}

let action = ARGV[0] || 'start';
let rc = 0;

if (action == 'stop')
	rc = teardown();
else if (action == 'rescan')
	rc = rescan();
else
	rc = start();

exit(rc);
