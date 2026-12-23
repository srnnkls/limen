# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.4.0](https://github.com/srnnkls/limen/compare/v0.3.0...v0.4.0) - 2026-12-23

### Bug Fixes

- *(hook)* Take the terminal showing a Claude background job ([#9](https://github.com/srnnkls/limen/pull/9))
- *(io)* Label a terminal only from its foreground agent


## [0.3.0](https://github.com/srnnkls/limen/compare/v0.2.0...v0.3.0) - 2026-12-08

### Features

- *(io)* Label the agent's hc terminal with its session from the hook shim
- *(hook)* Identify the agent by its hc terminal


## [0.2.0](https://github.com/srnnkls/limen/compare/v0.1.0...v0.2.0) - 2026-12-08

### Refactor

- *(io)* Keep the holder's state in redb, typed by pabal


## [0.1.0](https://github.com/srnnkls/limen/releases/tag/v0.1.0) - 2026-12-01

### Features

- *(hooks)* Answer hooks from a holder process outside Emacs

### Performance

- *(io)* Prune the journal by deleting the one event that ages out

### Refactor

- *(io)* Journal events in Limen's payload shape without anax

### Miscellaneous Tasks

- Release limen-io and the limen command through loqui's rust-release
- Pin Rust 1.100.1 so CI and local run one clippy
- Run CI's checks from hk through the loqui blueprints
- *(io)* Take anax-event from anax's main on GitHub

