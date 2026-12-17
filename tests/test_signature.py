import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "app"))

from security import compute_signature, verify_signature


def test_valid_signature_matches():
    body = b'{"action": "push"}'
    sig = compute_signature(b"s3cret", body)
    assert verify_signature(b"s3cret", body, sig)


def test_wrong_secret_fails():
    body = b'{"action": "push"}'
    sig = compute_signature(b"other", body)
    assert not verify_signature(b"s3cret", body, sig)


def test_tampered_body_fails():
    sig = compute_signature(b"s3cret", b'{"action": "push"}')
    assert not verify_signature(b"s3cret", b'{"action": "delete"}', sig)


def test_missing_signature_fails():
    assert not verify_signature(b"s3cret", b'{"action": "push"}', None)
