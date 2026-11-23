# Pre-dev test review: secretbox-v2
VERDICT: 0 MAJOR, 6 MINOR, 6 INFO. All ACs AC1-AC7 covered (secret_box_test.exs 70 tests, crypto_aad_test.exs 22 tests; 67 red).

MINOR
- M1 kid / HKDF info definitions are only in test moduledoc -> copied to story Dev Notes (normative).
- M2 no test for duplicate keyring entry (current also in PREVIOUS) / kid collision. Dev: dedupe keyring by kid; add small test.
- M3 AC7 error-tuple inspect test is partly tautological; raised-message/File.Error tests are the real guard. Optional: also assert FunctionClauseError/File.Error messages, unreadable PREVIOUS_FILE.
- M4 rewrap/2 cannot bind a v1 blob to a location (v1 never had aad). DECISION: rewrap(blob, aad: x, from_aad: y); v1 blobs are always decrypted with empty AAD; for v2 blobs from_aad defaults to aad. New blob is encrypted with aad. Add tests (adjust any test pinning the opposite behaviour, and flag it).
- M5 v1 + keyring unspecified. DECISION: v1 has no kid, so v1 decrypt tries current key then each previous key (explicit, bounded keyring; v2 still selects strictly by kid, no guessing). Add tests.
- M6 AC6 raise-ordering: with no root secret, decrypt/1 on garbage/nil is untested. Dev: pin deliberately (raise before parsing for any binary; non-binary -> {:error,:decrypt_failed} acceptable) and add test; unreadable PREVIOUS_FILE raises File.Error.

INFO: I1 capture_log global; I2 brittle static grep for Logger; I3 exception types pinned; I4 untested: uppercase v2 hex, non-binary aad, mixed separators, unreadable PREVIOUS_FILE; I5 aad guard not tested for Crypto; I6 some Crypto regression tests are green in red phase (intentional).
