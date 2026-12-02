# setup-environment.sh

Sets up the environment `snapshot` or `release` of a repository as described in
[`maven-deploy.yml`](maven-deploy.md#environment) and [The environment `release`](../README.md#the-environment-release),
or only checks it. It is run by hand by a maintainer with admin permission on the repository, with the
[GitHub CLI](https://cli.github.com/) logged in, `jq` installed and Bash 4.4 or newer. On macOS `/bin/bash` is 3.2,
install a newer one, e.g. with Homebrew.

```sh
scripts/setup-environment.sh --check MyCoRe-Org/<repository> snapshot
scripts/setup-environment.sh MyCoRe-Org/<repository> snapshot
scripts/setup-environment.sh MyCoRe-Org/<repository> release
```

## Options

| Option               | Description                                                                                       |
|----------------------|---------------------------------------------------------------------------------------------------|
| `--check`            | Only report what is missing or differs, change nothing. Exits with 1 if anything is missing       |
| `--app <slug>`       | Slug of the [GitHub App](../README.md#push-access) that pushes releases, default `mycore-release` |
| `--branch <pattern>` | Pattern of the version branches, repeatable, default `[0-9][0-9][0-9][0-9].[0-9][0-9].x`          |
| `--docker`           | Also the Docker Hub login `DOCKERHUB_USERNAME` and `DOCKERHUB_TOKEN`, for `docker-images`         |
| `--reset-secrets`    | Ask for all secrets, also the existing ones, e.g. to replace a token. Not together with `--check` |

The exit status is 0 if everything is set up, 1 if `--check` finds something missing and 2 on wrong usage or an
error, e.g. a failed API call. Warnings and notes do not change it.

## What it sets up

| Part                     | `snapshot`                                        | `release`                                                                            |
|--------------------------|---------------------------------------------------|--------------------------------------------------------------------------------------|
| Deployment branches      | Default branch and the version branch patterns    | The same                                                                             |
| Ruleset Version branches | Restrict creations, bypass: roles admin, maintain | The same, the GitHub App as bypass actor as well                                     |
| Ruleset Release tags     |                                                   | `v*`, restrict creations, updates and deletions, bypass: the GitHub App              |
| Environment secrets      | `MAVEN_USERNAME`, `MAVEN_PASSWORD`                | These and `MAVEN_GPG_PASSPHRASE`, `MAVEN_GPG_PRIVATE_KEY`, `RELEASE_APP_PRIVATE_KEY` |

Missing secrets are asked for on the terminal, without echo. `MAVEN_GPG_PRIVATE_KEY` and `RELEASE_APP_PRIVATE_KEY`
span several lines and are read from a file, e.g. the armored export of the signing key and the `.pem` of the
GitHub App. Existing secrets are kept unless `--reset-secrets` is given.

An existing environment keeps its required reviewers and wait timer when its deployment branches are switched to
selected branches. A ruleset of the same name and target is extended, not replaced: missing patterns, rules and bypass
actors are added, the expected bypass actors that may bypass it only for pull requests may do so always, and it is set
to active, everything else stays. Deployment branches of other patterns stay as well
and are reported as warnings.

The name of the default branch given to `--branch` is no version branch. For a repository without version branches,
`--branch main` alone sets up only `main` as deployment branch and no ruleset "Version branches", as there is no branch
to protect. Run the script again without it once the first version branch exists. An existing ruleset
"Version branches" stays unchanged and is pointed out, an existing deployment branch of a version branch pattern is
reported as warning. The output starts with the default branch and the version branches the script uses.

The script can be run again at any time, it only changes what is missing.

## What it only reports

- For `release`, whether the organization variable `RELEASE_APP_CLIENT_ID` holds the client ID of the GitHub App.
- For `release`, the rulesets that restrict pushes to the default branch or to an existing version branch without
  the GitHub App as bypass actor, or with it only for pull requests, as releases push their commit there.
  Organization rulesets whose bypass actors are not visible and classic branch protection are only pointed out.
- Repository secrets and organization secrets shared with the repository that have the name of an environment
  secret. They are readable from every branch, delete them or remove the repository from them once the deploys and
  releases of all branches run in the environment.
- The repository secrets `OSSRH_USERNAME` and `OSSRH_TOKEN` of the old snapshot workflows.
- Default permissions of `GITHUB_TOKEN` other than read.

## What it does not do

- Install the GitHub App on the repository. That needs an organization owner, the script only reminds of it.
- Set up an environment for the deploys of pull requests, see [`maven-deploy-pr.yml`](maven-deploy-pr.md#environment).
- Organization secrets and variables like `MATRIX_ACCESS_TOKEN` and `RELEASE_APP_CLIENT_ID`. The notifications run
  without environment and would not get an environment secret.
