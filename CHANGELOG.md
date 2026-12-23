# Changelog

## [0.3.63](https://github.com/m7kni/brewmdm-macos-agent/compare/v0.3.62...v0.3.63) (2026-12-23)


### Bug Fixes

* **containment:** accept the daemon's answer that no policy is assigned ([#789](https://github.com/m7kni/brewmdm-macos-agent/issues/789)) ([bfbc462](https://github.com/m7kni/brewmdm-macos-agent/commit/bfbc46266536ff25ec050e9d56b3cb663aa07f5d))

## [0.3.62](https://github.com/m7kni/brewmdm-macos-agent/compare/v0.3.61...v0.3.62) (2026-12-23)


### Bug Fixes

* a lost reply or a restart no longer stops remote Homebrew work ([#779](https://github.com/m7kni/brewmdm-macos-agent/issues/779)) ([73561a2](https://github.com/m7kni/brewmdm-macos-agent/commit/73561a29421f12a79a45967beea40bf2e0f9896f))
* confirm a new session before a 401 gives a report up ([#782](https://github.com/m7kni/brewmdm-macos-agent/issues/782)) ([ae8e137](https://github.com/m7kni/brewmdm-macos-agent/commit/ae8e13783eb6db0554d26da6b5cdc8a28314edf9))
* **inventory:** read App Auto-Patch records whose time has a fraction ([#788](https://github.com/m7kni/brewmdm-macos-agent/issues/788)) ([28f6d45](https://github.com/m7kni/brewmdm-macos-agent/commit/28f6d456fca4b28ec2f8fcca5a231ee1c98622b9))
* keep read-only commands running while a report waits ([#784](https://github.com/m7kni/brewmdm-macos-agent/issues/784)) ([de806d1](https://github.com/m7kni/brewmdm-macos-agent/commit/de806d13711f15c5f9475bf45fe5e1cf6e53a675))
* keep the pre-push hook short so the push connection is not dropped ([#785](https://github.com/m7kni/brewmdm-macos-agent/issues/785)) ([ed90d3a](https://github.com/m7kni/brewmdm-macos-agent/commit/ed90d3a4ee04944e749f22856fdb233c52ef07cb))
* name a waiting report, and keep commands running for a refused receipt ([#787](https://github.com/m7kni/brewmdm-macos-agent/issues/787)) ([4dc2dee](https://github.com/m7kni/brewmdm-macos-agent/commit/4dc2dee41d4fd42f29bf569c9a14e3349b893049))
* **reporting:** ask for custom attributes and diagnostics as the server expects ([#781](https://github.com/m7kni/brewmdm-macos-agent/issues/781)) ([91ad9d5](https://github.com/m7kni/brewmdm-macos-agent/commit/91ad9d53be2ae2f2203b5f4434f085522af68bea))
* sweep the pushed commits before a push, not the checkout ([#786](https://github.com/m7kni/brewmdm-macos-agent/issues/786)) ([c72d2c3](https://github.com/m7kni/brewmdm-macos-agent/commit/c72d2c32fc3f99ab62e7f43eec505f62b98ae79c))

## [0.3.61](https://github.com/m7kni/brewmdm-macos-agent/compare/v0.3.60...v0.3.61) (2026-12-23)


### Bug Fixes

* **enrolment:** log a profile token that the local file leaves unused ([#775](https://github.com/m7kni/brewmdm-macos-agent/issues/775)) ([99e3135](https://github.com/m7kni/brewmdm-macos-agent/commit/99e313587d9b9eea9afc403155284f18273379a5))
