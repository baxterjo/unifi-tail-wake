#!/usr/bin/env python3
"""Assert live HTTP behavior and capture the real UDP broadcast inside Docker."""

from http.client import HTTPConnection
import json
import socket
import sys

PORT = 9321
URL = "/v1/wake/cachyos"
PACKET = b"\xff" * 6 + bytes.fromhex("02123456789a") * 16


def request(headers=None):
    """POST a wake request with optional headers; return its status and body."""
    connection = HTTPConnection("127.0.0.1", 8787, timeout=3)
    try:
        connection.request("POST", URL, headers={"X-Wake": "1", **(headers or {})})
        response = connection.getresponse()
        return response.status, response.read()
    finally:
        connection.close()


def expect_silence(receiver):
    """Fail if the bound UDP receiver sees a rejected request emit a packet."""
    receiver.settimeout(0.2)
    try:
        receiver.recv(1024)
    except TimeoutError:
        return
    raise AssertionError("rejected HTTP request emitted a datagram")


def main(lan_ip, allowed_user):
    """Verify loopback, authorization for allowed_user, and broadcast from lan_ip."""
    try:
        with socket.create_connection((lan_ip, 8787), timeout=1):
            raise AssertionError("wake backend is reachable through the LAN IP")
    except ConnectionRefusedError:
        pass

    # Listen before invoking HTTP so a fast broadcast cannot be missed.
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as receiver:
        receiver.bind(("0.0.0.0", PORT))
        assert request()[0] == 403
        expect_silence(receiver)

        # Supply identities directly to stand in for the trusted proxy.
        rejected_user = (
            "denied@example.com"
            if allowed_user == "operator@example.com"
            else "operator@example.com"
        )
        assert request({"Tailscale-User-Login": rejected_user})[0] == 403
        expect_silence(receiver)
        identity = {"Tailscale-User-Login": allowed_user}
        status, body = request(identity)
        assert status == 200, (status, body)
        assert json.loads(body) == {"status": "sent", "alias": "cachyos"}
        receiver.settimeout(3)
        packet, (source, _) = receiver.recvfrom(1024)
        assert source == lan_ip, source
        assert packet == PACKET, packet.hex()

        # An immediate repeat must not emit a second broadcast.
        assert request(identity)[0] == 429
        expect_silence(receiver)


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])
