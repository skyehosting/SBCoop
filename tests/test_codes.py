"""Invite and reply codes (spec 1.2.0 section 1, "Codes"), HMAC-SHA256 (RFC 4231 vectors), random hex,
the CONNECT auth block and PUNCH layouts, and the NAT flags verdicts, through the DLL's C test surface.

Every expectation comes from an independent Python implementation written from the spec (Crockford
Base32, CRC-16/CCITT-FALSE, the payload layouts, hmac.new), never from the DLL itself."""
from __future__ import annotations

import ctypes
import hashlib
import hmac
import os
import random
import re
import struct
import unittest
from typing import Optional, Tuple

from tests import native_dll
from tests.native_dll import ip_int, ip_text

DLL = native_dll.load()
needs_cores = unittest.skipIf(DLL is None or not hasattr(DLL, "sbcoop_c_core_new"),
                              "native/build/SBCoopNet.dll with the 1.2.0 cores not built")

ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
TOKEN = bytes.fromhex("1122334455667788")
OTHER_TOKEN = bytes.fromhex("8877665544332211")
ERRORS = {0: "", 1: "mistyped", 2: "newer_version", 3: "wrong_kind", 4: "tag_mismatch", 5: "bad_address"}


# ---- the reference implementation -------------------------------------------------------------------
def crc16(data: bytes) -> int:
    crc = 0xFFFF
    for byte in data:
        crc ^= byte << 8
        for _ in range(8):
            crc = ((crc << 1) ^ 0x1021) & 0xFFFF if crc & 0x8000 else (crc << 1) & 0xFFFF
    return crc


def base32(data: bytes) -> str:
    bits, count = int.from_bytes(data, "big"), len(data) * 8
    chars = (count + 4) // 5
    bits <<= chars * 5 - count
    return "".join(ALPHABET[(bits >> (5 * (chars - 1 - i))) & 31] for i in range(chars))


def unbase32(text: str, size: int) -> Optional[bytes]:
    chars = len(text)
    value = 0
    for c in text:
        value = (value << 5) | ALPHABET.index(c)
    pad = chars * 5 - size * 8
    if pad < 0 or value & ((1 << pad) - 1):
        return None
    return (value >> pad).to_bytes(size, "big")


def grouped(prefix: str, data: bytes) -> str:
    body = base32(data)
    return prefix + "".join("-" + body[i:i + 6] for i in range(0, len(body), 6))


def endpoint_bytes(ip: str, port: int) -> bytes:
    return struct.pack(">IH", ip_int(ip), port)


def invite_payload(pub=("0.0.0.0", 0), lan=("192.168.1.10", 25560), flags=0, token=TOKEN, kind=0x11) -> bytes:
    body = bytes([kind]) + endpoint_bytes(*pub) + endpoint_bytes(*lan) + bytes([flags]) + token
    return body + crc16(body).to_bytes(2, "big")


def reply_payload(pub=("203.0.113.60", 25562), lan=("10.0.0.20", 25562), flags=0, token=TOKEN, kind=0x12) -> bytes:
    body = bytes([kind]) + endpoint_bytes(*pub) + endpoint_bytes(*lan) + bytes([flags])
    body += hmac.new(token, b"SBA1" + body, hashlib.sha256).digest()[:4]
    return body + crc16(body).to_bytes(2, "big")


def normalize(code: str) -> str:
    return re.sub(r"[-\s]", "", code).upper().replace("O", "0").replace("I", "1").replace("L", "1")


def connect_tag(secret: bytes, kind: int, nonce: int, cookie: int, player: bytes, reserved: bytes = b"\0" * 8) -> bytes:
    message = b"SBC2" + bytes([kind]) + reserved + struct.pack(">II", nonce, cookie) + player
    return hmac.new(secret, message, hashlib.sha256).digest()[:16]


# ---- DLL wrappers -------------------------------------------------------------------------------------
def dll_hmac(key: bytes, data: bytes) -> bytes:
    out = ctypes.create_string_buffer(32)
    assert DLL.sbcoop_c_hmac_sha256(key, len(key), data, len(data), out) == 1
    return out.raw


def dll_invite(pub, lan, flags, token=TOKEN) -> str:
    out = ctypes.create_string_buffer(128)
    assert DLL.sbcoop_c_code_invite(ip_int(pub[0]), pub[1], ip_int(lan[0]), lan[1], flags, token, out, len(out)) > 0
    return out.value.decode()


def dll_reply(pub, lan, flags, token=TOKEN) -> str:
    out = ctypes.create_string_buffer(128)
    assert DLL.sbcoop_c_code_reply(ip_int(pub[0]), pub[1], ip_int(lan[0]), lan[1], flags, token, out, len(out)) > 0
    return out.value.decode()


def dll_decode(text: str, kind: int, token: Optional[bytes] = None) -> Tuple[str, tuple]:
    pub_ip, pub_port, lan_ip, lan_port, flags = (ctypes.c_uint32(), ctypes.c_int(), ctypes.c_uint32(), ctypes.c_int(),
                                                 ctypes.c_int())
    token_out = ctypes.create_string_buffer(8)
    r = DLL.sbcoop_c_code_decode(text.encode(), kind, token, ctypes.byref(pub_ip), ctypes.byref(pub_port),
                                 ctypes.byref(lan_ip), ctypes.byref(lan_port), ctypes.byref(flags), token_out)
    fields = ((ip_text(pub_ip.value), pub_port.value), (ip_text(lan_ip.value), lan_port.value), flags.value,
              token_out.raw)
    return ERRORS[r], fields


def dll_read(text: str) -> Tuple[str, str, str]:
    kind, summary, err = (ctypes.create_string_buffer(64), ctypes.create_string_buffer(512),
                          ctypes.create_string_buffer(64))
    DLL.sbcoop_c_code_read(text.encode(), kind, 64, summary, 512, err, 64)
    return kind.value.decode(), summary.value.decode(), err.value.decode()


def dll_connect(kind: int, nonce: int, cookie: int, secret: bytes, player: bytes) -> bytes:
    out = ctypes.create_string_buffer(64)
    assert DLL.sbcoop_c_make_connect(kind, nonce, cookie, secret, len(secret), player, out, 64) == 64
    return out.raw


@needs_cores
class HmacTest(unittest.TestCase):
    """HMAC-SHA256 through Windows CNG, against RFC 4231 and Python's hmac."""

    VECTORS = [  # RFC 4231 test cases 1-4, 6, 7 (case 5 is below: truncated output)
        (b"\x0b" * 20, b"Hi There", "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7"),
        (b"Jefe", b"what do ya want for nothing?", "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"),
        (b"\xaa" * 20, b"\xdd" * 50, "773ea91e36800e46854db8ebd09181a72959098b3ef8c122d9635514ced565fe"),
        (bytes(range(1, 26)), b"\xcd" * 50, "82558a389a443c0ea4cc819899f2083a85f0faa3e578f8077a2e3ff46729665b"),
        (b"\xaa" * 131, b"Test Using Larger Than Block-Size Key - Hash Key First",
         "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54"),
        (b"\xaa" * 131, b"This is a test using a larger than block-size key and a larger than block-size data. The key "
                        b"needs to be hashed before being used by the HMAC algorithm.",
         "9b09ffa71b942fcb27635fbcd5b0e944bfdc63644f0713938a7f51535c3a35e2"),
    ]

    def test_rfc4231_vectors(self):
        for key, data, want in self.VECTORS:
            self.assertEqual(dll_hmac(key, data).hex(), want)
            self.assertEqual(hmac.new(key, data, hashlib.sha256).hexdigest(), want, "the vector itself")

    def test_rfc4231_case_5_truncated_to_128_bits(self):
        self.assertEqual(dll_hmac(b"\x0c" * 20, b"Test With Truncation")[:16].hex(), "a3b6167473100ee06e0c796c2955552b")

    def test_random_keys_and_messages_match_python(self):
        rng = random.Random(4231)
        for _ in range(200):
            key = bytes(rng.randrange(256) for _ in range(rng.randrange(1, 140)))
            data = bytes(rng.randrange(256) for _ in range(rng.randrange(0, 300)))
            self.assertEqual(dll_hmac(key, data), hmac.new(key, data, hashlib.sha256).digest())

    def test_empty_key_is_the_zero_block(self):
        self.assertEqual(dll_hmac(b"", b"abc"), hmac.new(b"", b"abc", hashlib.sha256).digest())

    def test_constant_time_equal(self):
        a = os.urandom(16)
        self.assertEqual(DLL.sbcoop_c_constant_time_equal(a, a, 16), 1)
        for i in (0, 7, 15):
            b = bytearray(a)
            b[i] ^= 1
            self.assertEqual(DLL.sbcoop_c_constant_time_equal(a, bytes(b), 16), 0, "differs at byte %d" % i)
        self.assertEqual(DLL.sbcoop_c_constant_time_equal(b"", b"", 0), 1)


@needs_cores
class RandomHexTest(unittest.TestCase):
    """SBNet_RandomHex(bytes): BCryptGenRandom, bytes 1..32."""

    def hex(self, n: int) -> str:
        out = ctypes.create_string_buffer(128)
        DLL.sbcoop_c_random_hex(n, out, len(out))
        return out.value.decode()

    def test_lengths_and_alphabet(self):
        for n in (1, 8, 16, 32):
            value = self.hex(n)
            self.assertRegex(value, r"^[0-9a-f]{%d}$" % (2 * n))

    def test_values_differ(self):
        self.assertEqual(len({self.hex(8) for _ in range(50)}), 50)

    def test_out_of_range_gives_nothing(self):
        for n in (0, -1, 33, 1000):
            self.assertEqual(self.hex(n), "", n)


@needs_cores
class CrockfordAndCrcTest(unittest.TestCase):
    def test_crc16_ccitt_false_check_value(self):
        self.assertEqual(DLL.sbcoop_c_crc16(b"123456789", 9), 0x29B1)
        self.assertEqual(crc16(b"123456789"), 0x29B1)

    def test_crc16_matches_reference(self):
        rng = random.Random(16)
        for _ in range(100):
            data = os.urandom(rng.randrange(0, 40))
            self.assertEqual(DLL.sbcoop_c_crc16(data, len(data)), crc16(data))

    def test_base32_matches_reference_and_skips_i_l_o_u(self):
        out = ctypes.create_string_buffer(256)
        for size in (0, 1, 5, 19, 20, 24, 37):
            data = os.urandom(size)
            DLL.sbcoop_c_base32(data, size, out, len(out))
            self.assertEqual(out.value.decode(), base32(data))
            self.assertFalse(set(out.value.decode()) & set("ILOU"))


@needs_cores
class InviteCodeTest(unittest.TestCase):
    PUB, LAN = ("198.51.100.20", 25560), ("192.168.1.10", 25560)

    def test_layout_round_trip(self):
        code = dll_invite(self.PUB, self.LAN, 53)
        self.assertRegex(code, r"^SBJ1(-[0-9A-HJKMNP-TV-Z]{6}){6}-[0-9A-HJKMNP-TV-Z]{3}$")
        self.assertEqual(code, grouped("SBJ1", invite_payload(self.PUB, self.LAN, 53)), "the spec's byte layout")
        self.assertEqual(dll_decode(code, 1), ("", (self.PUB, self.LAN, 53, TOKEN)))

    def test_lan_only_invite(self):
        code = dll_invite(("0.0.0.0", 0), self.LAN, 8)
        self.assertEqual(dll_decode(code, 1)[0], "")
        self.assertEqual(dll_decode(code, 1)[1][0], ("0.0.0.0", 0))

    def test_typing_is_forgiving(self):
        code = dll_invite(self.PUB, self.LAN, 5)
        sloppy = code.lower().replace("-", " ")
        sloppy = sloppy.replace("0", "o").replace("1", "l")  # O for 0, l for 1, and the prefix in lower case
        self.assertEqual(dll_decode(sloppy, 1), dll_decode(code, 1))
        self.assertEqual(dll_decode(normalize(code), 1), dll_decode(code, 1), "no dashes at all")
        self.assertEqual(dll_decode(" " + code.replace("-", "- ") + " ", 1)[0], "")

    def test_mistyped(self):
        code = dll_invite(self.PUB, self.LAN, 5)
        chars = list(code)
        last = len(chars) - 2
        chars[last] = "Z" if chars[last] != "Z" else "Y"  # one character off: the CRC catches it
        for bad in ["".join(chars), code[:-1], code + "0", code.replace(code[10], "U"), "", "hello", "SBJ1",
                    "SBJ0" + code[4:], "x" * 300, code + "-" + "0" * 300]:
            self.assertEqual(dll_decode(bad, 1)[0], "mistyped", bad[:60])

    def test_padding_bits_must_be_zero(self):
        payload = invite_payload(self.PUB, self.LAN, 5)
        code = grouped("SBJ1", payload)
        body = normalize(code)[4:]
        value = ALPHABET.index(body[-1]) | 1  # a stray bit in the 3 padding bits
        self.assertEqual(dll_decode("SBJ1" + body[:-1] + ALPHABET[value], 1)[0], "mistyped")

    def test_newer_version(self):
        payload = invite_payload(self.PUB, self.LAN, 5)
        self.assertEqual(dll_decode(grouped("SBJ2", payload), 1)[0], "newer_version", "a newer prefix")
        self.assertEqual(dll_decode(grouped("SBJ1", invite_payload(self.PUB, self.LAN, 5, kind=0x21)), 1)[0],
                         "newer_version", "a newer payload kind with a good CRC")
        self.assertEqual(dll_decode(grouped("SBJ1", invite_payload(self.PUB, self.LAN, 0x45)), 1)[0], "newer_version",
                         "flags bits 6-7")

    def test_wrong_kind(self):
        invite = dll_invite(self.PUB, self.LAN, 5)
        reply = dll_reply(self.PUB, self.LAN, 5)
        self.assertEqual(dll_decode(invite, 2, TOKEN)[0], "wrong_kind", "an invite where a reply is expected")
        self.assertEqual(dll_decode(reply, 1)[0], "wrong_kind", "a reply where an invite is expected")
        self.assertEqual(dll_decode(grouped("SBJ1", invite_payload(self.PUB, self.LAN, 5, kind=0x12)), 1)[0],
                         "wrong_kind", "a reply's kind byte under the invite prefix")

    def test_bad_address(self):
        cases = [(("0.0.0.0", 0), ("0.0.0.0", 0)), (("0.0.0.0", 25560), self.LAN), (self.PUB, ("224.0.0.5", 25560)),
                 (("255.255.255.255", 25560), self.LAN), (("198.51.100.20", 0), self.LAN), (("0.1.2.3", 80), self.LAN)]
        for pub, lan in cases:
            self.assertEqual(dll_decode(grouped("SBJ1", invite_payload(pub, lan, 5)), 1)[0], "bad_address", (pub, lan))

    def test_reply_layout_and_tag(self):
        pub, lan = ("203.0.113.60", 25562), ("10.0.0.20", 25562)
        code = dll_reply(pub, lan, 5)
        self.assertRegex(code, r"^SBA1(-[0-9A-HJKMNP-TV-Z]{6}){5}-[0-9A-HJKMNP-TV-Z]{2}$")
        self.assertEqual(code, grouped("SBA1", reply_payload(pub, lan, 5)), "tag = HMAC(token, 'SBA1' | bytes 0..13)")
        error, fields = dll_decode(code, 2, TOKEN)
        self.assertEqual((error, fields[:3]), ("", (pub, lan, 5)))
        self.assertEqual(dll_decode(code, 2, OTHER_TOKEN)[0], "tag_mismatch", "a reply made for another invite")
        self.assertEqual(dll_decode(code, 2, None)[0], "", "unverified reading (SBNet_ReadCode)")
        self.assertEqual(dll_decode(grouped("SBA1", reply_payload(pub, lan, 5, token=OTHER_TOKEN)), 2, TOKEN)[0],
                         "tag_mismatch")

    def test_reply_crc_is_checked_before_the_tag(self):
        code = normalize(dll_reply(("203.0.113.60", 25562), ("10.0.0.20", 25562), 5))
        broken = code[:10] + ("A" if code[10] != "A" else "B") + code[11:]
        self.assertEqual(dll_decode(broken, 2, TOKEN)[0], "mistyped")

    def test_read_code_names_the_kind_and_masks_addresses(self):
        kind, summary, err = dll_read(dll_invite(self.PUB, self.LAN, 53))
        self.assertEqual((kind, err), ("invite", ""))
        self.assertIn("198.51.x.x:25560", summary)
        self.assertIn("mapping endpoint-independent", summary)
        self.assertNotIn("198.51.100.20", summary)
        self.assertNotIn("192.168.1.10", summary)
        kind, summary, err = dll_read(dll_reply(("203.0.113.60", 25562), ("10.0.0.20", 25562), 2))
        self.assertEqual((kind, err), ("reply", ""))
        self.assertIn("203.0.x.x", summary)
        self.assertEqual(dll_read("SBJ1-AAAAAA")[0:3:2], ("invite", "mistyped"))
        self.assertEqual(dll_read("nothing")[0:3:2], ("", "mistyped"))

    def test_log_form_keeps_only_the_last_four(self):
        code = dll_invite(self.PUB, self.LAN, 53)
        out = ctypes.create_string_buffer(64)
        DLL.sbcoop_c_code_log_form(code.encode(), out, 64)
        shown = out.value.decode("utf-8")
        self.assertEqual(shown, "SBJ1-…-" + normalize(code)[-4:])

    def test_dll_codes_decode_with_the_reference(self):
        rng = random.Random(7)
        for _ in range(50):
            pub = (ip_text(rng.randrange(1 << 24, 223 << 24)), rng.randrange(1, 65536))
            lan = ("10.%d.%d.%d" % (rng.randrange(256), rng.randrange(256), rng.randrange(1, 255)), rng.randrange(1, 65536))
            flags, token = rng.randrange(64), os.urandom(8)
            payload = unbase32(normalize(dll_invite(pub, lan, flags, token))[4:], 24)
            self.assertEqual(payload, invite_payload(pub, lan, flags, token))


@needs_cores
class ConnectLayoutTest(unittest.TestCase):
    """CONNECT is still exactly 64 bytes; the auth block (spec section 1) sits in bytes 13..46."""

    PLAYER = bytes.fromhex("a1b2c3d4e5f60718")

    def test_invite_kind_layout_and_tag(self):
        c = dll_connect(1, 0xCAFEBABE, 0x01020304, TOKEN, self.PLAYER)
        self.assertEqual(c[:13], bytes([0x10]) + b"SBC" + bytes([2]) + struct.pack(">II", 0xCAFEBABE, 0x01020304),
                         "bytes 0..12 as 1.1.0 reads them")
        self.assertEqual(c[13], 1)
        self.assertEqual(c[14:22], b"\0" * 8)
        self.assertEqual(c[22:38], connect_tag(TOKEN, 1, 0xCAFEBABE, 0x01020304, self.PLAYER))
        self.assertEqual(c[38], 0)
        self.assertEqual(c[39:47], self.PLAYER)
        self.assertEqual(c[47:], b"\0" * 17)

    def test_local_kind_uses_the_16_byte_key(self):
        key = os.urandom(16)
        c = dll_connect(3, 7, 9, key, self.PLAYER)
        self.assertEqual(c[13], 3)
        self.assertEqual(c[22:38], connect_tag(key, 3, 7, 9, self.PLAYER))

    def test_kind_zero_has_no_tag(self):
        c = dll_connect(0, 7, 0, b"", self.PLAYER)
        self.assertEqual((c[13], c[22:38], c[39:47]), (0, b"\0" * 16, self.PLAYER))

    def test_tag_covers_every_field(self):
        c = dll_connect(1, 0x11111111, 0x22222222, TOKEN, self.PLAYER)
        self.assertEqual(DLL.sbcoop_c_connect_tag_valid(c, 64, TOKEN, 8), 1)
        self.assertEqual(DLL.sbcoop_c_connect_tag_valid(c, 64, OTHER_TOKEN, 8), 0, "another token")
        for offset in [5, 9, 13, 14, 21, 22, 37, 39, 46]:  # nonce, cookie, kind, reserved, tag, player id
            bad = bytearray(c)
            bad[offset] ^= 0x40
            self.assertEqual(DLL.sbcoop_c_connect_tag_valid(bytes(bad), 64, TOKEN, 8), 0, "byte %d" % offset)
        flags_changed = bytearray(c)
        flags_changed[38] = 1
        self.assertEqual(DLL.sbcoop_c_connect_tag_valid(bytes(flags_changed), 64, TOKEN, 8), 1, "byte 38 is not covered")
        self.assertEqual(DLL.sbcoop_c_connect_tag_valid(c[:63], 63, TOKEN, 8), -1, "shorter than 64: not a CONNECT")
        self.assertEqual(DLL.sbcoop_c_connect_tag_valid(b"\x10SBX" + c[4:], 64, TOKEN, 8), -1)

    def test_punch_layout(self):
        out = ctypes.create_string_buffer(64)
        self.assertEqual(DLL.sbcoop_c_make_punch(0x01020304, out, 64), 24)
        self.assertEqual(out.raw[:24], bytes([0x14]) + b"SBP" + bytes([2]) + b"\0" * 8 + struct.pack(">I", 0x01020304)
                         + b"\0" * 7)


@needs_cores
class NatVerdictTest(unittest.TestCase):
    def verdicts(self, host: int, joiner: int) -> Tuple[str, str]:
        pair, reconnect = ctypes.create_string_buffer(256), ctypes.create_string_buffer(256)
        self.assertEqual(DLL.sbcoop_c_nat_verdicts(host, joiner, pair, 256, reconnect, 256), 1)
        return pair.value.decode(), reconnect.value.decode()

    def test_flags_byte(self):
        out = ctypes.create_string_buffer(256)
        DLL.sbcoop_c_nat_describe(0x35, out, 256)  # EIM, port kept, filtering address and port
        self.assertEqual(out.value.decode(), "mapping endpoint-independent, port kept, filtering address and port")
        DLL.sbcoop_c_nat_describe(0x08, out, 256)
        self.assertTrue(out.value.decode().startswith("LAN only"))
        self.assertEqual(DLL.sbcoop_c_nat_describe(0x40, out, 256), -1, "bits 6-7 are a newer layout")

    def test_pair_verdict_only_for_apdf_host_and_edm_joiner(self):
        fails = "a direct link will not work for this pair: try another network, let the other one host, or use a VPN"
        self.assertEqual(self.verdicts(0x35, 0x02)[0], fails)
        for host, joiner in [(0x35, 0x01), (0x25, 0x02), (0x15, 0x02), (0x05, 0x02), (0x35, 0x00), (0x35, 0x03)]:
            self.assertEqual(self.verdicts(host, joiner)[0], "", (host, joiner))

    def test_reconnect_verdict(self):
        self.assertEqual(self.verdicts(0x35, 0x05)[1], "auto-reconnect should work next session", "both keep ports")
        self.assertEqual(self.verdicts(0x21, 0x02)[1], "auto-reconnect should work next session", "host filters by address")
        self.assertEqual(self.verdicts(0x31, 0x01)[1], "each session needs a reply code")
        self.assertEqual(self.verdicts(0x35, 0x00)[1], "", "the joiner's mapping is not known")
        self.assertEqual(self.verdicts(0x08, 0x05)[1], "", "LAN only")


if __name__ == "__main__":
    unittest.main()
