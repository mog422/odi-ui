/*
 * The EPON side of the Status tab.
 *
 * The stick is a GPON ONU unless the stock PON_MODE is 2 and the odi-only
 * EPON_MAC_ADDR is set; then it boots as an EPON ONU (1G EPON, odi-oss
 * docs/EPON.md, experimental). On such a boot the GPON state never leaves O1,
 * so the page shows the EPON link in its place: the state oamd is in, where
 * GPON has O1 to O5, and a link check with the stages an EPON line goes
 * through.
 *
 * /api/status carries it in two members, on an EPON boot only (src/status.c,
 * emit_epon): `epon`, lines of the kernel's /proc/odi_epon/status, and
 * `oamd`, lines of what `oamd -s` prints, with what the OLT set as a list.
 * Each value is the string the file holds. Neither carries the MAC address of
 * the link.
 *
 * Everything but the two render functions is pure: eponFacts() reads one
 * status answer, trackEpon() keeps what the check needs between polls, and
 * eponCheck() returns the stages. make check drives them with each case.
 */

import { $, el, reconcile } from './dom.js';

/*
 * The windows of an EPON ONU, 1000BASE-PX20-U (IEEE 802.3, clause 60): mean
 * launch power -1 to +4 dBm, receiver sensitivity -24 dBm, overload -3 dBm.
 *
 * The receive window is advisory. On the one EPON line this was measured on,
 * two sticks read 3 dB less than a power meter on the same fibre (odi-oss
 * docs/EPON.md, "What the module shows, against that meter"): a line that
 * works can read under the window. So a reading outside it is said and drawn,
 * and never counts as a fault (status.js, meter).
 */
const EPON_OPTICS = {
  rx: { name: 'Receive', lo: -30, hi: 0, winLo: -24, winHi: -3, loName: 'sensitivity', hiName: 'overload',
        note: '1000BASE-PX20 receive window', advisory: true,
        foot: '1000BASE-PX20 receive window, −24.0 to −3.0 dBm. As read: on the one EPON line '
          + 'measured, the module showed 3 dB less than a power meter' },
  tx: { name: 'Transmit', lo: -4, hi: 7, winLo: -1, winHi: 4, loName: 'minimum', hiName: 'maximum',
        note: '1000BASE-PX20 launch power' },
};

/* The states of oamd (`state` in `oamd -s`), in the words the page uses. */
const EPON_STATES = {
  inactive: 'Not active', 'no-signal': 'No signal', registering: 'Registering',
  refused: 'Refused', discovery: 'OAM discovery', up: 'Up',
};
/* The four a link climbs through, as O1 to O5 on GPON. */
const LADDER = ['no-signal', 'registering', 'discovery', 'up'];

const STALL_NOT_UP = 4;   /* polls, 15 s apart: a minute without the link up */
const STALL_UP = 8;
const IDLE_FAIL = 3;
const FIBRE_PORT = '2';

const num = (v) => (typeof v === 'string' && /^\s*\d+\s*$/.test(v) ? Number(v) : null);
const flag = (v) => { const n = num(v); return n === null ? null : n !== 0; };
const word = (v) => (typeof v === 'string' && v.trim() ? v.trim() : null);

/*
 * One /api/status answer as the facts of the EPON link, or null on a GPON
 * boot (no `epon` member). A fact the files do not hold is null.
 */
function eponFacts(st) {
  const k = st && st.epon;
  if (!k || typeof k !== 'object') return null;
  const o = st.oamd && typeof st.oamd === 'object' ? st.oamd : null;
  const state = o ? word(o.state) : null;
  const ctc = o ? word(o.ctc_version) : null;
  const vlan = o ? word(o.olt_vlan_mode) : null;
  const unanswered = o ? ['oam_unanswered', 'tk_unanswered', 'kt_unanswered']
    .reduce((a, n) => a + (num(o[n]) || 0), 0) : 0;
  return {
    /* Whether oamd wrote a status at all: nothing registers without it. */
    oamd: !!o,
    state: state && EPON_STATES[state] ? state : null,
    active: flag(k.active),
    signal: flag(k.signal), detect: flag(k.signal_detect), sync: flag(k.rx_sync),
    llid: word(k.llid) || (o ? word(o.llid) : null),
    registered: flag(k.llid_valid),
    /* The upstream data flows of the link; closed with EPON_DATA_HOLD until
       the OLT enables traffic. */
    flows: flag(k.llid_flows), dataHold: flag(k.data_hold),
    fecUs: flag(k.fec_us), fecDs: flag(k.fec_ds),
    cdrResets: num(k.cdr_resets), requests: num(k.register_requests),
    registrations: num(k.registrations), deregistered: num(k.deregistered), refused: num(k.refused),
    oamRx: num(k.oam_rx), laserSteps: num(k.laser_power_steps),
    oltOui: o ? word(o.olt_oui) : null,
    ctcVersion: ctc && ctc !== 'none' ? ctc : null,
    auth: o ? word(o.auth) : null,
    /* What the OLT asked of the port and this image does not program. */
    vlanMode: vlan, vlanVid: o ? num(o.olt_vlan_default_vid) : null,
    unanswered,
    oltSets: o && Array.isArray(o.olt_set) ? o.olt_set.filter((x) => typeof x === 'string') : [],
  };
}

/* Where the link stands: the state oamd says, or, without oamd, as much as
   the kernel alone shows. */
function eponPhase(f) {
  if (f.state) return f.state;
  if (f.active === false) return 'inactive';
  if (f.signal === false) return 'no-signal';
  return f.registered ? 'discovery' : 'registering';
}

const times = (n) => (n === 1 ? 'once' : n + ' times');

/*
 * The link check of an EPON boot, in the shape linkcheck.js returns: four
 * stages, and one finding for the first that fails. The findings are the
 * cases of odi-oss docs/EPON.md, "Where to look when it does not come up".
 * f is eponFacts() with what trackEpon() adds: rx (dBm as read, or null),
 * stalled, traffic ({ in, out } on the fibre port since the last sample, or
 * null until there are two) and idle.
 */
const STAGES = [
  ['light', 'Light'],
  ['registered', 'Registered'],
  ['oam', 'OAM with the OLT'],
  ['traffic', 'Traffic'],
];

function eponCheck(f) {
  const out = STAGES.map(([key, name]) => ({ key, name, status: 'wait', evidence: '' }));
  const done = (k, status, evidence) => { Object.assign(out.find((s) => s.key === k), { status, evidence }); };
  const verdict = (k, cls, text) => ({ stages: out, finding: { stage: k, cls, text } });

  if (!f) {
    for (const s of out) s.status = 'unknown';
    return { stages: out, finding: { stage: null, cls: 'warn', text: 'No answer from the stick yet.' } };
  }

  /* 1. Light: the receiver in sync. */
  const rxText = f.rx === null || f.rx === undefined ? 'no receive reading' : `receive ${f.rx.toFixed(1)} dBm as read`;
  if (f.active === false) {
    done('light', 'fail', 'the EPON port is not active');
    return verdict('light', 'bad', 'This boot did not activate the EPON port, so nothing can register. The '
      + 'laser stays off on a laser driver this image was not validated with; the pon step lines of '
      + 'the kernel log (System, Logs) say which step failed.');
  }
  if (f.signal === false && f.detect === false) {
    done('light', 'fail', 'no light at the receiver, ' + rxText);
    return verdict('light', 'bad', 'No light on the fibre. Check the connector, that the fibre is in the '
      + 'right port, and that it is clean: the stick cannot register without light.');
  }
  if (f.signal === false) {
    done('light', 'fail', 'light, but no sync'
      + (f.cdrResets ? `, ${f.cdrResets} clock recovery reset${f.cdrResets === 1 ? '' : 's'}` : '') + ', ' + rxText);
    return verdict('light', 'bad', 'There is light on the fibre, but nothing the receiver can lock to. If it '
      + 'never syncs, the fibre does not carry 1G EPON: a GPON or a 10G EPON line looks like this.');
  }
  done('light', f.signal === null ? 'unknown' : 'ok', f.signal === null ? 'signal not reported' : 'in sync, ' + rxText);

  /* 2. Registered with the OLT (MPCP). */
  if (!f.oamd) {
    done('registered', 'fail', 'oamd is not running');
    return verdict('registered', 'bad', 'oamd, the daemon that registers the link and answers the OLT, is '
      + 'not running, and nothing registers without it. It does not start without a usable EPON link MAC '
      + 'address, or while it is stopped (/etc/config/oamd.off); /var/log/services.log has what it said.');
  }
  if (f.state === 'refused') {
    done('registered', 'fail', 'refused by the OLT' + (f.refused ? ', ' + times(f.refused) : ''));
    return verdict('registered', 'bad', 'The OLT refused the registration. An OLT that authorises ONUs by MAC '
      + 'takes only the address it knows: check the EPON link MAC address (Config, EPON) with your ISP.');
  }
  /* oamd says "registering" until the OLT's first OAM frame, so a link the
     MAC has registered (the kernel's LLID entry is valid) is past this stage
     in that state too, and what it waits for is the next one. */
  const mpcp = f.registered === true || f.state === 'discovery' || f.state === 'up';
  if (!mpcp) {
    const tries = (f.requests === null ? '' : `${f.requests} request${f.requests === 1 ? '' : 's'}, `)
      + (f.registrations === null ? 'not registered' : `${f.registrations} registration${f.registrations === 1 ? '' : 's'}`)
      + (f.deregistered ? `, dropped by the OLT ${times(f.deregistered)}` : '');
    if (!f.stalled) {
      done('registered', 'wait', tries);
      return verdict('registered', 'warn', 'Registering with the OLT…');
    }
    done('registered', 'fail', tries);
    if (f.registrations && f.deregistered) {
      return verdict('registered', 'bad', `The OLT registers this stick and drops it again, ${times(f.deregistered)} `
        + 'since boot. On a fibre with little light to spare that is the OLT losing the stick after its '
        + 'first bursts: check the fibre and its connectors, then the laser power setting (Config, Line).');
    }
    return verdict('registered', 'bad', 'The OLT does not answer the registration requests. An OLT that '
      + 'authorises ONUs by MAC needs the address it knows in the EPON link MAC address (Config, EPON): '
      + 'check it with your ISP.');
  }
  done('registered', 'ok', (f.llid ? 'LLID ' + f.llid : 'registered')
    + (f.deregistered ? `, dropped by the OLT ${times(f.deregistered)} since boot` : ''));

  /* 3. OAM with the OLT: discovery, then the LOID authentication of an OLT
     that asks for one. */
  if (f.state !== 'up') {
    const ev = (f.state === 'discovery' ? 'discovery under way' : 'waiting for the OAM of the OLT')
      + (f.oamRx === 0 ? ', no OAM frame from the OLT yet' : '');
    if (!f.stalled) {
      done('oam', 'wait', ev);
      return verdict('oam', 'warn', 'Registered. OAM discovery with the OLT under way…');
    }
    done('oam', 'fail', ev);
    return verdict('oam', 'bad', 'Registered, but OAM discovery with the OLT does not complete: its OAM does '
      + 'not reach oamd, or never starts. oamd gives a link up after five seconds of silence and registers again.');
  }
  if (f.auth === 'failed') {
    done('oam', 'fail', 'LOID authentication failed');
    return verdict('oam', 'bad', 'The OLT refused the LOID authentication: check the LOID and its password '
      + '(Config, Line) with your ISP. An OLT that authenticates by LOID passes no traffic until it succeeds.');
  }
  done('oam', f.auth === 'waiting' ? 'wait' : 'ok', [
    f.oltOui ? 'OLT OUI ' + f.oltOui : 'discovery complete',
    f.ctcVersion ? 'CTC ' + f.ctcVersion : '',
    f.auth === 'ok' ? 'LOID accepted' : f.auth === 'waiting' ? 'LOID authentication waiting' : '',
    f.unanswered ? `${f.unanswered} request${f.unanswered === 1 ? '' : 's'} without an answer` : '',
  ].filter(Boolean).join(', '));

  /* 4. Traffic. */
  if (f.flows === false) {
    done('traffic', f.stalled ? 'fail' : 'wait', 'upstream data flows closed' + (f.dataHold ? ' (EPON_DATA_HOLD)' : ''));
    if (!f.stalled) return verdict('traffic', 'warn', 'Up. Waiting for the upstream data flows to open…');
    return verdict('traffic', 'bad', f.dataHold
      ? 'The upstream data flows of the link are closed: EPON_DATA_HOLD keeps them closed until the OLT '
        + 'enables traffic (TK action 00a2), and an OLT that never sends it leaves them closed. Turn the '
        + 'setting off (Config, EPON) unless the OLT of this line speaks TK OAM.'
      : 'The upstream data flows of the link are closed, so no user frame goes upstream.');
  }
  const t = f.traffic;
  if (!t) {
    done('traffic', 'wait', 'measuring');
    return verdict('traffic', 'good', 'Up. Measuring traffic…');
  }
  if ((t.in || 0) + (t.out || 0) > 0) {
    done('traffic', 'ok', 'bytes in and out on the fibre port');
    return verdict(null, 'good', 'Up. The link is registered, managed by the OLT and carrying traffic.');
  }
  done('traffic', (f.idle || 0) >= IDLE_FAIL ? 'fail' : 'wait', 'no byte on the fibre port since the last sample');
  if ((f.idle || 0) < IDLE_FAIL) return verdict('traffic', 'good', 'Up. No traffic in the last sample.');
  return verdict('traffic', 'warn', 'The link is up, but nothing crosses the fibre port. '
    + (f.vlanMode && f.vlanMode !== 'transparent'
      ? `The OLT expects VLAN ${f.vlanVid === null ? '?' : f.vlanVid} (${f.vlanMode} mode), which this image does `
        + 'not program: the router has to tag its frames with it.'
      : 'This image programs no VLAN on EPON: if the OLT expects a tag, the router has to send it.'));
}

/*
 * One poll in, the facts eponCheck() needs out, and the tracker for the next
 * poll. Pure; the caller keeps T between polls.
 *   p   { ep: eponFacts(), rx: receive power or null, ports: parsePorts() }
 * stalled: a minute (4 polls) without the link up, or 8 polls up for what
 * follows the OAM discovery.
 */
function trackEpon(T, p) {
  const prev = T || { up: 0, notUp: 0, ports: null, idle: 0 };
  const up = !!p.ep && p.ep.state === 'up';
  const n = {
    up: up ? prev.up + 1 : 0,
    notUp: up ? 0 : prev.notUp + 1,
    ports: p.ports && p.ports[FIBRE_PORT] ? p.ports[FIBRE_PORT] : null,
    idle: prev.idle,
  };
  let traffic = null;
  if (n.ports && prev.ports) {
    const d = (k) => Number(n.ports[k] || 0) - Number(prev.ports[k] || 0);
    const din = d('ifInOctets');
    const dout = d('ifOutOctets');
    /* A negative delta is a counter reset between polls: no sample. */
    if (din >= 0 && dout >= 0) traffic = { in: din, out: dout };
  }
  if (traffic) n.idle = traffic.in + traffic.out > 0 ? 0 : prev.idle + 1;
  if (!up) n.idle = 0;
  if (!p.ep) return { T: n, f: null };
  return {
    T: n,
    f: { ...p.ep, rx: p.rx === undefined ? null : p.rx, stalled: up ? n.up >= STALL_UP : n.notUp >= STALL_NOT_UP,
      traffic, idle: n.idle },
  };
}

/* The ladder under Registration: the four states a link climbs, the one it
   is in marked. A refused registration stands at Registering; a port the
   boot did not activate is on none. */
function eponLadder(f) {
  const host = $('#ladder');
  host.textContent = '';
  const phase = eponPhase(f);
  const at = LADDER.indexOf(phase === 'refused' ? 'registering' : phase);
  LADDER.forEach((s, i) => {
    const li = el('li', null, EPON_STATES[s]);
    if (i === at) { li.setAttribute('aria-current', 'step'); li.classList.add('here'); }
    if (i < at) li.classList.add('done');
    host.append(li);
  });
  const note = $('#statenote');
  note.classList.toggle('bad', phase !== 'up');
  note.textContent = phase === 'up' ? 'Up. The link is registered and the OLT manages this ONU.'
    : EPON_STATES[phase] + ': not yet up.';
}

/*
 * The EPON link section: what the link is, and what the OLT set through OAM
 * that this image keeps and does not apply. Hidden on a GPON boot (f null).
 */
function renderEpon(f) {
  const block = $('#eponblock');
  block.hidden = !f;
  if (!f) return;
  const row = (k, v, cls) => [el('dt', null, k), el('dd', cls || null, v)];
  const phase = eponPhase(f);
  const onOff = (v) => (v === null ? '?' : v ? 'on' : 'off');
  const rows = [
    ...row('Link', EPON_STATES[phase] + (f.oamd ? '' : ' (oamd is not running)'), phase === 'up' ? 'ok' : 'bad'),
    ...(f.llid && f.registered !== false ? row('LLID', f.llid, 'num') : []),
    ...(f.oltOui ? row('OLT', 'OUI ' + f.oltOui + (f.ctcVersion ? ', CTC OAM version ' + f.ctcVersion : '')) : []),
    ...(f.auth && f.auth !== 'none' ? row('LOID authentication', f.auth, f.auth === 'ok' ? 'ok' : f.auth === 'failed' ? 'bad' : 'warn') : []),
    ...(f.fecUs !== null || f.fecDs !== null ? row('FEC', `upstream ${onOff(f.fecUs)}, downstream ${onOff(f.fecDs)}`) : []),
    ...(f.flows === false && phase === 'up' ? row('Upstream data', 'closed' + (f.dataHold ? ' until the OLT enables traffic' : ''), 'warn') : []),
    ...(f.vlanMode && f.vlanMode !== 'transparent'
      ? row('VLAN the OLT expects', (f.vlanVid === null ? '' : f.vlanVid + ', ') + f.vlanMode + ' mode: not programmed, the router has to tag it', 'warn') : []),
    ...(f.registrations !== null ? row('Registrations', `${f.registrations} since boot`
      + (f.deregistered ? `, dropped by the OLT ${times(f.deregistered)}` : '')
      + (f.refused ? `, refused ${times(f.refused)}` : ''), f.deregistered || f.refused ? 'warn' : null) : []),
    ...(f.unanswered ? row('Unanswered requests', `${f.unanswered}: oamd -s and /var/log/services.log have them`, 'warn') : []),
  ];
  reconcile($('#epon'), ...rows);

  const box = $('#epon-sets-box');
  box.hidden = !f.oltSets.length;
  $('#epon-sets-sum').textContent = `Set by the OLT and not applied (${f.oltSets.length})`;
  reconcile($('#epon-sets'), ...f.oltSets.map((s) => el('li', null, s)));
}

export {
  EPON_OPTICS, EPON_STATES, STAGES, IDLE_FAIL,
  eponFacts, eponPhase, eponCheck, trackEpon, eponLadder, renderEpon,
};
