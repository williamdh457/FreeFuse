# libdovi

The native VideoToolbox pipeline uses `dolby_vision` 3.4.0 from quietvoid/dovi_tool tag 2.3.4 through the small Rust FFI bridge in Sources/DoviBridgeRust. The shader and playback pipeline are FreeFuse code. The upstream MIT license is in libdovi-LICENSE.

Source: https://github.com/quietvoid/dovi_tool/tree/2.3.4/dolby_vision
Archive: https://codeload.github.com/quietvoid/dovi_tool/tar.gz/refs/tags/2.3.4
Archive size verified locally: 496077 bytes.
SHA-256: `15b5cb68b3598e51ca968316443c9fb9597b6230e9d692cb4e641d54505a97ec`.

The archive and compiled library live under .build; Cargo.lock pins the bridge dependencies. Run scripts/bootstrap_dovi.sh offline after the source/dependencies have been obtained. The script's --download option permits network access and requires the user's prior approval. It never installs or replaces Rust, changes system networking, or enables IPv6.
