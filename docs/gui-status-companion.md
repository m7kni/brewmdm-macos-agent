---
kind: explanation
reader: operator
---

# GUI status companion

`BrewMDM.app` is the signed, company-portal style user tool for the Mac on which it runs. It started as a status view and may gain write actions. It renders the closed daemon enrolment state and, while approval is pending, the daemon-provided locator presentation. It is not an Owner console or a second frontend.

The Owner web UI remains the tenant-scoped authority for passkey-backed administration, device lifecycle, policy authoring, target selection, remote operations, audit, and fleet views. The app neither acquires nor carries Owner sessions, passkeys, CSRF material, device-session credentials, policy contents, operation authority, audit data, or raw endpoint output.

## Local boundary

The app validates its own `<prefix>.app` code identity, then connects only to the daemon's status Mach service while pinning `<prefix>.daemon`. `<prefix>` is `uk.brewmdm` for test and `app.brewmdm` for production. Same-Team code-signing admission grants local readership only. Invalid or unavailable status information is presented as unavailable.

The app may gain write actions, but never a path of its own. Any write is a request sent over an existing bounded channel to the daemon, which decides it under its own policy; the app adds no new privilege path and no new mach service. It never executes commands itself: it does not invoke Homebrew, a shell, launchd, the daemon executable, or the containment executable, and it does not read or write policy, journal, enrolment, report-latch, root-key, or session state directly. The root helper still signs and does nothing else. A new user action that mutates state, contacts a new peer, acquires or handles credentials, or sends anything off this Mac requires its own reviewed authority contract. Actions confined to what the app already holds and already shows — copying displayed status to the clipboard, opening a local view, filtering a list — do not.

It does not connect to either root-helper service. The root helper remains restricted to its closed status and device-identity signing surfaces; the GUI is not a device-identity signing peer.

Remote operation handling remains outside the GUI. Offers, acknowledgement, start, output, result, journal, and containment-report work continue through the typed containment coordinator, its invocation gate, and the pending-report latch.

## Self-service catalogue submission

The one write the app makes today is a self-service request. The app reads the policy-derived catalogue through the daemon, and the user may ask to install a listed package or to have a package added to the catalogue (with a justification). Each is a typed request over the existing status Mach service. Only the app's own code identity, pinned by the daemon as its mutation client, is admitted for it; the CLI is not, and a peer the daemon has not admitted gets a denied reply.

The daemon validates the request, adds the local macOS user it learned from the XPC peer, and submits it to the control plane over its own device session, keyed by the request's UUID as an idempotency key. The app never holds that session, the control plane's origin or any credential. The control plane decides: the reply to the app is only an outcome (accepted, denied, conflict, rate limited or unavailable). The app executes nothing, and an accepted request does not run Homebrew in the app or the daemon. Any Homebrew package change that follows is an ordinary policy-admitted remote operation through the containment coordinator, which still refuses a cask install.

The **Packages and App Store** list works the same way. It shows signed packages, and App Store apps that the organisation has licensed and made optional for this Mac, each with the state of any request. A request names only the item and the offer it was shown, and for a signed package also the revision. The control plane decides it, and any install then reaches the Mac through device management, not through this app or the daemon. The daemon asks for a page that holds both kinds of item. A control plane that does not support App Store items refuses that page, and the daemon then asks again for signed packages alone.

Each row also says whether this Mac has the app, from the inventory the control plane holds. The control plane decides; the app never compares versions. A request button appears only when the control plane says a request is possible.

| Label | Button |
| --- | --- |
| Not installed | Request |
| Installed, version, Up to date | None |
| Installed, version, Update available | Update |
| Installed, version | None |
| Installed version: Unknown | Request |

The version is left out when the control plane does not know it. A finished App Store request then reads **Last request: completed** or **Last request: failed**, so that it does not contradict what the Mac has now. The daemon asks for this information first, then for both kinds of item without it, then for signed packages alone, moving on only when the control plane refuses a first page. A page from an older control plane has no label and offers **Request** as before.

Choose **Refresh** to reload the current search, category and page, including the status of a recorded request. Editing the search field leaves the displayed results in place and cancels any open request confirmation. Choose **Search** or press Return to run the edited search. If the search is invalid, correct it and search again; refreshing instead starts at the beginning of the catalogue.

## Accessibility

Catalogue action labels include the action and item name for assistive technology. The companion announces the results of install and software requests, package and App Store requests, notice acknowledgements and Command Line Tools checks. Background refreshes do not announce those results.

## Companion updates

The running companion checks its installed bundle every 10 seconds. When it finds a strictly newer version with a valid matching signature and bundle identity, it tries to open the replacement in the same user session and exits after it opens. It waits for active catalogue requests, notification preparation, notice acknowledgements, modal windows, attached sheets and visible save panels to finish. The replacement does not restore the app windows or open the welcome window during the handoff.

An unsent software request draft or text in either catalogue search also delays the restart. The menu bar and app show **Update ready to finish**. Submit or clear the draft and clear both searches to continue, or choose **Discard draft and searches** to remove that text. A failed software request keeps its draft; a successful request clears the submitted draft unless you edited it while it was sending.

After a successful daemon status refresh, the companion can show **BrewMDM updated** if its recorded version differs and update notifications are enabled and authorised. If the companion stays on an older version after an upgrade, quit and reopen it. The running companion must already support this handoff for the automatic restart to work. The companion logs `Companion started, version` and `Companion handing off to version` at notice level under subsystem `<prefix>.app` and category `relaunch`.

## Packaging boundary

The installed app has a BrewMDM icon in Applications, Finder and Spotlight.

The app is independently signed as `<prefix>.app` and remains separate from the daemon and containment app bundles. It has no embedded provisioning profile or keychain-access-group entitlement, and it has no access to the profile used by the daemon and its sibling containment bundle. This separation is required for the existing AMFI/code-signing boundary; it does not introduce Apple account, signing-profile, entitlement, notarisation, or distribution work.
