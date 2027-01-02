# UVHS VP1902 CI

`build_uvhs.sh` takes `DESIGN` and `DESIGN_DIR`. `run_suite.py --design <key>`
selects the matching `workloads-<key>.json`. Use `--check-only` on the build
and `--plan-only` on the runner for checks without FPGA access.

| Design | CPU | Default slot / clocks | DDR AXI | Build RAM gate |
| --- | --- | --- | --- | --- |
| `nutshell` | `nutshell` | `b0.f3` / 14–17 | 64 | 35 GiB |
| `boom` | `boom` | `b0.f2` / 18–21 | 64 | 35 GiB |
| `xs-v2` | `kmh` | `b0.f3` / 14–17 | 256 | 85 GiB |
| `xs-v3` | `kmh` | `b0.f2` / 18–21 | 256 | 85 GiB |

XS releases provide `FpgaTop`. NutShell and BOOM emit `SimTop`, so the build
stages their board RTL and filelist from shared ancestor `3ce35f9` alongside
the current UVHS scripts and GBus RTL. Shallow clones need fetch access to
that commit. The manifest distinguishes `host_difftest_sha` from `difftest_sha`
when the release lacks the relay client. See [runtime and anchors](../uvhs/README.md).

## Syncing NutShell and BOOM workflows

In both design repos, keep `ci/uvhs-pilot` as the design ref. Once published,
use `feat/uvhs-ci-unified` or its SHA for **all** `env_scripts_ref` defaults,
checkout expressions and the build-to-run dispatch. In `.github/workflows/uvhs-build.yml`,
use the following condition on the step that dispatches `uvhs-run.yml`:

```yaml
if: success() && steps.check.outputs.should_build == 'true' && (github.event_name != 'workflow_dispatch' || inputs.trigger_run != false)
```

This lets pushes trigger a run after a successful new build and honors a
manual opt-out. Keep the existing job-level actor and event restrictions.

In `uvhs-run.yml`, keep the design-specific slot and sample count (NutShell:
`b0.f3`, 2; BOOM: `b0.f2`, 1). Adapt the [run template](uvhs-run.yml) for
`checks: write`, `GITHUB_TOKEN`, a shared seed/run ID for plan and execution,
`--sparse-h2c auto`, live checks and the artifact URL. Upload `ci-results/`
so the artifact includes `plan.json` as well as the final results and logs.
