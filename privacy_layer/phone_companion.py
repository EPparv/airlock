"""Narrow, session-only iPhone access to a user's unlocked Mac over its agent bridge."""
import asyncio
import hashlib
import hmac
import json
from dataclasses import dataclass
from pathlib import Path
import re
import secrets
import threading
from urllib.parse import urlsplit

from starlette.responses import FileResponse, JSONResponse, Response

from .agent_memory import AgentMemory
from .clients import selected_scope
from .core import Denied


UI = Path(__file__).resolve().parents[1] / 'ui'
ASSETS = {'/phone': 'phone.html', '/phone/phone.js': 'phone.js', '/phone/phone.css': 'phone.css'}
TOOLS = {'/phone/context': ('get_private_context', {'query'}),
         '/phone/actions': ('list_private_actions', set()),
         '/phone/request': ('request_private_action', {'reference'})}
HEADERS = {'Cache-Control':'no-store', 'Referrer-Policy':'no-referrer', 'X-Content-Type-Options':'nosniff',
           'X-Frame-Options':'DENY', 'Permissions-Policy':'camera=(), microphone=(), geolocation=()',
           'Content-Security-Policy':"default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'"}
PAIR_TTL, SESSION_TTL, CALL_BUDGET = 300, 3600, 100
_init_lock = threading.Lock()


def bridge_ready(config):
    return config.get('enabled') and (config.get('mode') != 'temporary' or config.get('verified') is True)


def fingerprint(value):
    if not isinstance(value, str) or not re.fullmatch(r'[A-Za-z0-9_-]{43}', value):
        raise Denied('This connection has closed.')
    return hashlib.sha256(value.encode('ascii')).hexdigest()


@dataclass
class PhoneOffer:
    """An owner-reviewed reservation. No grant exists until the Mac confirms these digits."""
    id: str
    key_hash: str
    digits: str
    selection: dict
    origin: str
    expires: float
    seen: bool = False
    attempts: int = 5
    grant: dict | None = None


class PhoneCompanion:
    """The gateway holds exchange/session secrets in RAM for the current unlock only."""
    def __init__(self, gateway):
        self.g = gateway
        with _init_lock:
            if not hasattr(gateway, '_phone_sessions'):
                with gateway.store.transaction() as data:
                    for grant in data['grants'].values():
                        if grant.get('cloud_client') == 'iphone' and not grant['revoked']:
                            grant['revoked'] = True
                            gateway.audit(data, grant, 'iphone', 'session ended')
                gateway._phone_sessions = (threading.RLock(), {})
            self.lock, self.sessions = gateway._phone_sessions

    def _prune(self, data):
        now = self.g.clock()
        for key, entry in list(self.sessions.items()):
            grant = data['grants'].get(entry['id'])
            if (not grant or grant['revoked'] or grant['expires'] <= now or
                    not entry['session'] and entry['deadline'] <= now):
                if grant and not grant['revoked']:
                    grant['revoked'] = True
                    self.g.audit(data, grant, 'iphone', 'expired')
                del self.sessions[key]

    def owner(self, action, body):
        if action == 'phone-state' and body == {}:
            with self.lock, self.g.store.transaction() as data:
                self._prune(data)
                return {'devices': [
                    {'id':e['id'], 'state':'paired' if e['session'] else 'waiting',
                     'expires':data['grants'][e['id']]['expires'] if e['session'] else e['deadline'],
                     'last_read':data['grants'][e['id']].get('last_context_read')}
                    for e in self.sessions.values()]}
        if action == 'phone-revoke' and set(body) == {'id'}:
            with self.lock, self.g.store.transaction() as data:
                g = data['grants'].get(body['id']) if isinstance(body['id'], str) else None
                if not g or g.get('cloud_client') != 'iphone':
                    raise Denied('Choose an iPhone connection.')
                g['revoked'] = True
                self.g.audit(data, g, 'iphone', 'revoked')
                self._prune(data)
            return {'revoked':True}
        if action != 'phone-create' or set(body) != {'selection','approved'} or body['approved'] is not True:
            raise Denied('Review the iPhone connection first.')
        return self.create(self.review(body['selection']))

    def review(self, selection):
        scope = selected_scope(self.g, selection)
        if scope['compute']:
            raise Denied('Choose only shareable excerpts for the phone.')
        return scope

    def prepare(self, selection, origin, check):
        self.review(selection)
        with self.lock:
            secret = secrets.token_urlsafe(32)
            # Sample uniformly from the eight-digit codes excluding the generic HTTPS proof.
            number = secrets.randbelow(99_999_999)
            if number >= int(check.code):
                number += 1
            digits = f'{number:08d}'
            offer = PhoneOffer(secrets.token_hex(16), fingerprint(secret), digits, selection.copy(), origin,
                               min(self.g.clock() + PAIR_TTL, check.expires))
            self.g._phone_offer = offer
            return {'id':offer.id, 'url':origin + '/phone#pair=' + secret, 'expires':offer.expires,
                    'verification_required':True}

    def confirm(self, identifier, code, origin, verify_bridge):
        with self.lock:
            offer = getattr(self.g, '_phone_offer', None)
            if not offer or offer.id != identifier or offer.origin != origin or self.g.clock() >= offer.expires:
                raise Denied('This pairing link expired or was replaced. Create a new link.')
            if not isinstance(code, str) or not re.fullmatch(r'[0-9]{8}',code):
                raise Denied('Enter the eight digits shown on your iPhone.')
            if not offer.seen or not hmac.compare_digest(offer.digits, code):
                if not offer.grant:
                    offer.attempts -= 1
                    if offer.attempts <= 0:
                        self.g._phone_offer = None
                        raise Denied('Too many incorrect codes. Create a new pairing link.')
                raise Denied('Code did not match. Check the digits in Safari on this iPhone.')
            if offer.grant:
                with self.g.store.transaction() as data:
                    self._prune(data)
                if not any(entry['id'] == offer.grant['id'] for entry in self.sessions.values()):
                    raise Denied('This iPhone connection has closed. Create a new pairing link.')
            else:
                scope = self.review(offer.selection)
                verify_bridge()
                offer.grant = self.create(scope, offer)
            return dict(offer.grant)

    def cancel(self, identifier):
        with self.lock, self.g.store.transaction() as data:
            offer = getattr(self.g, '_phone_offer', None)
            if offer and offer.id == identifier:
                self.g._phone_offer = None
                if not offer.grant:
                    return {'cancelled':True}
                identifier = offer.grant['id']
            waiting = any(entry['id'] == identifier and not entry['session'] for entry in self.sessions.values())
            if waiting:
                grant = data['grants'].get(identifier)
                if grant and not grant['revoked']:
                    grant['revoked'] = True
                    self.g.audit(data, grant, 'iphone', 'cancelled')
                self._prune(data)
            return {'cancelled':waiting}

    def exchange(self, secret, origin, from_edge):
        with self.lock:
            offer = getattr(self.g, '_phone_offer', None)
            if (offer and not offer.grant and offer.origin == origin and self.g.clock() < offer.expires
                    and hmac.compare_digest(fingerprint(secret), offer.key_hash)):
                if not from_edge:
                    raise Denied('Open the private pairing link through the public HTTPS bridge.')
                result = {'verification_code':offer.digits, 'expires':offer.expires}
                if not offer.seen:
                    # Spend the scanned link now. Only this tab can finish the exchange
                    # after the owner confirms the digits, even if the QR is copied.
                    result['continuation'] = secrets.token_urlsafe(32)
                    offer.key_hash = fingerprint(result['continuation'])
                    offer.seen = True
                return result
            return self.access(secret, origin, True)

    def create(self, scope, offer=None):
        with self.lock:
            with self.g.store.transaction() as d:
                self._prune(d)
                config = dict(d.get('remote_bridge', {}))
                if not bridge_ready(config) or (offer and offer.origin != config.get('origin')):
                    raise Denied('Verify or enable the HTTPS bridge before pairing.')
                if offer and self.g.clock() >= offer.expires:
                    raise Denied('The pairing link expired. Create a new link.')
                if len(self.sessions) >= 8:
                    raise Denied('Revoke an existing phone connection before pairing another.')
            grant = self.g.create(agent='mcp', purpose='iPhone companion', views=[], mode='automatic',
                                  approved=True, lifetime=SESSION_TTL, max_calls=CALL_BUDGET)
            try:
                AgentMemory(self.g).configure(grant['id'], **scope)
                code = None if offer else secrets.token_urlsafe(32)
                deadline = offer.expires if offer else self.g.clock() + PAIR_TTL
                with self.g.store.transaction() as d:
                    if d.get('remote_bridge') != config:
                        raise Denied('The HTTPS bridge changed. Pair again.')
                    d['grants'][grant['id']].update(cloud_client='iphone', display_name='iPhone',
                                                    cloud_origin=config['origin'])
                # Only the internal server knows the gateway token. The phone receives a narrow session.
                self.sessions[offer.key_hash if offer else fingerprint(code)] = {'id':grant['id'], 'token':grant['token'],
                                                    'deadline':deadline, 'session':False}
            except Exception:
                self.g.revoke(grant['id'])
                raise
            result = {'id':grant['id'], 'expires':deadline}
            if code:
                result['url'] = config['origin'] + '/phone#pair=' + code
            return result

    def access(self, secret, origin, pair=False):
        key = fingerprint(secret)
        with self.lock, self.g.store.transaction() as d:
            self._prune(d)
            entry = self.sessions.get(key)
            cfg = d.get('remote_bridge', {})
            if not entry or entry['session'] == pair or not bridge_ready(cfg) or cfg.get('origin') != origin:
                raise Denied('This phone connection has closed.')
            g = self.g._grant(d, entry['token'])
            if g.get('cloud_origin') != origin or g.get('cloud_client') != 'iphone' or g.get('scope') is None:
                raise Denied('This phone connection has closed.')
            scope = g['scope']
            count = len(scope.get('disclose_records', scope['records'])) if scope.get('disclose') else 0
            if pair:
                session = secrets.token_urlsafe(32)
                del self.sessions[key]
                self.sessions[fingerprint(session)] = {**entry, 'session':True}
                self.g.audit(d, g, 'iphone', 'paired')
                return {'session':session, 'expires':g['expires'], 'count':count}
            return {**entry, 'expires':g['expires'], 'remaining':g['remaining'],
                    'count':count}

    def operate(self, path, body, secret, origin):
        entry = self.access(secret, origin)
        if path == '/phone/disconnect':
            self.owner('phone-revoke', {'id':entry['id']})
            return {'closed':True}
        if path == '/phone/status':
            return {k:entry[k] for k in ('expires','remaining','count')}
        tool, _ = TOOLS[path]
        result = self.g.call(entry['token'], tool, body)
        self.access(secret, origin)
        if path == '/phone/context':
            return {'items':[{k:item[k] for k in ('kind','text') if k in item} for item in result['items']],
                    'next_query':result.get('next_query') or ''}
        if path == '/phone/actions':
            return {'actions':result['actions']}
        return {k:result[k] for k in ('status','kind','label') if k in result}


async def phone_response(active, req):
    path = req.url.path
    if path not in ASSETS and path not in TOOLS and path not in ('/phone/pair','/phone/status','/phone/disconnect'):
        return Response(status_code=404, headers=HEADERS)
    if req.scope.get('query_string'):
        return Response(status_code=400, headers=HEADERS)
    gateway = active()
    if gateway is None:
        return JSONResponse({'closed':True}, status_code=503, headers=HEADERS)
    with gateway.store.transaction() as d:
        config = dict(d.get('remote_bridge', {}))
    origin = config.get('origin','')
    if not bridge_ready(config):
        offer = getattr(gateway, '_phone_offer', None)
        if not (config.get('enabled') and config.get('mode') == 'temporary' and offer
                and offer.origin == origin and gateway.clock() < offer.expires
                and (path in ASSETS or path == '/phone/pair')):
            if config.get('mode') == 'temporary':
                return Response(status_code=404, headers=HEADERS)
            return JSONResponse({'closed':True}, status_code=503, headers=HEADERS)
    if req.headers.get('host') != urlsplit(origin).netloc or req.headers.get('origin') not in (None,origin):
        return Response(status_code=403, headers=HEADERS)
    if path in ASSETS:
        if req.method not in ('GET','HEAD'):
            return Response(status_code=405, headers=HEADERS)
        return FileResponse(UI / ASSETS[path], headers=HEADERS)
    if req.method != 'POST':
        return Response(status_code=405, headers=HEADERS)
    if req.headers.get('origin') != origin or req.headers.get('sec-fetch-site') not in (None,'same-origin'):
        return Response(status_code=403, headers=HEADERS)
    if req.headers.get('content-type','').split(';')[0].lower() != 'application/json':
        return Response(status_code=415, headers=HEADERS)
    raw = bytearray()
    async for chunk in req.stream():
        if len(raw) + len(chunk) > 16384:
            return Response(status_code=413, headers=HEADERS)
        raw.extend(chunk)
    try:
        args = json.loads(raw)
        fields = {'code'} if path == '/phone/pair' else TOOLS[path][1] if path in TOOLS else set()
        if not isinstance(args,dict) or set(args) != fields or any(not isinstance(v,str) for v in args.values()):
            return Response(status_code=400, headers=HEADERS)
        phone = PhoneCompanion(gateway)
        if path == '/phone/pair':
            from_edge = bool(re.fullmatch(r'[a-fA-F0-9]{8,32}-[A-Za-z0-9]{2,10}', req.headers.get('cf-ray','')))
            result = await asyncio.to_thread(phone.exchange, args['code'], origin, from_edge)
        else:
            token = req.headers.get('authorization', '')
            if not token.startswith('Bearer '):
                return Response(status_code=401, headers=HEADERS)
            secret = token[7:]
            # Distinguish a closed session from a valid device without the requested permission.
            try:
                await asyncio.to_thread(phone.access, secret, origin)
            except Denied:
                return JSONResponse({'error':'This connection has closed. Pair again on your Mac.'}, 401, headers=HEADERS)
            result = await asyncio.to_thread(phone.operate, path, args, secret, origin)
        if active() is not gateway:
            return Response(status_code=403, headers=HEADERS)
        return JSONResponse(result, status_code=202 if 'verification_code' in result else 200, headers=HEADERS)
    except Denied as error:
        return JSONResponse({'error':str(error)}, 403, headers=HEADERS)
    except (ValueError, RecursionError):
        return Response(status_code=400, headers=HEADERS)
