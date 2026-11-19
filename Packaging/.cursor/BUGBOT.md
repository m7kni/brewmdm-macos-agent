# Review the macOS package boundary

- Review the exact files, service identities and permissions the staged package installs. Keep root-only provenance and the uninstaller's restoration of recorded ownership tied to the staged payload.
- Preserve the separation between ad-hoc structural checks and the owner-run production signing and notarisation path. Review version, build variant and release metadata together with the manifested artifact identity.
- For endpoint update metadata, preserve the signed artifact digest, version floor and explicit rollback authorization. Check that the package and update manifest refer to the same build.
