# Handsfree Harness

Talk to your computer, and it does the thing. Handsfree looks at your screen when you ask, plans with the model you
choose, and clicks and types only in the modes that allow it, with a safety check before each action. It keeps what it
learns in plain files you can read and edit.

| Folder | What it is | Start here |
|---|---|---|
| [`mac/`](mac) | The macOS app (Swift), the engine (Python) and the shared Rust clients | [mac/README.md](mac/README.md), [mac/SETUP.md](mac/SETUP.md) |
| [`windows/`](windows) | The Windows app (Rust), its engine and its installer | [windows/README.md](windows/README.md) |

Each folder builds on its own. No keys, addresses or model servers are included: you add yours in the app's settings.

## License

MIT. This is a fork of [Freefall](https://github.com/walidboulanouar/freefall) (MIT). See [mac/LICENSE](mac/LICENSE) and
[windows/LICENSE](windows/LICENSE).
