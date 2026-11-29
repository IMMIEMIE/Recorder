"""Local RFC6455 Soniox real-time translation fixture; synthetic audio and credentials only, no dependencies.

Routes (the path selects the behaviour; any query string is refused so keys never travel in URLs):
  /ok                  original + translation tokens, an endpoint, a late translation token, a tail on finish
  /expect-lang/<code>  /ok, but refuses a start request whose translation.target_language differs
  /unauthorized        HTTP 401 at the handshake
  /error-frame/<code>  start accepted, then a Soniox error frame (401, 402, 429, 400) on the first audio
  /no-finished         the stream ends on finish without a `finished` response (normal close)
  /hang-on-finish      the stream never answers the empty end-of-audio frame
"""
import base64
import hashlib
import json
import socket
import struct
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

KEY = 'mock-soniox'
TARGETS = {'zh', 'en', 'ja', 'ko', 'fr', 'de', 'es', 'ru'}
ERRORS = {
    '401': ('unauthenticated', 'Incorrect API key provided. DO NOT LEAK mock-soniox'),
    '402': ('organization_balance_exhausted', 'Organization balance exhausted.'),
    '429': ('limit_exceeded', 'Concurrent requests limit for real-time transcription has been exceeded.'),
    '400': ('invalid_request', 'Invalid language in translation.target_language.'),
}


def original(text, start, end, final=True):
    return {'text': text, 'start_ms': start, 'end_ms': end, 'confidence': 0.9, 'is_final': final,
            'translation_status': 'original', 'language': 'en'}


def translated(text, final=True):
    return {'text': text, 'is_final': final, 'translation_status': 'translation', 'language': 'zh', 'source_language': 'en'}


END = {'text': '<end>', 'is_final': True}

# Non-final tokens are rewritten by each response; finals arrive once. The last response carries a
# final translation token after <end>, which belongs to the row that just closed.
SCRIPT = [
    [original('Hel', 0, 120, final=False)],
    [original('Hello', 0, 300), original(' wor', 320, 400, final=False), translated('你', final=False)],
    [original(' world.', 320, 600), translated('你好，'), END, original('By', 1000, 1100, final=False)],
    [translated('世界🌏。')],
]
TAIL = [original('Bye.', 1000, 1300), translated('再见。')]


class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *_):
        pass

    def frame(self, data, opcode=1):
        if not isinstance(data, bytes):
            data = json.dumps(data, ensure_ascii=False).encode()
        length = len(data)
        header = bytes([0x80 | opcode])
        if length < 126:
            header += bytes([length])
        elif length < 65536:
            header += bytes([126]) + struct.pack('!H', length)
        else:
            header += bytes([127]) + struct.pack('!Q', length)
        self.wfile.write(header + data)
        self.wfile.flush()

    def response(self, tokens, **extra):
        self.frame({'tokens': tokens, 'final_audio_proc_ms': 0, 'total_audio_proc_ms': 0, **extra})

    def close(self, code=1000, reason=''):
        self.frame(struct.pack('!H', code) + reason.encode(), 8)
        try:
            self.connection.shutdown(socket.SHUT_WR)
            self.connection.settimeout(0.5)
            while self.connection.recv(4096):
                pass
        except OSError:
            pass

    def read_frame(self):
        """Returns (opcode, payload) for text/binary frames, None on close."""
        header = self.rfile.read(2)
        if len(header) != 2:
            return None
        opcode, length = header[0] & 15, header[1] & 127
        if length == 126:
            length = struct.unpack('!H', self.rfile.read(2))[0]
        elif length == 127:
            length = struct.unpack('!Q', self.rfile.read(8))[0]
        mask = self.rfile.read(4) if header[1] & 128 else b''
        data = self.rfile.read(length)
        if mask:
            data = bytes(c ^ mask[i % 4] for i, c in enumerate(data))
        if opcode == 8:
            return None
        if opcode == 9:
            self.frame(data, 10)
            return self.read_frame()
        return opcode, data

    def error(self, code):
        error_type, message = ERRORS[code]
        self.response([], error_code=int(code), error_type=error_type, error_message=message,
                      request_id='00000000-0000-0000-0000-000000000000')
        self.close(1000)

    def do_GET(self):
        route = urlsplit(self.path)
        if route.query:
            self.send_error(400)
            return
        if route.path == '/unauthorized' or self.headers.get('Authorization') != 'Bearer ' + KEY:
            self.send_response(401)
            self.send_header('Content-Length', '0')
            self.end_headers()
            return

        accept = self.headers['Sec-WebSocket-Key'] + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11'
        self.send_response(101)
        self.send_header('Upgrade', 'websocket')
        self.send_header('Connection', 'Upgrade')
        self.send_header('Sec-WebSocket-Accept', base64.b64encode(hashlib.sha1(accept.encode()).digest()).decode())
        self.end_headers()
        self.close_connection = True

        try:
            first = self.read_frame()
            if first is None or first[0] != 1:
                return
            start = json.loads(first[1])
            translation = start.get('translation') or {}
            valid = (
                'api_key' not in start
                and isinstance(start.get('model'), str) and start['model'].startswith('stt-rt-')
                and start.get('audio_format') == 'pcm_s16le'
                and start.get('sample_rate') == 16000
                and start.get('num_channels') == 1
                and start.get('enable_endpoint_detection') is True
                and translation.get('type') == 'one_way'
                and translation.get('target_language') in TARGETS
            )
            if route.path.startswith('/expect-lang/'):
                valid = valid and translation.get('target_language') == route.path[len('/expect-lang/'):]
            if not valid:
                self.error('400')
                return

            started = False
            audio_bytes = 0
            while (message := self.read_frame()) is not None:
                opcode, data = message
                if opcode == 1 and data:
                    control = json.loads(data)
                    if control.get('type') == 'ping':
                        self.frame({'type': 'pong', 'id': control.get('id')})
                    continue
                if opcode == 2:
                    audio_bytes += len(data)
                    if route.path.startswith('/error-frame/'):
                        self.error(route.path[len('/error-frame/'):])
                        return
                    if not started:
                        started = True
                        for tokens in SCRIPT:
                            self.response(tokens)
                    continue
                if opcode == 1 and not data:
                    # The empty text frame ends the audio; drain the tail, then report finished.
                    if route.path == '/hang-on-finish':
                        threading.Event().wait(3)
                        return
                    assert audio_bytes > 0, 'an empty stream is answered with "No audio received."'
                    self.response(TAIL)
                    if route.path == '/no-finished':
                        self.close(1000)
                        return
                    self.response([], finished=True)
                    self.close(1000)
                    return
        except (OSError, ValueError, TypeError, AssertionError):
            pass


server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
with open(sys.argv[1], 'w') as output:
    output.write(str(server.server_port))
server.serve_forever()
