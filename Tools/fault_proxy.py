#!/usr/bin/env python3
"""Local, deliberately insecure HTTP fault lab. Never expose beyond loopback."""
import argparse
import asyncio
import json
import random
import re
import ssl
import time
from urllib.parse import urlsplit

LIMIT = 32 * 1024 * 1024

async def message(reader):
    head = await reader.readuntil(b'\r\n\r\n')
    lines = head.decode('iso-8859-1').split('\r\n')
    headers = {}
    for line in lines[1:]:
        if line:
            k, v = line.split(':', 1)
            headers[k.lower()] = v.strip()
    body = bytearray()
    if headers.get('transfer-encoding', '').lower() == 'chunked':
        while True:
            size = int((await reader.readline()).split(b';')[0], 16)
            if not size:
                while await reader.readline() != b'\r\n':
                    pass
                break
            if len(body) + size > LIMIT:
                raise ValueError('body exceeds lab limit')
            body.extend(await reader.readexactly(size))
            if await reader.readexactly(2) != b'\r\n':
                raise ValueError('bad chunk')
    elif 'content-length' in headers:
        size = int(headers['content-length'])
        if not 0 <= size <= LIMIT:
            raise ValueError('body exceeds lab limit')
        body.extend(await reader.readexactly(size))
    elif lines[0].startswith('HTTP/') and int(lines[0].split()[1]) not in (204, 304):
        while chunk := await reader.read(65536):
            body.extend(chunk)
            if len(body) > LIMIT:
                raise ValueError('body exceeds lab limit')
    return lines[0], headers, bytes(body)

class Proxy:
    def __init__(self, upstream, scenario):
        self.upstream = urlsplit(upstream)
        if self.upstream.scheme not in ('http', 'https') or not self.upstream.hostname:
            raise ValueError('upstream must be http(s)')
        if self.upstream.scheme == 'http':
            import ipaddress
            try:
                loopback = ipaddress.ip_address(self.upstream.hostname).is_loopback
            except ValueError:
                loopback = self.upstream.hostname.lower() == 'localhost'
            if not loopback:
                raise ValueError('plaintext upstream must be loopback')
        self.rules = scenario.get('rules', [])
        self.counts = [0] * len(self.rules)
        self.pending = []

    def action(self, method, path):
        for i, rule in enumerate(self.rules):
            match = rule.get('match', {})
            if match.get('method', method) != method or not re.search(match.get('path', '.*'), path):
                continue
            self.counts[i] += 1
            occurrence = match.get('occurrence')
            if occurrence is not None and self.counts[i] not in (occurrence if isinstance(occurrence, list) else [occurrence]):
                continue
            if random.random() <= match.get('probability', 1):
                return rule.get('action', {})
        return {}

    async def forward(self, method, path, headers, body):
        u = self.upstream
        r, w = await asyncio.open_connection(u.hostname, u.port or (443 if u.scheme == 'https' else 80), ssl=ssl.create_default_context() if u.scheme == 'https' else None)
        try:
            headers = {k: v for k, v in headers.items() if k not in ('connection', 'transfer-encoding', 'host', 'content-length', 'expect')}
            headers.update({'host': u.netloc, 'connection': 'close', 'content-length': str(len(body)), 'accept-encoding': 'identity'})
            target = u.path.rstrip('/') + path
            w.write((f'{method} {target} HTTP/1.1\r\n' + ''.join(f'{k}: {v}\r\n' for k, v in headers.items()) + '\r\n').encode('iso-8859-1') + body)
            await w.drain()
            first, headers, body = await message(r)
            return int(first.split()[1]), headers, body
        finally:
            w.close()
            await w.wait_closed()

    async def handle(self, reader, writer):
        try:
            first, headers, body = await message(reader)
            method, path, _ = first.split(' ', 2)
            action = self.action(method, path)
            if action.get('reset'):
                writer.transport.abort()
                return
            if action.get('hang'):
                await reader.read()
                return
            await asyncio.sleep(action.get('delay_ms', 0) / 1000)
            if 'status' in action or action.get('html'):
                status = action.get('status', 200)
                payload = action.get('body', '<html>Captive portal: sign in</html>' if action.get('html') else {})
                body = payload.encode() if isinstance(payload, str) else json.dumps(payload).encode()
                headers = action.get('headers', {'content-type': 'text/html' if action.get('html') else 'application/json'})
            else:
                status, headers, body = await self.forward(method, path, headers, body)
            # Hold sends before forwarding with delay_ms; optionally hold their reply.
            await asyncio.sleep(action.get('hold_response_ms', 0) / 1000)
            if 'queue_events' in action and '/send/' in path and 200 <= status < 300:
                event_id = json.loads(body).get('event_id', '$unknown')
                for template in action['queue_events']:
                    event = json.loads(json.dumps(template).replace('$SENT_EVENT', event_id))
                    self.pending.append((action['room_id'], event, time.monotonic() + action.get('echo_delay_ms', 0) / 1000))
            if '/sync' in path and 200 <= status < 300:
                injections = [(action['room_id'], e, 0) for e in action.get('inject_events', [])]
                due = [e for e in self.pending if e[2] <= time.monotonic()]
                if injections or due:
                    payload = json.loads(body)
                    for room, event, _ in injections + due:
                        timeline = payload.setdefault('rooms', {}).setdefault('join', {}).setdefault(room, {}).setdefault('timeline', {})
                        timeline.setdefault('events', []).append(event)
                    body = json.dumps(payload).encode()
                    self.pending = [e for e in self.pending if e not in due]
            headers = {k: v for k, v in headers.items() if k.lower() not in ('transfer-encoding', 'content-length', 'connection')}
            headers.update({'content-length': str(len(body)), 'connection': 'close'})
            writer.write((f'HTTP/1.1 {status} FaultLab\r\n' + ''.join(f'{k}: {v}\r\n' for k, v in headers.items()) + '\r\n').encode('iso-8859-1'))
            cut = action.get('truncate_bytes', action.get('drop_sync_after_bytes', len(body)) if '/sync' in path else len(body))
            body = body[:cut]
            rate = action.get('throttle_bytes_per_sec', 0)
            if rate:
                step = max(1, int(rate / 10))
                for offset in range(0, len(body), step):
                    writer.write(body[offset:offset + step])
                    await writer.drain()
                    await asyncio.sleep(step / rate)
            else:
                writer.write(body)
                await writer.drain()
        except (ConnectionError, asyncio.IncompleteReadError):
            pass
        except Exception as error:
            # Never log URLs, tokens or payloads.
            print('fault proxy:', type(error).__name__)
        finally:
            writer.close()
            await writer.wait_closed()

async def selftest():
    for url in ('http://192.0.2.1', 'http://example.invalid', 'http://[2001:db8::1]'):
        try:
            Proxy(url, {})
        except ValueError:
            pass
        else:
            raise AssertionError('non-loopback plaintext accepted')
    for url in ('http://127.0.0.1', 'http://[::1]', 'http://localhost', 'https://example.invalid'):
        Proxy(url, {})
    async def upstream(r, w):
        await message(r)
        body = b'{"event_id":"$sent","rooms":{"join":{}}}'
        w.write(b'HTTP/1.1 200 OK\r\nContent-Length: ' + str(len(body)).encode() + b'\r\n\r\n' + body)
        await w.drain()
        w.close()
        await w.wait_closed()
    origin = await asyncio.start_server(upstream, '127.0.0.1', 0)
    url = 'http://127.0.0.1:' + str(origin.sockets[0].getsockname()[1])
    async def check(action, path='/sync'):
        proxy = Proxy(url, {'rules': [{'action': action}]})
        server = await asyncio.start_server(proxy.handle, '127.0.0.1', 0)
        try:
            r, w = await asyncio.open_connection('127.0.0.1', server.sockets[0].getsockname()[1])
            w.write(f'GET {path} HTTP/1.1\r\nHost: localhost\r\n\r\n'.encode())
            await w.drain()
            if action.get('hang'):
                try:
                    await asyncio.wait_for(r.read(1), .05)
                    raise AssertionError('hang completed')
                except asyncio.TimeoutError:
                    result = b''
            else:
                try:
                    result = await asyncio.wait_for(r.read(), 3)
                except ConnectionResetError:
                    if not action.get('reset'):
                        raise
                    result = b''
            w.close()
            await w.wait_closed()
            return result
        finally:
            server.close()
            await server.wait_closed()
    try:
        assert b'$sent' in await check({})
        start = time.monotonic()
        await check({'delay_ms': 30, 'hold_response_ms': 30})
        assert time.monotonic() - start >= .06
        assert b'429' in await check({'status': 429, 'headers': {'Retry-After': '2'}, 'body': {'retry_after_ms': 2000}})
        assert b'Captive portal' in await check({'html': True})
        assert not await check({'reset': True})
        await check({'hang': True})
        for key in ('truncate_bytes', 'drop_sync_after_bytes'):
            response = await check({key: 3})
            assert len(response.split(b'\r\n\r\n')[1]) == 3
        assert b'$sent' in await check({'throttle_bytes_per_sec': 1000})
        event = {'type': 'm.room.message', 'content': {'msgtype': 'm.notice', 'body': 'bridge failed'}}
        assert b'bridge failed' in await check({'room_id': '!lab:localhost', 'inject_events': [event]})
        p = Proxy(url, {'rules': [{'match': {'method': 'PUT', 'path': '/send', 'occurrence': 2, 'probability': 1}, 'action': {'reset': True}}]})
        assert p.action('GET', '/send') == {}
        assert p.action('PUT', '/send') == {}
        assert p.action('PUT', '/send') == {'reset': True}
        # Exercise queued send-reference rewriting followed by sync delivery.
        p = Proxy(url, {'rules': [{'match': {'path': '/send/'}, 'action': {'room_id': '!lab:localhost', 'queue_events': [{'type': 'com.beeper.message_send_status', 'content': {'m.relates_to': {'event_id': '$SENT_EVENT'}}}], 'echo_delay_ms': 10}}]})
        server = await asyncio.start_server(p.handle, '127.0.0.1', 0)
        async def request(path):
            r, w = await asyncio.open_connection('127.0.0.1', server.sockets[0].getsockname()[1])
            w.write(f'PUT {path} HTTP/1.1\r\nHost: localhost\r\n\r\n'.encode())
            await w.drain()
            result = await r.read()
            w.close()
            await w.wait_closed()
            return result
        try:
            await request('/send/message')
            assert p.pending
            await asyncio.sleep(.02)
            assert b'com.beeper.message_send_status' in await request('/sync')
            assert not p.pending
        finally:
            server.close()
            await server.wait_closed()
        print('selftest passed')
    finally:
        origin.close()
        await origin.wait_closed()

async def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--upstream')
    parser.add_argument('--listen', type=int, default=8448)
    parser.add_argument('--scenario')
    parser.add_argument('--selftest', action='store_true')
    args = parser.parse_args()
    if args.selftest:
        return await selftest()
    if not args.upstream:
        parser.error('--upstream required')
    with open(args.scenario) if args.scenario else open('/dev/null') as f:
        scenario = json.load(f) if args.scenario else {}
    proxy = Proxy(args.upstream, scenario)
    server = await asyncio.start_server(proxy.handle, '127.0.0.1', args.listen)
    print(f'Fault lab listening on 127.0.0.1:{args.listen}')
    async with server:
        await server.serve_forever()

if __name__ == '__main__':
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        pass
