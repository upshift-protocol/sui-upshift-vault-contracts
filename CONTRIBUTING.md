# Contributing

To report a vulnerability, follow [SECURITY.md](SECURITY.md), not an issue.

## Pull requests

Open pull requests against `develop`. Before you push:

1. Build and test each package you changed, as its README shows, with `--warnings-are-errors`. [docs/testing.md](docs/testing.md) lists the commands.
2. Add or update the tests for the behaviour you changed. If the change touches what [specs](specs/README.md) proves, run the prover too.
3. Format the repository with the command in the [README](README.md#formatting).
4. Start each new Move source in `sources/` with `// SPDX-License-Identifier: BUSL-1.1`.

CI runs the same checks on every pull request.

## License

By contributing, you agree that your contributions are licensed under the repository's [LICENSE](LICENSE).
