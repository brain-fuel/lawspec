# LawSpec

Portable executable laws: LawSpec specifications, checked and compiled to many
languages. This package installs the `lawspec` command.

    pip install lawspec
    lawspec --version

The wheel carries the `lawspec` executable for your platform (macOS and Linux:
the native build with the native Canon bundle; Windows: the Go host). On other
platforms pip builds the Go host from the source distribution, which needs Go
(it fetches a pinned toolchain when `go` is missing or too old). Nothing in
this package interprets a LawSpec command.

See https://github.com/brain-fuel/lawspec for the documentation.
