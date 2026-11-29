'use strict';
'require view';
'require form';
'require uci';
'require rpc';
'require poll';
'require ui';

const callStatus = rpc.declare({
	object: 'luci.airoha-hwqos',
	method: 'status',
	expect: { '': {} }
});

const CLASSES = [
	[ 'ef',   46, _('Voice / Critical real-time (QID 7)') ],
	[ 'va',   44, _('Voice Admit (QID 7)') ],
	[ 'cs6',  48, _('Network Control (QID 7)') ],
	[ 'cs5',  40, _('Signaling / DNS (QID 6)') ],
	[ 'cs4',  32, _('Gaming / Interactive (QID 5)') ],
	[ 'af41', 34, _('Video / Conferencing (QID 5)') ],
	[ 'cs3',  24, _('Interactive Data (QID 4)') ],
	[ 'af31', 26, _('Priority Data (QID 4)') ],
	[ 'af21', 18, _('Low-latency Data (QID 3)') ],
	[ 'cs2',  16, _('OAM / Standard+ (QID 2)') ],
	[ 'af11', 10, _('High-throughput Data (QID 2)') ],
	[ 'cs0',   0, _('Default / Best Effort (QID 1)') ],
	[ 'cs1',   8, _('Scavenger / PCDN Bulk (QID 0)') ],
	[ 'le',    1, _('Lower Effort (QID 0)') ]
];

const CLASS_BY_NAME = Object.fromEntries(CLASSES.map(([ name, dscp ]) => [ name, dscp ]));
const NAME_BY_DSCP = Object.fromEntries(CLASSES.map(([ name, dscp ]) => [ dscp, name.toUpperCase() ]));

function class_dscp(value) {
	if (value == null || value === '')
		return null;
	const lower = String(value).trim().toLowerCase();
	if (lower in CLASS_BY_NAME)
		return CLASS_BY_NAME[lower];
	if (/^[0-9]+$/.test(lower)) {
		const n = Number(lower);
		if (n >= 0 && n <= 63)
			return n;
	}
	return null;
}

function fmt_bytes(b) {
	const v = Number(b || 0);
	if (v >= 1073741824) return '%.2f GiB'.format(v / 1073741824);
	if (v >= 1048576) return '%.2f MiB'.format(v / 1048576);
	if (v >= 1024) return '%.1f KiB'.format(v / 1024);
	return '%d B'.format(v);
}

function updateStatus(summaryNode, portTable, bandTable, nftTable, warningsNode, st) {
	const state = st.state || {};
	const pon = st.pon || {};
	const ppe = st.ppe || {};

	const ratio = pon.hw_ratio || '—';
	const actCh = pon.active_channel != null ? 'T-CONT ' + pon.active_channel : '—';
	const dscpMap = st.dscp_qid_supported ? _('Active') : _('Unavailable');
	const foeOcc = ppe.summary || ppe.bind || '—';

	summaryNode.textContent = '%s: %s  |  %s: %s  |  %s: %s  |  %s: %s'.format(
		_('PPE Offload'), ratio,
		_('Active PON Channel'), actCh,
		_('DSCP->QID Map'), dscpMap,
		_('FOE'), foeOcc
	);

	const portRows = [];
	for (const dev of [ 'pon0', 'eth0' ]) {
		const p = (st.ports || {})[dev];
		if (!p || !p.present) {
			portRows.push([ dev, _('Missing'), '—', '—', '—' ]);
			continue;
		}
		const link = p.carrier
			? (p.speed ? '%s (%d Mbps)'.format(_('Up'), p.speed) : _('Up'))
			: _('Down');
		const htbActive = p.htb != null;
		const etsActive = p.ets != null;
		const hwOffload = !!(p.htb?.offloaded && p.ets?.offloaded);
		const modeStr = etsActive
			? 'ETS (bands=%s, strict=%s)%s'.format(p.ets.bands ?? 8, p.ets.strict ?? 0,
				hwOffload ? '' : ' ' + _('- software fallback!'))
			: _('Not configured');
		const rateStr = htbActive && p.htb_rate
			? '%s%s'.format('%d kbit/s'.format(Math.round(p.htb_rate / 125)),
				p.htb?.offloaded ? ' ' + _('(HW)') : ' ' + _('(SW)'))
			: (htbActive ? _('Active') : _('Disabled'));
		const pktStr = etsActive ? '%s / %s'.format(p.ets.packets ?? 0, p.ets.drops ?? 0) : '—';
		portRows.push([ dev, link, rateStr, modeStr, pktStr ]);
	}
	portTable.update(portRows);

	const bandRows = [];
	for (const dev of [ 'pon0', 'eth0' ]) {
		const p = (st.ports || {})[dev];
		if (!p || !p.ets || !p.bands || !p.bands.length)
			continue;
		const nstrict = Number(p.ets.strict || 0);
		const priomap = p.ets.priomap || [];
		const quanta = p.ets.quanta || [];
		// Map hardware QID (0..7) -> ETS band via priomap
		for (let qid = 7; qid >= 0; qid--) {
			const bandIdx = priomap[qid];
			if (bandIdx == null)
				continue;
			const role = (bandIdx < nstrict) ? _('Strict (SP)') : _('Weighted (WRR)');
			const q = Number(quanta[bandIdx] ?? 0);
			bandRows.push([
				dev,
				'QID %d'.format(qid),
				'band %d'.format(bandIdx),
				role,
				q > 0 ? String(q) : '—'
			]);
		}
	}
	bandTable.update(bandRows);

	const nftRows = (st.nft_rules || []).map((r) => [
		r.comment || _('Unnamed'),
		String(r.packets ?? 0),
		fmt_bytes(r.bytes ?? 0)
	]);
	nftTable.update(nftRows);

	const msgs = [];
	if (!st.dscp_qid_supported)
		msgs.push(E('p', { 'class': 'alert-message warning' },
			_('Kernel debugfs /sys/kernel/debug/ppe/dscp_qid not found; falling back to kernel default mapping.')));
	for (const [ k, v ] of Object.entries(state.errors || {}))
		msgs.push(E('p', { 'class': 'alert-message warning' }, '%s: %s'.format(k, v)));
	warningsNode.replaceChildren(...msgs);
}

return view.extend({
	load: function() {
		return Promise.all([
			callStatus().catch(() => ({})),
			uci.load('airoha-hwqos')
		]);
	},

	render: function([ status ]) {
		const summaryNode = E('div', { 'class': 'alert-message notice', 'style': 'margin-bottom: 1em;' });
		const warningsNode = E('div');

		const portTable = new ui.Table([
			_('Device'), _('Link'), _('Hardware HTB'), _('Scheduler'), _('HW packets (channel) / drops')
		], { id: 'airoha-hwqos-ports' });

		const bandTable = new ui.Table([
			_('Device'), _('Hardware Queue'), _('ETS Band'), _('Type'), _('Quantum')
		], { id: 'airoha-hwqos-bands' });

		const nftTable = new ui.Table([
			_('Marking Rule'), _('Matched Packets'), _('Matched Bytes')
		], { id: 'airoha-hwqos-nft' });

		const liveBox = E('div', { 'class': 'cbi-section' }, [
			E('h3', _('Hardware QoS Status')),
			summaryNode,
			warningsNode,
			E('h4', _('Physical Port Shapers')),
			portTable.render(),
			E('h4', { 'style': 'margin-top: 1em;' }, _('Hardware Queue Map (QDMA ETS)')),
			bandTable.render(),
			E('p', { 'class': 'cbi-value-description' },
				_('The QDMA only reports per-channel counters; the per-queue split above is the programmed scheduler layout, and the channel totals are in the port table.')),
			E('h4', { 'style': 'margin-top: 1em;' }, _('Pre-Offload DSCP Marking Hits')),
			nftTable.render()
		]);

		updateStatus(summaryNode, portTable, bandTable, nftTable, warningsNode, status);
		poll.add(() => callStatus().then((next) =>
			updateStatus(summaryNode, portTable, bandTable, nftTable, warningsNode, next)
		).catch(() => {}), 5);

		const m = new form.Map('airoha-hwqos', _('Airoha Hardware QoS'),
			_('Hardware-offloaded QoS for AN758x: nftables marks DSCP before flow offload, PPE maps DSCP to QID (0..7), and QDMA enforces HTB rate limits and ETS strict/WRR scheduling in hardware. Note: 2.5G lan1 (GDM3) cannot host QDMA HTB while pon0 is active; use pon0 for upload shaping.'));

		let s = m.section(form.NamedSection, 'global', 'global', _('Global Settings'));
		s.anonymous = true;

		let o = s.option(form.Flag, 'enabled', _('Enable Hardware QoS'));
		o.default = '1';
		o.rmempty = false;

		o = s.option(form.Flag, 'trust_lan_dscp', _('Trust LAN DSCP'),
			_('Preserve non-zero DSCP values sent by a downstream router (recommended in double-NAT setups).'));
		o.default = '1';
		o.rmempty = false;

		s = m.section(form.TableSection, 'port', _('Port Shaper & QDMA Scheduler'),
			_('Upload shaping must attach to pon0; eth0 shapes downstream traffic to 1G switch ports (lan2-lan4). Set rate to ~90-95% of actual line speed so queues build inside QDMA instead of the OLT.'));
		s.anonymous = false;

		o = s.option(form.Flag, 'enabled', _('Enable'));
		o.default = '0';
		o.rmempty = false;

		o = s.option(form.ListValue, 'device', _('Device'));
		o.value('pon0', 'pon0 (PON Upload)');
		o.value('eth0', 'eth0 (lan2-lan4 Download)');
		o.rmempty = false;

		o = s.option(form.Value, 'channel', _('QDMA Channel'),
			_('pon0: "auto" follows the active T-CONT. eth0: set the DSA port index of the LAN port carrying the clients (lan2=2, lan3=3, lan4=4); "auto" is not available there.'));
		o.value('auto', _('Auto (active T-CONT)'));
		o.value('0', '0');
		o.value('1', '1');
		o.value('2', '2');
		o.value('3', '3');
		o.default = 'auto';

		o = s.option(form.Value, 'rate', _('Rate (kbit/s)'));
		o.datatype = 'and(uinteger,range(64,10000000))';
		o.rmempty = false;

		o = s.option(form.ListValue, 'sched_mode', _('Schedule Mode'));
		o.value('hybrid', _('Hybrid (SP + WRR)'));
		o.value('strict', _('All Strict Priority (8 SP)'));
		o.value('wrr', _('All Weighted (8 WRR)'));
		o.default = 'hybrid';

		o = s.option(form.ListValue, 'nstrict', _('Strict Queues (Hybrid)'));
		o.value('1', '1 (Q7)');
		o.value('2', '2 (Q6-Q7)');
		o.value('3', '3 (Q5-Q7)');
		o.value('4', '4 (Q4-Q7)');
		o.value('5', '5 (Q3-Q7)');
		o.value('6', '6 (Q2-Q7)');
		o.default = '4';
		o.depends('sched_mode', 'hybrid');

		o = s.option(form.Value, 'wrr_weights', _('WRR Weights (Q0..Qm)'),
			_('Relative share of the weighted queues, low QID first. Example: 10 20 30 40 gives Q0:Q1:Q2:Q3 = 1:2:3:4. Values are scaled internally so the smallest quantum is not clamped by the kernel.'));
		o.default = '10 20 30 40';
		o.depends({ sched_mode: 'hybrid' });
		o.depends({ sched_mode: 'wrr' });

		s = m.section(form.GridSection, 'rule', _('Pre-Offload DSCP Marking Rules'),
			_('Matched on forwarded packets before flowtable offload. Once bound in PPE, subsequent packets stay on hardware without CPU cost.'));
		s.addremove = true;
		s.anonymous = true;
		s.sortable = true;
		s.cloneable = true;

		o = s.option(form.Value, 'name', _('Name'));
		o.placeholder = _('Rule');

		o = s.option(form.Flag, 'enabled', _('Enable'));
		o.default = '1';
		o.editable = true;
		o.rmempty = false;

		o = s.option(form.ListValue, 'proto', _('Protocol'));
		o.value('tcpudp', 'TCP+UDP');
		o.value('tcp', 'TCP');
		o.value('udp', 'UDP');
		o.value('icmp', 'ICMP/ICMPv6');
		o.default = 'udp';

		o = s.option(form.DynamicList, 'src_ip', _('Source IP'));
		o.datatype = 'ipmask';
		o.placeholder = _('any');
		o.modalonly = true;

		o = s.option(form.DynamicList, 'src_port', _('Source Port'));
		o.datatype = 'portrange';
		o.placeholder = _('any');
		o.modalonly = true;

		o = s.option(form.DynamicList, 'dest_ip', _('Destination IP'));
		o.datatype = 'ipmask';
		o.placeholder = _('any');

		o = s.option(form.DynamicList, 'dest_port', _('Destination Port'));
		o.datatype = 'portrange';
		o.placeholder = _('any');

		o = s.option(form.Value, 'class', _('Class / DSCP'));
		CLASSES.forEach(([ name, dscp, desc ]) =>
			o.value(name, '%s (%d) - %s'.format(name.toUpperCase(), dscp, desc)));
		o.rmempty = false;
		o.validate = function(section_id, value) {
			return class_dscp(value) != null ? true : _('Expecting a DSCP class name or 0-63');
		};

		s = m.section(form.TableSection, 'dscp', _('DSCP to Hardware Queue (QID) Map'),
			_('Higher QID means higher priority (QID 7 = highest strict priority, QID 0 = lowest bulk/scavenger).'));
		s.addremove = true;
		s.anonymous = true;

		o = s.option(form.Value, 'dscp', _('DSCP'));
		CLASSES.forEach(([ name, dscp ]) =>
			o.value(String(dscp), '%d (%s)'.format(dscp, name.toUpperCase())));
		o.datatype = 'and(uinteger,range(0,63))';
		o.rmempty = false;
		o.validate = function(section_id, value) {
			const dup = this.section.cfgsections().some((sid) =>
				sid != section_id && value !== '' && this.formvalue(sid) == value);
			return dup ? _('Duplicate DSCP entry') : true;
		};

		o = s.option(form.ListValue, 'qid', _('QDMA QID'));
		for (let q = 7; q >= 0; q--)
			o.value(String(q), 'QID %d%s'.format(q, q == 7 ? ' (' + _('Highest') + ')' : (q == 0 ? ' (' + _('Lowest') + ')' : '')));
		o.rmempty = false;

		return m.render().then((formNode) => E('div', [ liveBox, formNode ]));
	}
});
