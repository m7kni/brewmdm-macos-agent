# Release reset and recovery

Use the shipped uninstaller for a complete endpoint reset. It stops the fixed
services, restores the recorded Homebrew ownership, removes the service
account and state, and removes the device identity private key from the
**System keychain** at `/Library/Keychains/System.keychain`.

```sh
sudo "/Library/Application Support/BrewMDM/brewmdm-uninstall"
```

The uninstaller removes only the private key whose
`kSecAttrApplicationTag` is `<prefix>.root-helper.device-identity.v1`, using `uk.brewmdm` for
test builds and `app.brewmdm` for production builds. It
opens the System keychain and supplies it as `kSecMatchSearchList`; the normal
keychain search list, the key label, and the application label do not locate
this item. A missing item (`errSecItemNotFound`, `-25300`) is already a
successful reset.

If recovery is needed from a package that predates this removal, run this
verified Keychain Services command as root. It does not search, list, export,
or alter any other System-keychain item. `swift` is supplied by Xcode or the
Command Line Tools.

```sh
sudo /usr/bin/swift - <<'SWIFT'
import Foundation
import Security

let applicationTag = Data("<prefix>.root-helper.device-identity.v1".utf8)
var keychain: SecKeychain?
guard SecKeychainOpen("/Library/Keychains/System.keychain", &keychain) == errSecSuccess,
      let keychain
else { exit(1) }

let query: [CFString: Any] = [
    kSecClass: kSecClassKey,
    kSecAttrApplicationTag: applicationTag,
    kSecMatchSearchList: [keychain] as CFArray,
]
let status = SecItemDelete(query as CFDictionary)
guard status == errSecSuccess || status == errSecItemNotFound else { exit(1) }
SWIFT
```

Do not substitute a `security delete-key` command: that subcommand does not
exist. After manual recovery, install the current package and enrol again; a
fresh identity key is created by the signing-only root helper when it is next
needed.
