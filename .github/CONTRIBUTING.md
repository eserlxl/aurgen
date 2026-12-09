# Contributing to AURGen

Thank you for considering contributing to AURGen! We welcome contributions from everyone.

## How to Contribute

- **Bug Reports**: Please use the GitHub issue tracker to report bugs. Include as much detail as possible, including steps to reproduce, your environment, and any relevant logs or screenshots.
- **Feature Requests**: Open an issue describing your idea and why it would be useful. Please check for existing issues before submitting a new one.
- **Pull Requests**: Fork the repository and create your branch from `main`. Make sure your code follows the project's style and passes all tests. Include a clear description of your changes and reference any related issues.

## Running the Checks

Run these three commands from the repository root before you open a pull request. Together they are the local gate:

```bash
bash tests/run.sh    # functional tests (tests/test-*.sh)
./bin/aurgen lint    # ShellCheck and bash -n over the shell scripts
./bin/aurgen test    # dry-run the local, aur and git modes
```

GitHub Actions runs only ShellCheck and `bash tests/run.sh`, so run `./bin/aurgen lint` and `./bin/aurgen test` yourself. For the development workflow, code style and CI details, see the [Developer Guide](../doc/DEVELOPER_GUIDE.md).

## Code Style

- Follow the existing code style and conventions.
- Write clear, concise commit messages.
- Add or update documentation as needed.

## Code of Conduct

By participating, you agree to abide by our [Code of Conduct](CODE_OF_CONDUCT.md).

## Getting Help

If you have questions, open an issue or start a discussion on GitHub. 