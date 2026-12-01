Version 1.100.1 (2026-11-27)
==========================

<a id="1.100.1"></a>

- [library: fix regression where some types were not inferred as having `Iterator` impls](https://github.com/rust-lang/rust/issues/166229)
  - This backports a change to the unstable `const` version of `Iterator`, which
    unintentionally caused existing code to not be seen as implementing `Iterator`
    when a valid implementation was present.

Version 1.100.0 (2026-11-12)
RELEASES.md (rust-lang/rust stable, fetched 2026-11-30) sha256 884cb5f0182b4eb018e76e0872e223ac16c7f04c6a1941b6dca35baf9ae29a13
