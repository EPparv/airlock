'use strict';

async function phoneQR(host, url) {
  const native = window.webkit?.messageHandlers?.airlockSettings;
  if (!native) return;
  try {
    const png = await native.postMessage({action:'phone-qr', url});
    const img = el('img', null, 'pair-code');
    img.alt = 'Scan with your iPhone to pair with this Mac';
    img.src = 'data:image/png;base64,' + png;
    host.append(img);
  } catch { note(host, 'Copy the pairing link to open it in Safari.'); }
}

function showPhonePairing(offer, pageHost) {
  const form = modal('Connect your iPhone');
  const dialog = $('dialog');
  const current = () => dialog.open && form.isConnected;
  let grantId = offer.verification_required ? null : offer.id;
  let expires = offer.expires;
  let cancelOnClose = true;
  let timer;

  function finish(title, description) {
    cancelOnClose = false;
    clearTimeout(timer);
    $('dialog-title').textContent = title;
    $('dialog-error').hidden = true;
    form.replaceChildren();
    note(form, description);
    formAction(form, 'Done', close).focus({preventScroll:true});
  }

  async function checkState() {
    if (!current()) return;
    if (grantId) {
      try {
        const state = await api('phone-state');
        if (!current()) return;
        const peer = state.devices.find(device => device.id === grantId);
        if (peer?.state === 'paired') {
          finish('iPhone connected', 'You can now use your shared records and assigned actions in Safari.');
          return;
        }
        if (!peer) {
          finish('Pairing ended', 'Create a new pairing link to try again.');
          return;
        }
      } catch {
        if (!current()) return;
      }
    }
    if (Date.now() >= expires * 1000) {
      finish('Pairing link expired', 'Create a new pairing link to try again.');
      return;
    }
    timer = setTimeout(checkState, 2000);
  }

  dialog.addEventListener('close', async function onClose() {
    // A subsequent modal can open before the close event is delivered.
    if (current()) return;
    dialog.removeEventListener('close', onClose);
    clearTimeout(timer);
    form.replaceChildren();
    if (cancelOnClose) {
      try { await api('remote-phone-cancel', {id:offer.id}); }
      catch { if (pageHost.isConnected) flash('Could not confirm cancellation. The unused link will expire.'); }
    }
    if (pageHost.isConnected && !dialog.open) await refresh();
  });

  const native = !!window.webkit?.messageHandlers?.airlockSettings;
  note(form, (native ? 'Scan with iPhone Camera, then tap Connect to Mac in Safari.' :
    'Copy the link to Safari on your iPhone, then tap Connect to Mac.'));
  const qr = el('div', null, 'pair-qr');
  form.append(qr);
  phoneQR(qr, offer.url);
  const actions = el('div', null, 'buttons');
  actions.append(button('Copy pairing link', () => copyText(offer.url)));
  form.append(actions);

  if (offer.verification_required) {
    const code = field(form, 'Code from your iPhone', input());
    code.inputMode = 'numeric';
    code.autocomplete = 'one-time-code';
    code.maxLength = 8;
    note(form, 'Enter the eight digits from Safari to approve this iPhone.');
    const approve = formAction(form, 'Approve iPhone', async () => {
      const digits = code.value.trim();
      if (!/^\d{8}$/.test(digits)) throw Error('Enter the eight digits shown on your iPhone.');
      const result = await api('remote-phone-confirm', {id:offer.id, code:digits});
      if (!current()) return;
      grantId = result.id;
      expires = result.expires;
      cancelOnClose = false;
      form.replaceChildren();
      $('dialog-title').textContent = 'Finishing pairing';
      note(form, 'Keep the same Safari tab open. Your iPhone will connect automatically.');
    });
    code.addEventListener('keydown', event => {
      if (event.key === 'Enter') { event.preventDefault(); approve.click(); }
    });
  }
  timer = setTimeout(checkState, 1000);
}

addPage('pair-iphone', 'Pair iPhone', 'privacy', async host => {
  if (preview) {
    note(host, 'Open Airlock on your Mac to pair an iPhone.');
    return;
  }
  const [bridge, state, ws] = await Promise.all([api('remote-state'), api('phone-state'), api('workspace-state')]);
  const form = el('div', null, 'form');
  host.append(form);
  note(form, 'Choose what this iPhone can read. Write requests need your approval on this Mac.');
  const records = details(form, 'Shared records');
  const choices = ws.records.filter(r => !r.never_share && !r.stale && !r.retired && !r.sensitive)
    .map(r => [r, check(records, r.text.slice(0, 180))]);
  if (!choices.length) note(records, 'Add a shareable memory or skill in Context & memory.');

  const startBridge = !bridge.enabled || !bridge.listening;
  const useSavedDomain = bridge.mode !== 'temporary' && !!bridge.origin;
  if (startBridge && !useSavedDomain) {
    note(form, 'Pairing starts a temporary Cloudflare link. Airlock downloads its helper on first use. Cloudflare can see credentials and shared data in transit.');
  } else if (startBridge) {
    note(form, 'Pairing resumes your saved HTTPS bridge at ' + bridge.origin + '. Its provider can see credentials and shared data in transit.');
  } else {
    note(form, 'Your HTTPS provider can see credentials and shared data in transit.');
  }
  const connection = details(form, 'Connection details');
  note(connection, 'Keep this Mac awake and Airlock unlocked. Keep the pairing link private. A paired iPhone has access for one hour or 100 calls.');
  if (!startBridge) connection.append(button('Bridge settings', () => go('remote-bridge', {returnToPhone:true})));
  const actions = el('div', null, 'buttons');
  form.append(actions);
  const create = formAction(actions, 'Create pairing link', async () => {
    const selection = Object.fromEntries(choices.filter(([, box]) => box.checked).map(([r]) => [r.ref, r.text_hash]));
    create.textContent = startBridge ? 'Starting link…' : 'Creating link…';
    try {
      if (startBridge) {
        if (useSavedDomain) await api('remote-configure', {origin:bridge.origin, port:bridge.port, enabled:true});
        else await api('remote-quick-start', {approved:true, verification_method:'auto'});
        if (!host.isConnected) return;
      }
      const offer = await api('remote-phone-prepare', {selection, approved:true});
      if (host.isConnected) showPhonePairing(offer, host);
      else await api('remote-phone-cancel', {id:offer.id});
    } finally { create.textContent = 'Create pairing link'; }
  });
  if (startBridge) actions.append(button('Use my HTTPS domain', () => go('remote-bridge', {returnToPhone:true})));

  const paired = section(host, 'iPhone connections');
  if (!state.devices.length) empty(paired, 'No active iPhone connections.');
  for (const peer of state.devices) {
    const label = 'iPhone · ' + peer.id.slice(-6);
    item(paired, label, (peer.state === 'paired' ? 'Paired' : 'Awaiting pairing') + ' · Expires ' + when(peer.expires), () => {
      const f = modal(label);
      f.append(button('Manage shared records and assigned access', () => go('agent',{id:peer.id, agent:'mcp'})));
      f.append(button('Revoke connection', async () => {
        await api('phone-revoke',{id:peer.id}); close(); await refresh();
      }, 'danger'));
    });
  }
});
