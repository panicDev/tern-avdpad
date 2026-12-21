## What changes for the user

<!-- One paragraph. What does someone notice after this lands? Before/after is enough. -->

## What changes internally

<!-- The shape of the change: which file, which function, which state. Skip if obvious. -->

## Related issue

Closes #

## Type

- [ ] Bug fix
- [ ] New feature
- [ ] Breaking change to a documented behavior
- [ ] Refactor with no behavior change
- [ ] Docs only

## Checks

- [ ] `sh scripts/check.sh`
- [ ] `python3 scripts/live-check.py --avd <name>` (only if capture, encoding, or input changed)
- [ ] `python3 scripts/apksim-check.py --apk <path>` (only if apksim changed)

## Rules this touches

- [ ] Bridge artifacts stay outside the plugin directory
- [ ] `plugin.toml` and `native/Cargo.toml` versions move together for a release
- [ ] No token, credential, or personal absolute path is committed
- [ ] New behavior has a test that fails without the change

## Screen evidence

<!-- For a panel or screen change, paste the rendered tree or a screenshot. Redact tokens and personal paths. -->
