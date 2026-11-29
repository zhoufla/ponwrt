#!/usr/bin/ucode
// SPDX-License-Identifier: GPL-2.0-only

import * as fs from 'fs';
import { cursor } from 'uci';

const STATE = '/var/run/airoha-hwqos.json';
const NFT_FILE = '/tmp/etc/airoha-hwqos.nft';
const DSCP_QID_PATH = '/sys/kernel/debug/ppe/dscp_qid';
const PON_SCHED = '/sys/class/net/pon0/hwqos_sched';
/* Preserve all conntrack-mark bits outside this reserved field. */
const FLOW_MASK = 0x7f000000;
const FLOW_VALID = 0x40000000;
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

/* Only an old running plugin can leave a recorded qdisc behind. */
function cleanup_legacy_qdiscs(previous, errors) {
	let remaining = {};
	for (let dev in [ 'pon0', 'eth0' ]) {
		if (!previous[dev] || !fs.access('/sys/class/net/' + dev))
			continue;
		let res = command([ 'tc', 'qdisc', 'show', 'dev', dev ]);
		if (res.ok && !match(res.output, /(^|\n)qdisc htb 1: root( |\n|$)/))
			continue;
		if (res.ok)
			res = command([ 'tc', 'qdisc', 'del', 'dev', dev, 'root', 'handle', '1:' ]);
		if (!res.ok) {
			errors[dev] = 'legacy-qdisc-cleanup-failed';
			remaining[dev] = previous[dev];
		}
	}
	return remaining;
}

function apply_dscp_map(qid_table) {
	if (!fs.access(DSCP_QID_PATH))
		return { applied: false, reason: 'dscp-qid-unavailable' };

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

function flow_class(dscp) {
	return FLOW_VALID | (dscp << 24);
}

function mark_action(family, dscp, qid, remember) {
	let action = sprintf('%s dscp set %d meta priority set 0:%d', family, dscp, qid);
	if (remember)
		action += sprintf(' ct mark set ct mark & 0x%08x | 0x%08x', 0xffffffff ^ FLOW_MASK,
				  flow_class(dscp));
	return action + ' counter return';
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
			push(lines, sprintf('\t\tmeta l4proto icmp %s comment "%s"',
					    mark_action('ip', dscp, prio, true), name));
			push(lines, sprintf('\t\tmeta l4proto icmpv6 %s comment "%s"',
					    mark_action('ip6', dscp, prio, true), name));
		} else {
			if ((length(sips) == 0 || length(sip4) > 0) && (length(dips) == 0 || length(dip4) > 0)) {
				let cond = 'meta l4proto icmp';
				if (length(sip4) > 0) cond += ' ip saddr ' + fmt_set(sip4);
				if (length(dip4) > 0) cond += ' ip daddr ' + fmt_set(dip4);
				push(lines, sprintf('\t\t%s %s comment "%s"',
						    cond, mark_action('ip', dscp, prio, true), name));
			}
			if ((length(sips) == 0 || length(sip6) > 0) && (length(dips) == 0 || length(dip6) > 0)) {
				let cond = 'meta l4proto icmpv6';
				if (length(sip6) > 0) cond += ' ip6 saddr ' + fmt_set(sip6);
				if (length(dip6) > 0) cond += ' ip6 daddr ' + fmt_set(dip6);
				push(lines, sprintf('\t\t%s %s comment "%s"',
						    cond, mark_action('ip6', dscp, prio, true), name));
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
			push(lines, sprintf('\t\t%s %s comment "%s"',
					    join(' ', parts), mark_action(fam, dscp, prio, true), name));
		}
	}
}

function nft_iface(value) {
	let name = '' + (value ?? '');
	return match(name, /^[A-Za-z0-9_.:-]{1,15}$/) ? name : null;
}

function priority_nft(uci, g, qid) {
	let wan = nft_iface(g.wan_interface);
	if (wan == null) {
		let status = command([ 'ubus', 'call', 'network.interface.wan', 'status' ]);
		if (status.ok) {
			try { wan = nft_iface(json(status.output).l3_device); }
			catch (e) {}
		}
	}
	if (wan == null)
		return { ok: false, output: 'wan-interface-unavailable' };

	let trust = is_enabled(g.trust_lan_dscp ?? '1');
	let trusted = nft_iface(g.trusted_interface ?? 'br-lan');
	if (trust && trusted == null)
		return { ok: false, output: 'invalid-trusted-interface' };
	let source = '' + (g.trusted_ipv4 ?? '');
	if (source != '' && (!valid_ip_token(source) || index(source, ':') >= 0))
		return { ok: false, output: 'invalid-trusted-ipv4' };

	let classes = [];
	for (let dscp = 0; dscp < 64; dscp++)
		push(classes, sprintf('0x%08x : jump restore_%d', flow_class(dscp), dscp));

	let lines = [
		'table inet airoha_hwqos',
		'delete table inet airoha_hwqos',
		'table inet airoha_hwqos {',
		' map flow_restore { type mark : verdict; elements = { ' + join(', ', classes) + ' }; }'
	];
	for (let dscp = 0; dscp < 64; dscp++) {
		push(lines, sprintf(' chain restore_%d {', dscp));
		for (let fam in [ 'ip', 'ip6' ])
			push(lines, '  ' + mark_action(fam, dscp, qid[dscp], false));
		push(lines, ' }');
	}
	push(lines, ' chain new_flow {');

	let rules = 0;
	uci.foreach('airoha-hwqos', 'rule', (sec) => {
		let before = length(lines);
		emit_rule_lines(lines, sec, qid);
		if (length(lines) > before)
			rules++;
	});

	if (trust) {
		let path = sprintf('iifname "%s" oifname "%s"', trusted, wan);
		let families = source == '' ? [ 'ip', 'ip6' ] : [ 'ip' ];
		for (let fam in families) {
			let match_path = path + (source == '' ? '' : ' ip saddr ' + source);
			for (let dscp = 1; dscp < 64; dscp++)
				push(lines, sprintf('  %s %s dscp %d %s', match_path, fam, dscp,
						    mark_action(fam, dscp, qid[dscp], true)));
		}
	}

	for (let fam in [ 'ip', 'ip6' ]) {
		push(lines, sprintf('  oifname "%s" %s', wan, mark_action(fam, 0, qid[0], true)));
		push(lines, '  ' + mark_action(fam, 0, qid[0], false));
	}
	push(lines, ' }');
	push(lines, ' chain route_flow {');
	push(lines, sprintf('  ct mark & 0x%08x vmap @flow_restore', FLOW_MASK));
	push(lines, sprintf('  ct mark & 0x%08x != 0 return', FLOW_VALID));
	push(lines, '  jump new_flow');
	push(lines, ' }');
	push(lines, ' chain mark_dscp { type filter hook forward priority -10; policy accept;');
	push(lines, sprintf('  oifname "%s" jump route_flow', wan));
	push(lines, sprintf('  iifname "%s" jump route_flow', wan));
	push(lines, ' }');
	push(lines, ' chain mark_output { type filter hook output priority -10; policy accept;');
	for (let fam in [ 'ip', 'ip6' ]) {
		let path = sprintf('  oifname "%s" ', wan);
		let icmp = fam == 'ip' ? 'icmp' : 'icmpv6';
		let control = mark_action(fam, 40, qid[40], false);
		push(lines, path + 'meta l4proto { tcp, udp } th dport { 53, 853 } ' + control);
		push(lines, path + 'meta l4proto ' + icmp + ' ' + control);
		push(lines, path + mark_action(fam, 0, qid[0], false));
	}
	push(lines, ' }');
	push(lines, '}');

	fs.mkdir('/tmp/etc');
	fs.writefile(NFT_FILE, join('\n', lines) + '\n');
	let res = command([ 'nft', '-f', NFT_FILE ]);
	return { ok: res.ok, rules, output: res.output, wan };
}

function pon_sched_state() {
	let line = trim(fs.readfile(PON_SCHED) || '');
	let parsed = match(line, /^channel=(-?[0-9]+) mode=(-?[0-9]+) meter=(-?[0-9]+) managed=(-?[0-9]+)( weights=([0-9,]+))?$/);
	if (!parsed)
		return null;
	return { channel: int(parsed[1]), mode: int(parsed[2]), meter: int(parsed[3]),
		 managed: int(parsed[4]), weights: split(parsed[6] || '', ',') };
}

function configure_pon_sched() {
	let before = pon_sched_state();
	if (!before)
		return { ok: false, error: 'standalone-scheduler-unavailable' };
	let programmed = fs.writefile(PON_SCHED, 'hybrid\n');
	let after = pon_sched_state();
	if (!programmed || !after || after.channel < 0 || after.meter != 0 ||
	    after.mode != 4 || after.managed != after.channel ||
	    join(',', after.weights) != '8,38,18,18,18,0,0,0')
		return { ok: false, error: 'standalone-scheduler-not-active', status: after };
	return { ok: true, status: after };
}

function restore_pon_sched() {
	let before = pon_sched_state();
	if (before && before.managed >= 0 && !fs.writefile(PON_SCHED, 'restore\n'))
		return 'standalone-scheduler-restore-failed';
	return null;
}

function save_state(state) {
	if (fs.writefile(STATE + '.new', sprintf('%J\n', state)) != null) {
		fs.chmod(STATE + '.new', 0o600);
		fs.rename(STATE + '.new', STATE);
	}
}

function clear_nft() {
	command([ 'nft', 'delete', 'table', 'inet', 'airoha_hwqos' ]);
	if (fs.access(NFT_FILE))
		fs.unlink(NFT_FILE);
}

function teardown() {
	let state = read_json(STATE);
	let previous = state.owned || {};
	let errors = {};

	let sched_error = restore_pon_sched();
	if (sched_error)
		errors['pon0'] = sched_error;
	clear_nft();
	if (fs.access(DSCP_QID_PATH))
		fs.writefile(DSCP_QID_PATH, 'reset\n');

	let owned = cleanup_legacy_qdiscs(previous, errors);

	save_state({
		enabled: false,
		owned,
		errors: errors,
		dscp_map: null,
		nft: null
	});
	return length(keys(errors)) == 0 ? 0 : 1;
}

function start() {
	let uci = cursor();
	let g = uci.get_all('airoha-hwqos', 'global') || {};
	if (!is_enabled(g.enabled ?? '0'))
		return teardown();

	let previous = read_json(STATE).owned || {};
	let errs = {};
	let qid = build_qid_table(uci);
	let dscp = null, nft = null, scheduler = null;
	let owned = cleanup_legacy_qdiscs(previous, errs);
	let previous_map = null;
	let prior_sched = null;
	if (length(keys(errs)) == 0) {
		prior_sched = pon_sched_state();
		scheduler = configure_pon_sched();
		if (!scheduler.ok)
			errs['pon0'] = scheduler.error;
	}
	if (length(keys(errs)) == 0) {
		previous_map = fs.readfile(DSCP_QID_PATH);
		dscp = apply_dscp_map(qid.table);
		if (!dscp.applied)
			errs['dscp'] = dscp.reason;
	}
	if (length(keys(errs)) == 0) {
		nft = priority_nft(uci, g, qid.table);
		if (!nft.ok)
			errs['nft'] = nft.output || 'nft-apply-failed';
	}
	if (length(keys(errs)) != 0) {
		if (previous_map &&
		    !fs.writefile(DSCP_QID_PATH, replace(trim(previous_map), '\n', ' ') + '\n'))
			errs['dscp_rollback'] = 'dscp-qid-restore-failed';
		if (prior_sched && prior_sched.managed < 0) {
			let error = restore_pon_sched();
			if (error)
				errs['scheduler_rollback'] = error;
		}
	}

	save_state({ enabled: true, owned, errors: errs,
		     dscp_map: dscp, nft, scheduler });
	return length(keys(errs)) == 0 ? 0 : 1;
}

/* Recheck after the PON data bearer has had time to come back. */
function rescan() {
	let state = read_json(STATE);
	if (!state.enabled)
		return 0;
	let live = pon_sched_state();
	if (state.scheduler?.ok && live && live.channel == state.scheduler.status.channel &&
	    live.managed == live.channel && live.meter == 0 && live.mode == 4 &&
	    join(',', live.weights) == '8,38,18,18,18,0,0,0')
		return 0;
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
