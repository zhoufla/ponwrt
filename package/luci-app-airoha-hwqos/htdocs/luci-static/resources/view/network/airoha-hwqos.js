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

function updateStatus(summaryNode, bandTable, nftTable, warningsNode, st) {
	const state = st.state || {};
	const pon = st.pon || {};
	const ppe = st.ppe || {};
	const sched = st.pon_scheduler;

	const ratio = pon.hw_ratio || '—';
	const channel = sched?.channel >= 0 ? sched.channel : pon.active_channel;
	const actCh = channel != null ? 'T-CONT ' + channel : '—';
	const active = sched?.mode === 4 && sched.managed >= 0 && sched.channel === sched.managed && sched.meter === 0;
	const dscpMap = st.dscp_qid_supported ? _('Active') : _('Unavailable');
	const foeOcc = ppe.summary || ppe.bind || '—';

	summaryNode.textContent = '%s: %s  |  %s: %s  |  %s: %s  |  %s: %s  |  %s: %s'.format(
		_('PPE Offload'), ratio,
		_('Active PON Channel'), actCh,
		_('DSCP->QID Map'), dscpMap,
		_('FOE'), foeOcc,
		_('Scheduler'), active ? _('Active') : _('Not configured')
	);

	const bandRows = [];
	if (active) {
		for (let qid = 7; qid >= 0; qid--)
			bandRows.push([ 'QID %d'.format(qid),
				qid >= 5 ? _('Strict (SP)') : _('Weighted (WRR)'),
				qid >= 5 ? '—' : String(sched.weights?.[qid] ?? '—') ]);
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

		const bandTable = new ui.Table([
			_('Hardware Queue'), _('Type'), _('Weight')
		], { id: 'airoha-hwqos-bands' });

		const nftTable = new ui.Table([
			_('Marking Rule'), _('Matched Packets'), _('Matched Bytes')
		], { id: 'airoha-hwqos-nft' });

		const liveBox = E('div', { 'class': 'cbi-section' }, [
			E('h3', _('Hardware QoS Status')),
			summaryNode,
			warningsNode,
			E('h4', { 'style': 'margin-top: 1em;' }, _('Hardware Queue Map (QDMA)')),
			bandTable.render(),
			E('p', { 'class': 'cbi-value-description' },
				_('The table shows the configured queue priorities and weights.')),
			E('h4', { 'style': 'margin-top: 1em;' }, _('Pre-Offload DSCP Marking Hits')),
			nftTable.render()
		]);

		updateStatus(summaryNode, bandTable, nftTable, warningsNode, status);
		poll.add(() => callStatus().then((next) =>
			updateStatus(summaryNode, bandTable, nftTable, warningsNode, next)
		).catch(() => {}), 5);

		const m = new form.Map('airoha-hwqos', _('Airoha Hardware QoS'),
			_('Sets traffic priorities for the PON uplink. Existing offloaded flows keep their class until they reconnect or expire.'));

		let s = m.section(form.NamedSection, 'global', 'global', _('Global Settings'));
		s.anonymous = true;

		let o = s.option(form.Flag, 'enabled', _('Enable Hardware QoS'));
		o.default = '0';
		o.rmempty = false;

		o = s.option(form.Flag, 'trust_lan_dscp', _('Trust LAN DSCP'),
			_('Accept nonzero DSCP from the trusted LAN interface. An optional IPv4 source restricts trust to that source and disables trusted IPv6 marking.'));
		o.default = '1';
		o.rmempty = false;

		o = s.option(form.Value, 'trusted_interface', _('Trusted LAN interface'));
		o.placeholder = 'br-lan';
		o.depends('trust_lan_dscp', '1');

		o = s.option(form.Value, 'trusted_ipv4', _('Trusted IPv4 source'));
		o.datatype = 'ip4addr';
		o.depends('trust_lan_dscp', '1');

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
