"""Shared, DNS-free loopback binding for the protocol fixtures."""
import faulthandler
from http.server import ThreadingHTTPServer
from pathlib import Path
from socketserver import TCPServer
import sys


class LoopbackServer(ThreadingHTTPServer):
    def server_bind(self):
        # HTTPServer normally resolves a server FQDN during bind. These mocks
        # only listen on 127.0.0.1 and never need a name or external resolver.
        TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address


def serve(handler):
    faulthandler.dump_traceback_later(10)
    with LoopbackServer(("127.0.0.1", 0), handler) as server:
        Path(sys.argv[1]).write_text(str(server.server_port))
        faulthandler.cancel_dump_traceback_later()
        server.serve_forever()
