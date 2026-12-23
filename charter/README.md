# The FVLLMP Charter

**What it is:** the Charter that every owner of a machine in the FVLLMP federation accepts and signs, based on the
Universal Declaration of Human Rights. Agents in the Charter-based agent network accept it too. It is published here
until FVLLMP's own repository is public.

| File | What |
|---|---|
| `v1/CHARTER.md`, `v1/charter.json` | Version 1, in force since 1 November 2026, byte for byte |
| `charter_hash.py` | Recomputes a version's identity from its two files |
| `authority.json` | The Charter authority's public key (it publishes and signs releases, and nothing more) |
| `releases/<identity>.json` | The signed releases |
| `verify.sh` | Checks a release with python3 and openssl |

**The identity of a version** is:

```
SHA-256( "dgx-federation-charter\n"
         || SHA-256(CHARTER.md)
         || SHA-256(charter.json, canonical: sorted keys, no whitespace, UTF-8) )
```

Version 1 is `9ec14806151afae3aa51a8861ca4788cfe39727d32c22fab8d1f92f30daae3eb`.

**Which version applies between two parties:** the highest version both have accepted. Nobody can impose a version.

**Signatures are hybrid:** ECDSA P-256 and ML-DSA-65, and a release counts only when both verify.
- **The authority's identity** commits to both keys: `did:fvllmp:c0d5bf259420edee6972ae4ab22f5fb44ea17f3a31438fb772484bf3a7487a94`.
- **`verify.sh`** checks the P-256 half with openssl, and the whole hybrid item with `averato-pq-sign`, built by
  `native/build.sh`.

```
charter/verify.sh
```

## Licence

The Charter's text (`CHARTER.md` and `charter.json`, every version) is licensed under the Apache License 2.0, like the
rest of this repository: see `LICENSE` at its root. The licence is stated here, not in the Charter's files, because
any change to those files would change a version's identity and break its signatures.
