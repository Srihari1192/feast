# Feast e2e test image

Precompiled Go e2e binaries for **feast-operator** and **feast-module-operator**.
CI pulls and runs the image — no Go toolchain or `go mod download` at test time.

Published as: `quay.io/opendatahub/feast-tests:<tag>`  
Default / merge to `master`: `quay.io/opendatahub/feast-tests:latest`  
Immutable companion: `quay.io/opendatahub/feast-tests:<tag>-<feast-sha>`

The Quay repository is fixed in the workflow (`quay.io/opendatahub/feast-tests`); it is not a dispatch input.

## Build contexts (`Dockerfile.e2e-test`)

| Context    | Path                                      |
|------------|-------------------------------------------|
| `module`   | feast-module-operator repo root           |
| `operator` | `feast/infra/feast-operator`              |
| (default)  | this directory (`run-combined.sh`)        |

```bash
docker buildx build \
  --build-context module=/path/to/feast-module-operator \
  --build-context operator=/path/to/feast/infra/feast-operator \
  -f Dockerfile.e2e-test \
  -t quay.io/opendatahub/feast-tests:latest .
```

Or use the GitHub Action `Build and Push Feast test images` (`workflow_dispatch`, default tag `latest`). Merges to `master` that touch this image path also publish `:latest`.

## Runtime

One moving tag (default `latest`). The tier is an argument, not a separate tag.

| Argument | Suite |
|---|---|
| `-testTier=Smoke` | `TestFeastOperator`, `TesDefaultFeastCR` |
| `-testTier=Tier1` | remote registry, apply-and-materialize, notebook tests |
| `-testTier=FeatureStore` | Smoke, then Tier1 |

`FEAST_TEST` still selects one binary (`module-operator`, `module-upgrade-pre`, `module-upgrade-post`, `operator-e2e`, `operator-e2e-rhoai`) and forwards the remaining args. Upgrade is not part of Smoke, Tier1, or FeatureStore.

Each suite writes JUnit into `RESULTS_DIR` (default `/home/odh/opendatahub-tests/results`, the Jenkins results mount) as `*_xunit.xml`. The module suite is `Feast Modular Operator E2E` and includes each subtest with its assertion. Operator suites are `Feast Operator E2E`.

The image records `NOTEBOOK_IMAGE`, `FEAST_VERSION`, and `APPLICATIONS_NAMESPACE` (`redhat-ods-applications`, not a workflow input). `NOTEBOOK_IMAGE` and `FEAST_VERSION` change often: set the `notebook_image` and `feast_version` inputs on the `Build and Push Feast test images` workflow. The build does not pull the notebook image. `PIP_INDEX_URL` and `PIP_TRUSTED_HOST` are unset. A runtime env file overrides the three recorded values.

The build installs `oc` (OpenShift client `stable`) next to the pinned `kubectl`, plus `bash` and `sed`. `mktemp`, `tee`, and `sleep` come from `coreutils-single`, which `ubi-minimal` already includes. The build fails if any of those are missing. `pip`, `papermill`, and `jupyter` stay in `NOTEBOOK_IMAGE`.

## Example: run against a cluster

```bash
docker run --rm \
  -e KUBECONFIG=/kubeconfig \
  -v "$KUBECONFIG:/kubeconfig:ro" \
  quay.io/opendatahub/feast-tests:latest -testTier=Smoke

# one binary, same as the Robot path
docker run --rm \
  -e KUBECONFIG=/kubeconfig \
  -v "$KUBECONFIG:/kubeconfig:ro" \
  -e FEAST_TEST=module-operator \
  quay.io/opendatahub/feast-tests:latest -test.v

# feast-operator e2e (set RUN_ON_OPENSHIFT_CI=1 on RHOAI/OpenShift)
docker run --rm \
  -e KUBECONFIG=/kubeconfig \
  -v "$KUBECONFIG:/kubeconfig:ro" \
  -e FEAST_TEST=operator-e2e \
  -e RUN_ON_OPENSHIFT_CI=1 \
  quay.io/opendatahub/feast-tests:latest -test.v

# feast pre/post upgrade + notebooks (ginkgo focus)
docker run --rm \
  -e KUBECONFIG=/kubeconfig \
  -v "$KUBECONFIG:/kubeconfig:ro" \
  -e FEAST_TEST=operator-e2e-rhoai \
  -e RUN_ON_OPENSHIFT_CI=1 \
  quay.io/opendatahub/feast-tests:latest \
  -test.v -ginkgo.focus=feastPreUpgrade

# modular upgrade pre/post
docker run --rm \
  -e KUBECONFIG=/kubeconfig \
  -v "$KUBECONFIG:/kubeconfig:ro" \
  -e FEAST_TEST=module-upgrade-pre \
  quay.io/opendatahub/feast-tests:latest -test.v
```
