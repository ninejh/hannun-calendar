# Contributing

Use macOS 14 or later, Swift 6 and Python 3. Keep the complete checkout, including the vendored Sparkle framework.

Run the same source checks, native tests and optimized build as the public CI.

```sh
zsh scripts/check.sh
zsh scripts/test.sh --target CoreTests --target PanelDomainTests --target ExternalDataTests --target PanelServiceTests
zsh scripts/build.sh
```

Use fictional data for tests and demos. Keep the MIT and Sparkle notices with redistributed code.
