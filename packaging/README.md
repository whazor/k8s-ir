# Debian package and APT repository

The amd64 package targets Ubuntu 24.04. It installs `k8s-ir` and
`k8s-ir-prepare`, without a background service. It uses distribution libraries,
crun and iproute2. SQLite is compiled in because the server needs ordered
JSON aggregates.

## Build and verify

```bash
bazel build --define DEB_VERSION="$(cat packaging/version)" //packaging:apt
bash packaging/test.sh
```

The test uses a throwaway signing key and a clean Ubuntu container. It
installs the package via APT, checks SQL and downloads a pinned BusyBox
image. GitHub Actions also starts a Deployment using the installed package.

## Release

Update `packaging/version` before the release. Tag the tested commit with
`v` followed by that version. Download the matching workflow's `apt`
artifact and publish the .deb and `SHA256SUMS` from its directory on that
GitHub Release. Generate the checksums with `sha256sum *.deb > SHA256SUMS`.
The Action reads this version and verifies the download.

## Publish the flat repository

Keep the persistent signing key outside the checkout. After building, run
`bash packaging/sign.sh KEY_FINGERPRINT /tmp/apt-release` with a new output
directory. To sign the tested artifact instead, set `APT_INPUT` to its
extracted directory. The script exports the public key and signs the
Release metadata outside Bazel.

Serve the output at `https://k8s-ir.nanne.dev/apt/` independently of the
website build. Publish the package before the indexes and InRelease last.
Keep older versioned files available for clients with cached metadata.
Distribute the public key fingerprint independently before enabling clients.

Once published, place the verified public key at
`/etc/apt/keyrings/k8s-ir.gpg` and use this entry in
`/etc/apt/sources.list.d/k8s-ir.list`.

```text
deb [arch=amd64 signed-by=/etc/apt/keyrings/k8s-ir.gpg] https://k8s-ir.nanne.dev/apt/ ./
```
