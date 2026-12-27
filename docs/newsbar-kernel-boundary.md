# NewsBar kernel / frontend boundary

NewsBar should have two externally understandable layers: a NewsBar kernel
with its own business contracts and AI Core adapters, and the platform
frontend that presents and controls it. Phase 1 is an internal SwiftPM
boundary, not a replacement for the shipped application.

- `NewsBarCore`: UI- and network-free contracts, text scoring, URL
  canonicalization, source identity, and local reading event weights. The
  existing app type aliases and forwarding method preserve storage and
  call-site semantics; source display localization and SF Symbols remain
  frontend concerns. The URL SHA-256 digest and NewsItem remain in the app
  until the platform hashing boundary is extracted without changing IDs.
- Future kernel runtime target: RSS, research, recommendation orchestration,
  search and AI dispatch adapters, while preserving a single shared
  SearchRouter, cache, ledger and quotas. The precise AI Core SwiftPM
  dependency and offline fallback belong here, not the frontend.
- Frontend: SwiftUI/AppKit/WebKit, user authorization, observable state,
  Keychain/platform credential operations, notifications and Sparkle. It
  supplies capability grants and receives typed results. Agent and audit
  binaries can later call the runtime without the UI.

The current installed app still statically links its libraries, and the
existing AICoreSearch pin is unchanged. No promise of portable execution,
automatic executable downloads, hot replacement of signed binaries, or
independent release has been made. Kernel contract compatibility needs
known historical fixtures, exact stable identifiers, cancellation/authorization,
and rollback tests before the next boundary expands.
