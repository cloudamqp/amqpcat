# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Changed

- Default AMQP connection heartbeat to 60 seconds when not explicitly specified in the URI query parameters.

### Fixed

- Auto-reconnect producer on unexpected disconnects (`on_disconnect` / `on_close`) and retry publishing the current input line instead of dropping messages ([#9](https://github.com/cloudamqp/amqpcat/issues/9)).
- With `--publish-confirm`, report and skip messages rejected by the server (e.g. too large) instead of retrying them.
