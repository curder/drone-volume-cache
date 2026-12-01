# Changelog

## [0.1.1](https://github.com/curder/drone-volume-cache/compare/v0.1.0...v0.1.1) (2026-12-01)


### Bug Fixes

* **cache:** normalise cache path when job number is empty ([e857c19](https://github.com/curder/drone-volume-cache/commit/e857c19872041d7a2877a0a7b1de205068a50fe4))
* **cache:** rebuild cache atomically and lock restore/rebuild ([8d62f5c](https://github.com/curder/drone-volume-cache/commit/8d62f5c4884c6412f9949c0fde1947cd72983c45))
* **cache:** recover locks left by killed builds and unblock waiters ([e773c25](https://github.com/curder/drone-volume-cache/commit/e773c25eaa5c81e8ebc47ffc5e1fb2ba1c3cc519))
* **cache:** verify lock ownership and reclaim stale locks by rename ([f515c6d](https://github.com/curder/drone-volume-cache/commit/f515c6df82bece56bf4dcb225947a52189024e22))
