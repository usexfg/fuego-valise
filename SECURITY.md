# Security Policy

Fuego Valise is a desktop/mobile wallet handling private keys, seed phrases, and
XFG/ΗΞΔŦ funds. Treat any issue that could lead to key or seed exposure, fund
loss, or a vulnerable cross-chain swap (HTLC/PTLC) as a security vulnerability.

## Reporting a vulnerability

Do not open a public GitHub issue for a security vulnerability.

Report privately via Discord (https://discord.gg/5UJcJJg, DM a maintainer) or
email the maintainers listed on https://usexfg.org.

Include:

- A description of the vulnerability and its impact (key exposure, fund loss, etc.)
- Steps to reproduce, or a proof of concept
- The affected platform (Android/iOS/macOS/Linux/Windows) and app version

## Scope

In scope: key/seed storage and the Rust FFI boundary (`fuego-ffi`), the DeXFG
atomic-swap flow, and any code path that signs a transaction or exposes a
private key to the Dart/Flutter layer.

Out of scope: the bundled `fuego-suite` submodule's own consensus code — report
those to `usexfg/fuego-suite` instead.

## Response

We aim to acknowledge reports within 7 days and to coordinate a fix and
disclosure timeline with the reporter before any public write-up.
