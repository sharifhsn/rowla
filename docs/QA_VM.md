# Native QA in a macOS VM

`scripts/vm-qa/` runs Rowla in a disposable macOS virtual machine on the host Mac. Clicks, scrolls and screenshots happen inside the VM, so the host screen, the installed Rowla, its settings and its permissions stay untouched.

## Setup, once

Needs Tart at `~/rowla-qa/bin/tart` and Packer at `~/rowla-qa/packer/packer`, both used only by these scripts.

```sh
scripts/vm-qa/prepare.sh
```

It downloads the macOS 27.2 vanilla image (about 28 GB, 35 GB on disk) and creates VM `rowla-qa` with a 1512 × 982 display. It also turns SIP off inside that VM only, so each run can grant Accessibility and Screen Recording without clicks, and installs an SSH key. Grow the VM disk with `tart set rowla-qa --disk-size 70` if extra apps need room.

## Run

```sh
scripts/vm-qa/run.sh [LABEL]
```

It builds this checkout as an ad-hoc signed bundle and boots the VM headless. Inside the VM it grants permissions, opens TextEdit, Calculator, Finder and Chrome (if installed in the VM), and starts Rowla over a striped backdrop. The run records:

| Check | Pass condition |
| --- | --- |
| Click | Clicking the TextEdit task brings TextEdit to the front |
| Opacity | The bar's empty area has no stripe variation (spread below 8) |
| Scroll | Scrolling down over the bar leaves every bar in place |
| Self-check | `taskbar-rs --benchmark-ui 5` reports `passed` |

Results go to `~/rowla-qa/results/LABEL`: full screenshots, bar crops, `result.json` and Rowla's diagnostics. The exit status is 0 only when every check passes.

| Variable | Effect |
| --- | --- |
| `ROWLA_QA_SOURCE=DIR` | Build another checkout with this harness |
| `ROWLA_QA_APP=PATH` | Test a copy of an existing bundle instead of building |
| `ROWLA_QA_CONFIG=FILE` | Start with a copy of that preferences file |
| `ROWLA_QA_BLOCK_CHROME=1` | Make Chrome's profile list unreadable during the run |
| `ROWLA_QA_TOOLCHAIN` | Installed toolchain for the build, `stable` by default |

From another machine, `ROWLA_QA_HOST=user@mac scripts/vm-qa/remote.sh [LABEL]` copies the working tree to the Mac, runs it and copies results to `validation/vm-qa/LABEL`.

## Limits

The VM has one display and no signed-in Apple account. Rust 1.96.0 cannot build on macOS 27 (dyld rejects its proc-macro libraries), so runs use an installed newer toolchain. Visual checks such as icon and badge drawing still need a look at the bar crops.
