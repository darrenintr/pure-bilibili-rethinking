# Changelog

One section per minor version. Per-build notes are published automatically as
[GitHub Releases](https://github.com/darrenintr/pure-bilibili-rethinking/releases)
(and mirrored in `release-notes/`). The detailed log through v0.5.48 is archived in
[docs/history/CHANGELOG-through-0.5.48.md](docs/history/CHANGELOG-through-0.5.48.md).

## 0.5 (current)

- The app and widget share the project’s `MARKETING_VERSION` and
  `CURRENT_PROJECT_VERSION`. CI passes release versions to `xcodebuild` and
  checks both built bundles before packaging the IPA.
- Split `BilibiliAPIClient.swift` into a shared core and 11 extensions for feed,
  video, playback, danmaku, search, bangumi, live, dynamic, user, library and
  comments. Session management, signing, WBI and shared request handling stay
  in the core.
- Removed seven unused IJKPlayer/FFmpeg workflows. Their sources remain
  available at commit `07fce19`.
- Danmaku uses WBI-signed protobuf segments. Profile counts and follow state
  use the web profile endpoints. Video details show separate like, coin,
  favorite and share counts.
- Playback regression suite on the simulator (silent DASH, replay after
  completion, proxy restart).
