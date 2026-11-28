// Drive the released owner UI through both bridge states. The QR and phone
// transport are fixtures. Separate integration tests exercise the real routes.
const assert = require('node:assert/strict');

module.exports = async function phonePairingBrowser({home, btn, sheet, type, evaluate, until, byText, setViewport}) {
  await evaluate(`window.phoneUI = {
    request: workspaceRequest, webkit: window.webkit, codes: [], calls: [], devices: [],
    bridge: {mode:'manual',enabled:false,listening:false}, needsCode:true,
    record:{ref:'memories:demo',text:'Fictional test memory',text_hash:'reviewed'}
  };
  window.webkit = {messageHandlers:{airlockSettings:{postMessage: async ({action,url}) => {
    if(action !== 'phone-qr') throw Error('An extra verification QR was requested');
    phoneUI.codes.push(url); return 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jFQUAAAAASUVORK5CYII=';
  }}}};
  workspaceRequest = async function(action, body, token) {
    phoneUI.calls.push(action);
    switch(action) {
      case 'remote-state': return {...phoneUI.bridge,connections:[],port:8794};
      case 'workspace-state': return {records:[phoneUI.record]};
      case 'phone-state': return {devices:phoneUI.devices};
      case 'remote-quick-start':
        phoneUI.bridge = {mode:'temporary',enabled:true,listening:true,verified:false};
        return phoneUI.bridge;
      case 'remote-phone-prepare':
        phoneUI.selection = body.selection;
        if (!body.approved) throw Error('Expected owner approval');
        return {id:'demo-offer',url:'https://test.example/phone#pair='+'d'.repeat(43),
          expires:Date.now()/1000+300,verification_required:phoneUI.needsCode};
      case 'remote-phone-confirm':
        if (body.id!=='demo-offer'||body.code!=='12345678') throw Error('Code did not match.');
        phoneUI.devices=[{id:'demo-grant',state:'waiting',expires:Date.now()/1000+300}];
        phoneUI.bridge.verified=true;
        return {id:'demo-grant',expires:Date.now()/1000+300};
      case 'remote-phone-cancel': phoneUI.canceled=body.id; return {canceled:true};
      default: return phoneUI.request(action,body,token);
    }
  }`);
  try {
    await evaluate("go('pair-iphone')");
    await byText('#app summary', 'Shared records');
    await byText('#app label.check', 'Fictional test memory');
    await setViewport(320, 370);
    const actionGap = await evaluate(`(() => {
      const [first, second] = [...document.querySelectorAll('#app .form > .buttons > button')]
        .map(button => button.getBoundingClientRect());
      return second.top >= first.bottom ? second.top - first.bottom : second.left - first.right;
    })()`);
    assert.ok(actionGap >= 8, 'Pairing actions need a gap when they wrap');
    await btn('Create pairing link');
    await until("document.querySelector('dialog[open] .pair-code') && phoneUI.codes.length===1");
    const fits = await evaluate(`(() => {
      const dialog = document.querySelector('dialog');
      const bounds = dialog.getBoundingClientRect();
      const close = dialog.querySelector('#close').getBoundingClientRect();
      const qr = dialog.querySelector('.pair-code').getBoundingClientRect();
      const content = dialog.querySelector('#dialog-content');
      const heading = dialog.querySelector('.sheet-head');
      const headerTop = heading.getBoundingClientRect().top;
      const approve = dialog.querySelector('.primary');
      approve.scrollIntoView({block:'end'});
      const action = approve.getBoundingClientRect();
      return bounds.top >= 10 && bounds.bottom <= innerHeight - 10 &&
        close.top - 5 > bounds.top && close.right + 5 < bounds.right &&
        content.scrollWidth <= content.clientWidth && qr.width > 0 && qr.width === qr.height &&
        heading.getBoundingClientRect().top === headerTop &&
        action.top >= heading.getBoundingClientRect().bottom && action.bottom <= bounds.bottom;
    })()`);
    assert.ok(fits, 'Pairing header, focus ring and approval must stay reachable in a short window');
    assert.deepEqual(await evaluate('phoneUI.selection'), {'memories:demo':'reviewed'});
    await type('Code from your iPhone', '11111111');
    await sheet('Approve iPhone');
    await until("document.querySelector('#dialog-error').innerText==='Code did not match.'");
    await type('Code from your iPhone', '12345678');
    await sheet('Approve iPhone');
    await until("document.querySelector('#dialog-title').textContent==='Finishing pairing'");
    assert.equal(await evaluate("document.querySelectorAll('dialog .pair-code').length"), 0);
    assert.equal(await evaluate("document.querySelector('dialog[open]').innerText.includes('same Safari tab')"), true);
    await evaluate("phoneUI.devices[0].state='paired'");
    await until("document.querySelector('#dialog-title').textContent==='iPhone connected'");
    await sheet('Done');
    await until("!document.querySelector('dialog[open]') && document.querySelector('#app').innerText.includes('Paired')");
    assert.equal(await evaluate('phoneUI.codes.length'), 1);
    assert.equal(await evaluate("phoneUI.calls.includes('remote-phone-cancel')"), false);

    await evaluate("phoneUI.needsCode=false;phoneUI.devices=[];phoneUI.calls=[];");
    await btn('Create pairing link');
    await until("document.querySelector('dialog[open] .pair-code') && phoneUI.codes.length===2");
    assert.equal(await evaluate("document.querySelector('dialog').innerText.includes('Approve iPhone')"), false);
    // Closing a ready but unused QR must not leave its pending grant usable.
    await byText('dialog[open] button','Close');
    await until("phoneUI.canceled==='demo-offer'");
    assert.equal(await evaluate("phoneUI.calls.includes('remote-quick-start')"), false);
    assert.equal(await evaluate("phoneUI.calls.includes('remote-phone-confirm')"), false);
  } finally {
    await setViewport(1280, 1000);
    await evaluate(`workspaceRequest=phoneUI.request;
      if (phoneUI.webkit === undefined) delete window.webkit; else window.webkit=phoneUI.webkit;
      delete window.phoneUI;`);
    await home();
  }
};
