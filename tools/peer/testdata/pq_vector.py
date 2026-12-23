# The expected value of TestPQDerivationVector, computed independently of the
# Go code: HKDF-SHA256 and AES-256-GCM from Python's cryptography package.
import base64
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.hashes import SHA256
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

shared = bytes(range(32))
K = b"0123456789abcdef"
info = b"apm-agent-pq|link-1|AA:BB|CC:DD|agent>phone|agent"
key = HKDF(algorithm=SHA256(), length=32, salt=K, info=info).derive(shared)
nonce = bytes(4) + (0).to_bytes(8, "big")
print(base64.b64encode(AESGCM(key).encrypt(nonce, b'{"type":"reply"}', None)).decode())
