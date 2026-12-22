"""Encryption of the UnboundDrive app, so files uploaded here open in the app.

Counterparts: lib/core/security/argon2id_kdf.dart, hardware_security_manager.dart
and zero_knowledge_crypto.dart. Both sides are tested against the same values.
"""

import hashlib
import hmac
import os
import re

from cryptography.hazmat.primitives import padding
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes

MAGIC = b"UBD1"
HEADER_SIZE = 4 + 16 + 32  # magic, IV, HMAC


def account_salt(phone: str) -> bytes:
    digits = re.sub(r"\D", "", phone)
    return hashlib.sha256(f"unbounddrive_v2_salt:{digits}".encode()).digest()


def derive_key(passphrase: str, phone: str, blocks: int = 2048, passes: int = 2) -> bytes:
    """The app's own memory-mixing derivation. Its code calls it Argon2id, but it is not RFC 9106."""
    seed = hmac.new(account_salt(phone), passphrase.encode("utf-8"), hashlib.sha512).digest()
    memory = [int.from_bytes(hashlib.sha512(seed + i.to_bytes(4, "big")).digest(), "big") for i in range(blocks)]
    for _ in range(passes):
        for i in range(blocks):
            previous = memory[i - 1]  # i == 0 wraps around to the last block
            head = previous.to_bytes(64, "big")
            reference = memory[(head[0] | head[1] << 8) % blocks]
            mixed = memory[i] ^ previous ^ reference
            memory[i] = int.from_bytes(hashlib.sha512(mixed.to_bytes(64, "big")).digest(), "big")
    final = 0
    for block in memory:
        final ^= block
    return hashlib.sha256(final.to_bytes(64, "big")).digest()


def sealed_size(size: int) -> int:
    return HEADER_SIZE + (size // 16 + 1) * 16


def seal(payload: bytes, key: bytes) -> bytes:
    iv = os.urandom(16)
    padder = padding.PKCS7(128).padder()
    encryptor = Cipher(algorithms.AES(key), modes.CBC(iv)).encryptor()
    ciphertext = encryptor.update(padder.update(payload) + padder.finalize()) + encryptor.finalize()
    return MAGIC + iv + hmac.new(key, iv + ciphertext, hashlib.sha256).digest() + ciphertext


def unseal(envelope: bytes, key: bytes) -> bytes:
    """Raises ValueError if the key is wrong or the data was changed."""
    if len(envelope) < HEADER_SIZE or envelope[:4] != MAGIC:
        raise ValueError("not an UnboundDrive envelope")
    iv, signature, ciphertext = envelope[4:20], envelope[20:52], envelope[52:]
    if not hmac.compare_digest(signature, hmac.new(key, iv + ciphertext, hashlib.sha256).digest()):
        raise ValueError("wrong passphrase or damaged data")
    decryptor = Cipher(algorithms.AES(key), modes.CBC(iv)).decryptor()
    unpadder = padding.PKCS7(128).unpadder()
    return unpadder.update(decryptor.update(ciphertext) + decryptor.finalize()) + unpadder.finalize()
