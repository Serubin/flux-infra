# Authentik

Sign-in flows, groups and app definitions are blueprints under `blueprints/`.

Admins (superusers and the `Ops` group) must sign in with a passkey. The rule lives in `blueprints/flows/flows.blueprint.yaml`, and `scripts/test-authentik-admin-passkey.sh` tests it.

A plain `git revert` does not switch the rule off, because Authentik keeps objects whose blueprint entries are removed.

The rollout and back-out steps are in the private ops repo.
