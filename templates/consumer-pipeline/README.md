# Consumer pipeline reference templates

These files are **starting points** that customer repositories copy into
their own application repo and then own. They are not reusable workflows
(no `workflow_call`) — copying-and-owning means customers can adapt the
pipeline to their needs without coupling to healthcare-iac's release
cadence.

| File                            | What it is                                                                                                                                                                                                                                                                                                                        |
| ------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `build-and-promote.yml`         | The GitHub Actions workflow customers copy into `.github/workflows/`. Builds, **scans**, signs and pushes a container image, opens an overlay-bump PR, and gates promotion through `healthcare-iac-status`. A dev build also deploys the image to your container services; see [Container services](#container-services-preview). |
| `healthcare-iac-status.example` | A small snippet showing how to call the `healthcare-iac-status` composite action with the right inputs.                                                                                                                                                                                                                           |
| `kustomization-bump.example`    | What an auto-generated overlay-bump PR looks like — the diff customers will see when their image promotes through environments.                                                                                                                                                                                                   |
| `kyverno-image-signing.example` | The cluster-side Kyverno verify-image policy snippet that runs in the workload account. Reference only — the policy is applied by healthcare-iac, not the customer.                                                                                                                                                               |

## Placeholders

The reference workflow contains placeholders. The onboarding service gives
you their values when you reach that step:

| Placeholder               | Replaced with                                                       |
| ------------------------- | ------------------------------------------------------------------- |
| `{{ .CustomerCode }}`     | Your assigned customer code (e.g., `acme1`)                         |
| `{{ .OwnerRepo }}`        | Your `<owner>/<repo>` (e.g., `acme/healthcare-app`)                 |
| `{{ .EcrRepoPrefix }}`    | ECR repo prefix from `cicd.ecr_repo_prefix` (default `healthcare/`) |
| `{{ .DevAccountId }}`     | AWS account ID for the dev workloads account                        |
| `{{ .StagingAccountId }}` | AWS account ID for the staging workloads account                    |
| `{{ .ProdAccountId }}`    | AWS account ID for the prod workloads account                       |

## How to use these files

Onboarding starts with a call (see [`ONBOARDING.md`](../../ONBOARDING.md)).
After that, the onboarding service walks you through these steps:

1. Copy the contents of `build-and-promote.yml` into
   `.github/workflows/build-and-promote.yml` in your application repo and
   fill in the placeholders.
2. Create the GitHub Environments `dev`, `staging` and `prod` (see
   [Environment variable convention](#environment-variable-convention)).
3. Configure branch protection on `deploy/overlays/staging/**` and
   `deploy/overlays/prod/**`.
4. Push to `main` — first run should produce a green build, image push,
   and overlay-bump PR for `dev`. If a container service runs that
   repository, the build also deploys the image to it in `dev`.

## Environment variable convention

Each env job (`build-dev`, `promote-staging`, `promote-prod`), each
deploy job (`deploy-image-dev`, `-staging`, `-prod`) and the `status` job
declare a job-level `environment:`. When your repository is
connected during onboarding, Healthcare IaC writes a single env-scoped
variable `AWS_ROLE_ARN` to each GitHub Environment — GitHub's
variable-scoping rules then ensure each job reads its own environment's
role. No suffix-by-string switching, no per-env variable names.

To check, run this for each of `dev`, `staging` and `prod`:

```sh
gh variable list --env dev
```

Each should list `AWS_ROLE_ARN`. If one is missing, tell the onboarding
service; don't set it by hand.

The reference template assumes this convention. If you copied an earlier
version that used `vars.AWS_ROLE_ARN_DEV / _STAGING / _PROD`, migrate it:

1. Replace each `vars.AWS_ROLE_ARN_<ENV>` with `vars.AWS_ROLE_ARN`.
2. Make sure every job that reads it declares `environment:` (`dev` for
   `status` and `build-dev`).
3. Delete the `Pre-flight: assert AWS_ROLE_ARN_<ENV> is set` steps.

## Container services (preview)

This section applies only if your `infra-contract.yaml` has `services:`,
container services that run one of your images on ECS Fargate. A service
runs the image tagged `run` in its repository.

- **Dev builds deploy by default.** After a dev build pushes an image under
  its commit tag, the step "Deploy the new image to its services" deploys it
  to every service that runs that repository. It moves `run` to the new
  image, rolls the service out
  (`aws ecs update-service --force-new-deployment`), waits for the service
  to settle, and fails unless every running task runs the new digest. A
  repository that no service runs is left alone. Staging and prod services
  change only when someone runs the deploy step below.
- **Approving images by hand.** Set `APPROVE_IMAGES_BY_HAND: "true"` in the
  pipeline's `env:` and builds never deploy. A build then pushes only its
  commit tag and prints the image's digest. `run` stays where it is, and
  nothing new runs until someone deploys that digest with the deploy step.
  The default, `"false"`, is the behaviour above.
- **Deploying an approved image, or going back to an earlier one.** Run the
  pipeline by hand on `main` with `target_env`, `deploy_service` (a service
  id from your contract) and `deploy_digest`:

  ```sh
  gh workflow run build-and-promote.yml --ref main \
    -f target_env=dev -f deploy_service=<id> -f deploy_digest=sha256:<64 hex>
  ```

  The deploy step refuses a digest the repository does not hold, moves `run`
  to it, forces a new deployment, waits for the service to settle, and fails
  unless every running task runs that digest; then it prints it. Going back
  is the same step with an earlier digest: `deployment_status` lists the
  digests each service ran. GitHub records who ran it: the run shows who
  triggered it, and the step writes it in the run's summary.

- **Database changes are not undone.** The deploy step changes only which
  image runs. It does not undo database changes: going back to an image
  from before a schema migration needs the database restored as well.

## Image scanning

Every build job scans the image with [Trivy][trivy] **between `docker build`
and `docker push`**. A HIGH or CRITICAL vulnerability that has a fix available
fails the job, so the vulnerable artifact never reaches ECR at all.

The threshold is `severity: HIGH,CRITICAL` with `ignore-unfixed: true`, so
everything it reports is actionable by rebuilding on a patched base image.
Measured 2026-09-11 with those exact flags: `alpine:latest` 2 findings,
`python:3.9-slim` 58, `gcr.io/distroless/static-debian12:nonroot` 0. The
threshold discriminates — it is neither theatre nor a blanket block.

### If the scan fails your build

In order of preference:

1. **Rebuild on a patched base image.** Most findings disappear here.
2. **Upgrade the offending package.**
3. **Drop the package** if your image does not need it. Distroless and static
   base images carry almost nothing.
4. **Suppress it, with an expiry.** Add the advisory to `.trivyignore` at the
   root of your repo — Trivy reads that path automatically, no workflow change
   needed — and give it an expiry date:

   ```
   # member-service ships no HTTP server; CVE is unreachable. Fix due in 1.4.
   CVE-2026-1234 exp:2026-12-31
   ```

   Record the decision in your exceptions register in the same PR — see
   [Suppressing a finding](#suppressing-a-finding). The build fails without
   it.

**Do not** suppress by lowering `severity` or setting `exit-code: "0"`. Either
one disables the gate for every future finding rather than the one you
accepted, and the scan still appears in your logs — so the pipeline looks
scanned while nothing can ever block.

### Suppressing a finding

A `.trivyignore` line is only half of a suppression. The other half is an
`ISE-NNN` entry in your repository's image-scan exceptions register at
`docs/security/image-scan-exceptions.md` — the audit record of what was
suppressed, why it is safe, who accepted it, and when it must be re-validated.
Each entry is a level-2 `## ISE-NNN — <title>` heading followed by a table.
The check reads the `**Advisory ID**` and `**Re-validate by**` rows; the rest
are the audit record. Set `Re-validate by` no more than 90 days out, and use
the same date as the `exp:` on the `.trivyignore` line, so the suppression and
its paperwork expire together. Copy this for each entry:

```markdown
## ISE-001 — <one-line title>

| Field              | Value                                     |
| ------------------ | ----------------------------------------- |
| **Advisory ID**    | `CVE-YYYY-NNNNN` or `GHSA-xxxx-xxxx-xxxx` |
| **Package**        | `<name>@<version>`                        |
| **Image / repo**   | `<ecr repo>` in `<env>`                   |
| **Consumer repo**  | `<owner>/<repo>`                          |
| **Severity**       | HIGH / CRITICAL                           |
| **Accepted by**    | <name, email>                             |
| **Accepted date**  | YYYY-MM-DD                                |
| **Re-validate by** | YYYY-MM-DD                                |
| **Source PR**      | <link>                                    |

**Why it is safe:** <justification — reachability, compensating control,
no exploit path in this deployment>

**Verification command:** <a command an auditor can run to reproduce the
assessment>
```

When the fix ships, remove the `.trivyignore` line and the entry in the same
PR.

Every build job runs the [`trivyignore-register-check`][register-check] action
**immediately before the Trivy scan**. It reads `.trivyignore` and
`.trivyignore.yaml` and fails the build when:

- a suppressed advisory ID (`vulnerabilities` and `secrets` IDs in the YAML
  form; every ID in the plain form) has no matching `ISE-NNN` entry, or the
  register file does not exist;
- a suppression has already expired (`exp:` / `expired_at` before today) but is
  still present — Trivy already ignores it, so the line is dead and the register
  entry is misleading;
- the register exists but cannot be read or parsed, or any date is malformed —
  undeterminable is not the same as valid.

An entry that is past its `Re-validate by` date produces a warning, not a
failure. Because the check runs before the scan, an undocumented suppression
fails the build before it can silence anything — which is why the
`.trivyignore` line and the register entry belong in the same PR.

### This does not replace runtime scanning

Amazon Inspector runs against what is already in ECR and rescans continuously.
The two cover different windows: no build-time gate can find a CVE that did
not exist when it ran, and Inspector only sees images that already reached the
registry. This gate's win is that Inspector goes quiet, not that it becomes
unnecessary.

[trivy]: https://trivy.dev/
[register-check]: ../../.github/actions/trivyignore-register-check/

## What's NOT in these templates

- **Application-specific build logic.** The `build-and-promote.yml`
  workflow builds a generic container; replace the `docker build` step
  with whatever your app needs (Go build, npm build, Maven, etc.).
- **Test orchestration.** The reference workflow doesn't run unit/integration
  tests — that's your repo's existing CI workflow. Wire `build-and-promote`
  to run after your tests pass (e.g., via `workflow_run`).
- **Kubernetes deploys.** For workloads on the cluster, the workflow only
  builds + pushes images and bumps overlays. ArgoCD in the workload account
  does the actual deploy. Container services are the exception: the
  workflow deploys those itself (see [Container services](#container-services-preview)).

## References

- [`ONBOARDING.md`](../../ONBOARDING.md) — how onboarding starts
- [`.github/actions/healthcare-iac-status/`](../../.github/actions/healthcare-iac-status/) — composite action source
- [`.github/actions/trivyignore-register-check/`](../../.github/actions/trivyignore-register-check/) — the register check's source
