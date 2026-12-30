# Changelog

## [0.3.71](https://github.com/m7kni/brewmdm-macos-agent/compare/v0.3.70...v0.3.71) (2026-12-30)


### Bug Fixes

* **app:** announce user-triggered status results once ([#928](https://github.com/m7kni/brewmdm-macos-agent/issues/928)) ([445e7f0](https://github.com/m7kni/brewmdm-macos-agent/commit/445e7f0d44c4158416becc008485dfdd66c9641f))
* **app:** improve status button and note contrast ([#921](https://github.com/m7kni/brewmdm-macos-agent/issues/921)) ([0bd8d9a](https://github.com/m7kni/brewmdm-macos-agent/commit/0bd8d9a8116d912d4ba0b3ba362c2a36298d0e7f))
* **app:** name catalogue actions for assistive technology ([#925](https://github.com/m7kni/brewmdm-macos-agent/issues/925)) ([171c0c1](https://github.com/m7kni/brewmdm-macos-agent/commit/171c0c14e5e0cde8424ac1c4456fc3afe4c2f6fc))
* **ci:** run release policy once in the macOS gate ([#920](https://github.com/m7kni/brewmdm-macos-agent/issues/920)) ([9dcdb6f](https://github.com/m7kni/brewmdm-macos-agent/commit/9dcdb6f5e63fa227ff0929c77e2eb63ae3b9a646))
* **packaging:** keep the active variant in the default build ([#926](https://github.com/m7kni/brewmdm-macos-agent/issues/926)) ([76ea7bc](https://github.com/m7kni/brewmdm-macos-agent/commit/76ea7bc55fcf7d3d73621fbe6f3b450d232b2cfc))
* **reporting:** share journal storage and check locks before use ([#924](https://github.com/m7kni/brewmdm-macos-agent/issues/924)) ([50cf32d](https://github.com/m7kni/brewmdm-macos-agent/commit/50cf32d8f1e30b8909dd127538f6e3684c48a61d))
* settle pending upgrade start recovery durably ([#919](https://github.com/m7kni/brewmdm-macos-agent/issues/919)) ([fc32233](https://github.com/m7kni/brewmdm-macos-agent/commit/fc32233e165cb72551981bf956b3441a7ab66a50))

## [0.3.70](https://github.com/m7kni/brewmdm-macos-agent/compare/v0.3.69...v0.3.70) (2026-12-28)


### Features

* show install state in the Packages and App Store list ([#897](https://github.com/m7kni/brewmdm-macos-agent/issues/897)) ([4a57233](https://github.com/m7kni/brewmdm-macos-agent/commit/4a57233ccbf99ee705f7b75ebbd0bbacab1b3fad))

## [0.3.69](https://github.com/m7kni/brewmdm-macos-agent/compare/v0.3.68...v0.3.69) (2026-12-28)


### Bug Fixes

* build the Homebrew preparation installer as a distribution package ([#884](https://github.com/m7kni/brewmdm-macos-agent/issues/884)) ([aa843d5](https://github.com/m7kni/brewmdm-macos-agent/commit/aa843d539fdb3340ebc48afa0bff050afd5919be))
* **containment:** confirm command-line cask upgrades and refuse unobservable shapes pre-start ([#893](https://github.com/m7kni/brewmdm-macos-agent/issues/893)) ([f69966c](https://github.com/m7kni/brewmdm-macos-agent/commit/f69966c8fc875d905c1ea39ddd8c1b30a00e09c4))
* **containment:** refuse a cask upgrade of an app Homebrew cannot replace ([#895](https://github.com/m7kni/brewmdm-macos-agent/issues/895)) ([ae02f99](https://github.com/m7kni/brewmdm-macos-agent/commit/ae02f9949e79c2939230369c3d4777bd1d8e02df))

## [0.3.68](https://github.com/m7kni/brewmdm-macos-agent/compare/v0.3.67...v0.3.68) (2026-12-27)


### Features

* **reporting:** advertise the shared definition reader ([#877](https://github.com/m7kni/brewmdm-macos-agent/issues/877)) ([b3d7933](https://github.com/m7kni/brewmdm-macos-agent/commit/b3d793358d5a2582c98eb0c173c217633c9e386c))

## [0.3.67](https://github.com/m7kni/brewmdm-macos-agent/compare/v0.3.66...v0.3.67) (2026-12-27)


### Features

* **enrolment:** adopt commitment v2, receipt v2 and binding v5 on macOS ([#853](https://github.com/m7kni/brewmdm-macos-agent/issues/853)) ([19929cc](https://github.com/m7kni/brewmdm-macos-agent/commit/19929ccf3f4e1843b4402cae7b217dac7b020628))
* **inventory:** read the reviewed Auto-Patch definition files ([#872](https://github.com/m7kni/brewmdm-macos-agent/issues/872)) ([9776292](https://github.com/m7kni/brewmdm-macos-agent/commit/97762924da79b63e24aeda53c8f228de520c5e67))
* **packaging:** add BrewMDM application icon to BrewMDM.app bundle ([#856](https://github.com/m7kni/brewmdm-macos-agent/issues/856)) ([0ba2015](https://github.com/m7kni/brewmdm-macos-agent/commit/0ba20150dda3b7d8a464f1a500c8975deb7539f8))


### Bug Fixes

* **deps:** pin core 0.1.46 and protocol 4.2.1 ([#871](https://github.com/m7kni/brewmdm-macos-agent/issues/871)) ([443b6a1](https://github.com/m7kni/brewmdm-macos-agent/commit/443b6a1717c28bc1b16600b20663aeae0899b125))
* **inventory:** check receipt types and dates strictly ([#869](https://github.com/m7kni/brewmdm-macos-agent/issues/869)) ([2ed9ad2](https://github.com/m7kni/brewmdm-macos-agent/commit/2ed9ad23d627f365ec5aca47f69db70f248576ca))
* **receipts:** distinguish permanent refusals from retries ([#868](https://github.com/m7kni/brewmdm-macos-agent/issues/868)) ([503af4e](https://github.com/m7kni/brewmdm-macos-agent/commit/503af4e6ffbf0f8963915345fa2c9c81ccb5939d))

## [0.3.66](https://github.com/m7kni/brewmdm-macos-agent/compare/v0.3.65...v0.3.66) (2026-12-26)


### Bug Fixes

* **reporting:** stop scheduling receipts after a terminal response ([#846](https://github.com/m7kni/brewmdm-macos-agent/issues/846)) ([d8b95e3](https://github.com/m7kni/brewmdm-macos-agent/commit/d8b95e34599740ce13fd5195ed0c13a6e2535b21))
* **update:** retry interrupted receipt journal syncs ([#845](https://github.com/m7kni/brewmdm-macos-agent/issues/845)) ([2750397](https://github.com/m7kni/brewmdm-macos-agent/commit/275039760adaed14dab9fb0fb3976e32da581e38))

## [0.3.65](https://github.com/m7kni/brewmdm-macos-agent/compare/v0.3.64...v0.3.65) (2026-12-26)


### Features

* **app:** add managed catalogue Refresh control and preserve results while editing search ([#834](https://github.com/m7kni/brewmdm-macos-agent/issues/834)) ([f29d231](https://github.com/m7kni/brewmdm-macos-agent/commit/f29d231c53e9320d6b7144e35a7b35bef4fe7643))
* **reporting:** upload multi-scope app and definition observations concurrently ([#839](https://github.com/m7kni/brewmdm-macos-agent/issues/839)) ([a2d6ddb](https://github.com/m7kni/brewmdm-macos-agent/commit/a2d6ddbc4802b3a2b4b8132992aca67abc582c6f))


### Bug Fixes

* **agent:** replace deprecated non-throwing FileHandle.write(_:) calls ([#836](https://github.com/m7kni/brewmdm-macos-agent/issues/836)) ([ad17250](https://github.com/m7kni/brewmdm-macos-agent/commit/ad17250cd3235a107c53b99aca723f20b0169fd4))
* **endpoint-update:** retry EINTR consistently across POSIX I/O stores ([#837](https://github.com/m7kni/brewmdm-macos-agent/issues/837)) ([ae2c8eb](https://github.com/m7kni/brewmdm-macos-agent/commit/ae2c8ebcf138a8a27e6d0ba3af34724be96edd15))
* **inventory:** preserve explicit null licenceExpression during collector encoding ([#838](https://github.com/m7kni/brewmdm-macos-agent/issues/838)) ([24848f7](https://github.com/m7kni/brewmdm-macos-agent/commit/24848f7f0e4c8504174042f6764119ce5b3de9df))
* reopen the companion after an agent update ([#828](https://github.com/m7kni/brewmdm-macos-agent/issues/828)) ([773bc83](https://github.com/m7kni/brewmdm-macos-agent/commit/773bc83c1381b5b87156f90daf0b14b4202fa722))

## [0.3.64](https://github.com/m7kni/brewmdm-macos-agent/compare/v0.3.63...v0.3.64) (2026-12-24)


### Features

* **agent:** name a missing bottle and settle ten reporting faults ([#800](https://github.com/m7kni/brewmdm-macos-agent/issues/800)) ([e2a0b5a](https://github.com/m7kni/brewmdm-macos-agent/commit/e2a0b5a050c8277d074ee97e5774c1d813b2404d))
* **reporting:** report which team signed an app that App Auto-Patch updates ([#807](https://github.com/m7kni/brewmdm-macos-agent/issues/807)) ([bf63dae](https://github.com/m7kni/brewmdm-macos-agent/commit/bf63dae7348d812f901b8442a60a8600317a62c9))


### Bug Fixes

* **agent:** compare cask, app and ownership paths as the filesystem does ([#812](https://github.com/m7kni/brewmdm-macos-agent/issues/812)) ([e2ed7d6](https://github.com/m7kni/brewmdm-macos-agent/commit/e2ed7d66b357118119d45c8dd5f76704167074bd))
* **agent:** distinguish inactive streaming and space out inventory retries ([#802](https://github.com/m7kni/brewmdm-macos-agent/issues/802)) ([2d19b0f](https://github.com/m7kni/brewmdm-macos-agent/commit/2d19b0f596b1f3603e1151c5111ecc9e75de4cb0))
* **agent:** preserve staged updates and handle interrupted writes and clock changes ([#801](https://github.com/m7kni/brewmdm-macos-agent/issues/801)) ([b9b57d9](https://github.com/m7kni/brewmdm-macos-agent/commit/b9b57d90ee9d8f95ca5e606f33485b053d3fdafc))
* **agent:** recover command reporting and update staging after interruptions ([#808](https://github.com/m7kni/brewmdm-macos-agent/issues/808)) ([946dd45](https://github.com/m7kni/brewmdm-macos-agent/commit/946dd45a3d7b91465e8a5c7d96f21500ad6919c1))
* **agent:** resume log and readiness reporting after storage and clock failures ([#820](https://github.com/m7kni/brewmdm-macos-agent/issues/820)) ([427aeed](https://github.com/m7kni/brewmdm-macos-agent/commit/427aeedbad57437a88cb2801e93b2a4bec2ada87))
* **agent:** show local check-in times and preserve exact path components ([#818](https://github.com/m7kni/brewmdm-macos-agent/issues/818)) ([40eb515](https://github.com/m7kni/brewmdm-macos-agent/commit/40eb515537245dbf85b55e6500a6ca4538b05431))
* **agent:** show script activity, withdraw stale notifications and observe casks by their physical path ([#811](https://github.com/m7kni/brewmdm-macos-agent/issues/811)) ([0dff15e](https://github.com/m7kni/brewmdm-macos-agent/commit/0dff15ef2025d108b682b920b044e80dfa35d60f))
* **installer:** clear bounded legacy caches in the command probe home ([#805](https://github.com/m7kni/brewmdm-macos-agent/issues/805)) ([022e262](https://github.com/m7kni/brewmdm-macos-agent/commit/022e2623a2ae7d4e3af786f9cb71d32574bb1ad0))
* **inventory:** reconcile restored package state after a lost reply ([#792](https://github.com/m7kni/brewmdm-macos-agent/issues/792)) ([244ee92](https://github.com/m7kni/brewmdm-macos-agent/commit/244ee92b0e4ccb38ec55eb3522f17d9b5355e108))
* **reporting:** retry readiness while the daemon runs ([#794](https://github.com/m7kni/brewmdm-macos-agent/issues/794)) ([db44fdf](https://github.com/m7kni/brewmdm-macos-agent/commit/db44fdf86d492cb0f129c68b1f87f85a34269071))


### Performance Improvements

* **agent:** spread retries, recover interrupted work and clarify what people see ([#809](https://github.com/m7kni/brewmdm-macos-agent/issues/809)) ([dfb76d4](https://github.com/m7kni/brewmdm-macos-agent/commit/dfb76d49e76f73738d767a24325b504af8c5907d))
* **agent:** wake on command datagrams and spread retries after outages ([#806](https://github.com/m7kni/brewmdm-macos-agent/issues/806)) ([3b3b8ec](https://github.com/m7kni/brewmdm-macos-agent/commit/3b3b8ec7e1302295c74e2e2e919135376250215b))
* **reporting:** reuse HTTP sessions by origin and timeout profile ([#819](https://github.com/m7kni/brewmdm-macos-agent/issues/819)) ([e0d6993](https://github.com/m7kni/brewmdm-macos-agent/commit/e0d6993969cc978409b10e549b8030a7af37e8b1))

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
