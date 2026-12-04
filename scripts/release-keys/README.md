# Release keys

`scripts/check-release-tag.sh` accepts a release tag only if it is signed with one of the
OpenPGP public keys in this directory (`*.asc`). The release workflow runs that check before
it builds anything, so a tag signed with any other key is not released, even if GitHub shows
it as "Verified". GitHub shows that for every key registered to the tagger's account.

To add a key (RELEASING.md, "One-time setup"):

```bash
gpg --armor --export KEYID > scripts/release-keys/NAME.asc
gpg --show-keys --with-fingerprint scripts/release-keys/NAME.asc   # check what you added
```

Commit it through a pull request, like any other change. Add only keys that sign releases:
a key that lives on your own machine, protected by a passphrase. Not the key of an automated
or cloud session.

Release 1.0.0 (tag `v1.0.0`) was signed with the key that has this fingerprint:

    F4A5 65C0 CC93 4856 27A8  AA76 585B BCC5 601F A93C

To retire a key, delete its file. Tags that it signed stay valid as git objects, but
`check-release-tag.sh` no longer accepts them.
