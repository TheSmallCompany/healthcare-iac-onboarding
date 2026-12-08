# healthcare-iac-onboarding

The public home of the shared GitHub Actions and reference pipeline templates
for [Healthcare IaC](https://healthcare-iac.com) clients.

## Getting started

There is no public sign-up: the call comes first. Book a 30-minute call at
<https://calendly.com/chad-healthcare-iac/30min>, or write to the contact
address on [healthcare-iac.com](https://healthcare-iac.com).

[`ONBOARDING.md`](ONBOARDING.md) describes what happens after that.

## What's here

**Shared GitHub Actions**, used from a client pipeline as
`TheSmallCompany/healthcare-iac-onboarding/.github/actions/<name>@main`:

- [`healthcare-iac-status`](.github/actions/healthcare-iac-status/): checks
  that the infrastructure for your contract is ready before a build runs.
- [`trivyignore-register-check`](.github/actions/trivyignore-register-check/):
  fails the build when `.trivyignore` suppresses an advisory that has no entry
  in the image-scan exceptions register.
- [`assert-role-arn`](.github/actions/assert-role-arn/): deprecated, and kept
  only for pipelines copied from an older template.

**Reference templates** in
[`templates/consumer-pipeline/`](templates/consumer-pipeline/): the
build-and-promote workflow and the examples that go with it.

## License

MIT, see [`LICENSE`](LICENSE). It covers the documentation, actions and
templates in this repository. The infrastructure platform itself is operated by
The Small Company under a separate commercial agreement.
