# WDB release signing (public files)

- `allowed_signers`: the public key that signs application engine releases
  (`SHA256:RafFVR+a722RY6AO6Y/Wc21KZ92/c/67AcusQIitkYs`), in `ssh-keygen -Y verify` format.
- `revoked_keys`: release keys that must no longer be trusted (empty).

The private key is never in this repository. See
[docs/deployment-transparency/release-signing.md](../docs/deployment-transparency/release-signing.md)
and, to check a deployment yourself,
[docs/deployment-transparency/verify-engine.md](../docs/deployment-transparency/verify-engine.md).
