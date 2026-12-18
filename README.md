# Rattle Toolchain 0.1

Build an Ubuntu 24.04 LTS Docker image for Linux amd64 of [Anthropic Rattle](https://github.com/anthropics/rattle/tree/3237c1496bb7566637d2bacf51c67d8c984d4e56) and AnTT. This community project targets trusted research code. Upstream describes Rattle as an unaudited research preview. Keep untrusted inputs, secrets and shared proof caches out of the container.

**Release status** — This repository contains the build recipe. A release requires a successful bootstrap, proof tests, Evenstep replay and registry digest check. The intended tag is `ghcr.io/ngomes82/rattle-toolchain:0.1`.

## Link an existing GCP VM to GitHub Actions

The [Rattle GCP runner workflow](.github/workflows/gcp-runner.yml) runs only when the repository owner starts it on `main`. It never runs on pushes or pull requests. It does not provision a VM, publish an image, or require cloud or registry credentials.

1. Use a dedicated, disposable Linux x64 VM with AVX2, Git, Python 3, Docker and system-wide Buildx. Allow about 32 GiB RAM and ample disk space. Use a non-root runner account that can access Docker. Leave the VM service account detached and keep personal credentials off this machine.
2. In [Actions runner settings](https://github.com/ngomes82/rattle-toolchain/settings/actions/runners), select **New self-hosted runner**, Linux, x64. Download and verify the runner as GitHub instructs. Run the following from its installation directory and enter GitHub's temporary registration token at the interactive prompt. Keep the token out of shell history, files and chat.

   ```bash
   ./config.sh --url https://github.com/ngomes82/rattle-toolchain --name rattle-gcp --labels rattle-gcp
   ./run.sh
   ```

3. Once the runner is **Idle**, choose **Actions → Rattle GCP runner → Run workflow** on `main`. Leave **Build** unchecked for the quick connectivity and prerequisite check. Select it on a second run to build and verify the image.

The image stays on the runner as `rattle-candidate:0.1`. The private run directory `~/rattle-runs/<run-id>-<attempt>/` holds `build.log` and `source/artifacts/`. Save any needed results before removing the runner and VM. The job timeout does not stop VM billing.

**Public repository safety.** Labels route jobs but cannot restrict who may target a runner. Keep this VM isolated, use neutral runner and host names, and never approve untrusted workflows to run on it. Remove the runner from GitHub when finished. See [GitHub's self-hosted runner security guidance](https://docs.github.com/en/actions/reference/security/secure-use#hardening-for-self-hosted-runners).

## Launch a temporary Google Cloud builder

Use a billing-enabled personal project, a checkout of this repository and an authenticated local Google Cloud CLI in a Linux terminal. Keep the launch directory in your home folder until cleanup. Terraform 1.7 or newer in the 1.x series is required.

```bash
PROJECT_ID=your-project-id
./scripts/cloud start "$PROJECT_ID"
```

**Starting incurs charges.** The command checks the exact project ID, enables the Compute Engine, IAM and Cloud Storage APIs and applies a Terraform plan. It creates one standard `t2d-standard-16` VM in `us-central1-a`, a 150 GB balanced boot disk, an ephemeral external IP, a dedicated network and subnet with no ingress rules, a private bucket and a dedicated service account. The account can create objects in that bucket. The VM receives no user credentials or registry keys. The three APIs stay enabled after cleanup.

Compute Engine is configured to delete the VM and boot disk at the 12-hour runtime limit. This limits runtime, not the bill. A successful build leaves the VM running until cleanup or that limit. If a VM stops early, check for a remaining disk. A storage lifecycle rule makes objects eligible for deletion after three days. Keep a copy of the results before then.

Once Terraform reports a successful launch, the build runs independently of your terminal. Reopen the original directory and set `PROJECT_ID` again if you reconnect.

```bash
./scripts/cloud status "$PROJECT_ID"
./scripts/cloud fetch "$PROJECT_ID"
```

Status shows recent serial output while the build runs, then the build log and exit code. Fetch saves the archive and log under `artifacts/cloud/` and checks the archive checksum. It also works on another authenticated machine with a copy of this repository. A failure after compilation may leave a candidate archive. A failed fetch or a missing verification record means the image still needs investigation.

After copying the results, remove the temporary resources **from the original launch directory**. Terraform prompts before deleting the dedicated bucket and everything in it. Also run cleanup after an interrupted apply or if the VM already expired.

```bash
./scripts/cloud destroy "$PROJECT_ID"
```

Keep `infra/terraform.tfstate` private. Reusing the same launch directory for another active project is blocked. Use only one build per project at a time.

## Run the image locally

Use native x86-64 Linux with AVX2, or Ubuntu on WSL2 with Docker integration. Upstream recommends 16 GiB of memory for normal use. The first Bazel build needs network access to get dependencies and check the library.

```bash
docker load -i artifacts/cloud/image.tar.gz
./scripts/verify rattle-candidate:0.1
docker run --rm -it rattle-candidate:0.1
```

Inside the container the working directory is `/opt/rattle/rattle`. Try `bazel --batch run //example:example`. It should print `42`. To run a host crate with a `BUILD.bazel` file, mount it as a new workspace package.

```bash
docker run --rm --mount "type=bind,src=$PWD/engine,dst=/opt/rattle/rattle/evenstep,readonly" \
  rattle-candidate:0.1 bazel --batch run //evenstep:evenstep
```

### Build locally instead

A source bootstrap requires Docker with Buildx, Git, AVX2 and substantial free disk. [Upstream](https://github.com/anthropics/rattle/blob/3237c1496bb7566637d2bacf51c67d8c984d4e56/rattle/README.md#building-from-source) estimates four to six hours on 12 cores with 32 GiB available inside Linux. An hour of silence during bootstrap can be normal.

```bash
./scripts/build
```

## Verification and publishing

1. The Dockerfile pins the Ubuntu base image, rustup, Rattle commit and Bazel 9.3.1. The notice generator uses AnTT’s existing Cargo lockfile for each temporary manifest so it can locate the yanked serde_core 1.0.229 dependency. The compiler bootstrap uses the original upstream scripts. The last two compilers must agree byte for byte. This does not prove the compiler itself correct.
2. A clean container checks the binary hashes, checks the upstream std.Path module with standalone AnTT, then runs upstream `cat`. It proves and runs a bounded successor function, then deliberately changes its postcondition. The negative check requires the expected proof diagnostic for `successor`. A broken download or syntax error fails the check.
3. [Evenstep v0.1](https://github.com/ngomes82/evenstep/tree/ef7dae7ea649983b61df6d193fe8f97324e95c18) runs its Python reference tests, builds the Rattle target and compares two executions with the reference CSV. Proof checks use the normal Bazel targets without precomputed proof archives.
4. A successful local verification records the Docker image ID in `artifacts/verified-image`. This is a local guard against mistakes, not a signed attestation. Only the maintainer should publish. Sign in to [GHCR](https://docs.github.com/en/packages/working-with-a-github-packages-registry/working-with-the-container-registry) on the local machine via `docker login ghcr.io -u ngomes82`, then run `./scripts/publish`. It pushes that exact image, pulls the registry digest and compares IDs. The immutable reference is in `artifacts/registry-ref`. Review the package visibility and test an anonymous pull before announcing a public release.

The image retains upstream sources, licenses and notices under `/opt/rattle`, plus the generated binary notices in `/opt/rattle/rattle/build/notices`. No upstream affiliation is implied.

## Check the scripts

```bash
python3 -B -m unittest discover -s tests -v
shellcheck scripts/* infra/startup.sh
./scripts/package-source
terraform -chdir=infra fmt -check
terraform -chdir=infra init -backend=false -lockfile=readonly
terraform -chdir=infra validate
```

The offline tests use stand-ins for external programs. Only the real container run can establish the compiler and replay results.
