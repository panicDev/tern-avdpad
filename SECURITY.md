# Security Policy

## Supported versions

| Version | Supported |
| :--- | :--- |
| 0.2.x | :white_check_mark: |
| < 0.2 | :x: |

The plugin is distributed from this repository, so the newest tagged release and `main` are the two things under
maintenance.

## Reporting a vulnerability

Do not open a public issue. Report privately through GitHub:

**https://github.com/panicDev/tern-avdpad/security/advisories/new**

If you cannot use that form, email **musthofaaliu@gmail.com** with `tern-avdpad security` in the subject.

Include:

- The kind of problem, in one sentence.
- The affected file and the commit, tag, or release you tested.
- Steps to reproduce, and a proof of concept if you have one.
- What an attacker gains, and what access they need to start.

Expect an acknowledgment within 48 hours and a status update within a week. You will be credited in the advisory
unless you ask not to be.

## Scope

In scope:

- The screen bridge exposing its HTTP page or WebSocket beyond loopback, bypassing the session token, or accepting a
  foreign origin.
- A crafted device id, AVD name, system image URL, or bridge event that escapes the expected path, runs an unintended
  command, or corrupts Tern's plugin data.
- The optional apksim engine leaking its token or catalog path, mounting unintended host paths, or exposing its port
  beyond loopback.
- A dependency vulnerability reachable through the plugin's inputs.
- Any committed credential or private path in this repository.

Out of scope:

- Tern itself. Report that to the Tern maintainers.
- Android Studio, the Android SDK, the emulator, or `adb`. Report those upstream.
- apksim upstream. Report that to its maintainers.
- A local user intentionally running arbitrary commands with their own privileges.
- A leaked token on your own machine after you shared it in a log or issue. Rotate or restart the affected local
  process and check your shell history.

## How secrets are handled

The bridge generates a 32-character token for each session, binds its HTTP and WebSocket server to `127.0.0.1`, and
checks the token on every page and socket request. The token and port are kept in Tern's plugin data state so a
reload can resume the same bridge address.

The optional apksim engine generates or reuses a local token under Tern's plugin data directory, mounts that token
read-only into a container when Docker or Podman is used, and binds its port to loopback.

This repository contains no API keys, bridge tokens, or apksim tokens. Do not commit one.

## Best practices for contributors

- Never commit a token, a credential, or a real device log with private paths. Use synthetic fixtures in tests.
- Keep bridge and apksim ports on loopback. Accepting remote traffic is a design change, not a bug fix.
- Treat every emulator response, APK path, catalog line, and bridge event as untrusted input before it reaches a shell
  command, a file path, or a Tern UI node.
- Run `sh scripts/check.sh` before opening a pull request.
