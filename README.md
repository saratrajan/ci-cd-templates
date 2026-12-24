# CI/CD templates

Reusable GitHub Actions workflows, composite actions and a runner setup script,
kept in one place so that every repository runs the same checks and a fix is
made once. Workflows run on GitHub-hosted runners unless you pass another
`runs-on`.

## What is here

GitHub requires reusable workflows to sit directly in `.github/workflows/`, so
the categories are in the file names: `lint-`, `test-`, `build-`, `scan-` and
`release-`.

### Lint

| Workflow | Tool | Settings it reads from your repository |
| --- | --- | --- |
| [`lint-python.yml`](.github/workflows/lint-python.yml) | ruff | `pyproject.toml` or `ruff.toml` |
| [`lint-markdown.yml`](.github/workflows/lint-markdown.yml) | markdownlint | `.markdownlint.yaml` for rules, `.markdownlintignore` for folders to skip |
| [`lint-shell.yml`](.github/workflows/lint-shell.yml) | ShellCheck | `.shellcheckrc` |
| [`lint-powershell.yml`](.github/workflows/lint-powershell.yml) | PSScriptAnalyzer | a settings file you name in `settings` |
| [`lint-yaml.yml`](.github/workflows/lint-yaml.yml) | yamllint | `.yamllint`, `.yamllint.yaml` or `.yamllint.yml`; without one, a moderate built-in set |
| [`lint-json.yml`](.github/workflows/lint-json.yml) | Python's JSON parser | none; it checks syntax and repeated keys, not style |

### Review

| Workflow | Tools | What it does |
| --- | --- | --- |
| [`review-reviewdog.yml`](.github/workflows/review-reviewdog.yml) | reviewdog with actionlint, ShellCheck, hadolint, yamllint, misspell, ruff and Semgrep | Posts findings as inline review comments on a pull request, only on the lines it changes. Each tool runs only when the repository has files of its kind. Advisory by default (`fail-level: none`). Without a yamllint settings file in the repository, yamllint uses the same rules as `lint-yaml.yml` |

A caller needs `pull-requests: write`:

```yaml
on: pull_request
jobs:
  review:
    permissions:
      contents: read
      pull-requests: write
    uses: saratrajan/ci-cd-templates/.github/workflows/review-reviewdog.yml@v1.3.0
```

### Test and build

| Workflow | What it does |
| --- | --- |
| [`test-python.yml`](.github/workflows/test-python.yml) | Installs the project and runs pytest, on one or more Python versions |
| [`build-python.yml`](.github/workflows/build-python.yml) | Builds the sdist and wheel, checks them with twine, uploads them as an artifact |
| [`build-java-springboot.yml`](.github/workflows/build-java-springboot.yml) | Builds and tests a Spring Boot service with Maven or Gradle, uploads the jar as an artifact |

### Compliance and security

| Workflow | Tool | What it finds |
| --- | --- | --- |
| [`scan-secrets.yml`](.github/workflows/scan-secrets.yml) | gitleaks | Keys, tokens and passwords in the commits of a push or pull request |
| [`scan-trivy.yml`](.github/workflows/scan-trivy.yml) | Trivy | Known vulnerabilities in dependencies, infrastructure misconfigurations, and secrets, in the repository or a container image |
| [`scan-codeql.yml`](.github/workflows/scan-codeql.yml) | CodeQL | Security flaws in your own code (static analysis) |
| [`scan-dependencies.yml`](.github/workflows/scan-dependencies.yml) | Dependency review | A pull request that adds a vulnerable dependency or a disallowed licence |

### Release

| Workflow | What it does |
| --- | --- |
| [`release-tag.yml`](.github/workflows/release-tag.yml) | Works out the next semantic version from a label on the merged pull request and creates the tag |
| [`release-publish.yml`](.github/workflows/release-publish.yml) | Publishes a GitHub Release for a tag, with notes written from the merged pull requests |

### Media

| Part | What it does |
| --- | --- |
| [`media-pipeline.yml`](.github/workflows/media-pipeline.yml) | Installs the tools you list, fetches files from Google Drive, runs your script, uploads its output |
| [`setup-media-toolchain`](actions/setup-media-toolchain/action.yml) | Composite action: pinned media tools, kept between runs |
| [`drive-transfer`](actions/drive-transfer/action.yml) | Composite action: Google Drive fetch and upload with rclone |
| [`setup-ubuntu.sh`](runner/setup-ubuntu.sh) | Turns an Ubuntu 24.04 machine into a self-hosted runner |

## Using them

Add a workflow to your repository, for example `.github/workflows/ci.yml`.
Your workflow decides when the checks run; the templates only define the jobs.
For trunk-based development, run them on every pull request and on every push
to `main`:

```yaml
name: CI

on:
  pull_request:
  push:
    branches: [main]

permissions:
  contents: read
  pull-requests: read   # needed by the secret scan

concurrency:
  group: ci-${{ github.ref }}
  cancel-in-progress: ${{ github.event_name == 'pull_request' }}

jobs:
  lint-python:
    uses: saratrajan/ci-cd-templates/.github/workflows/lint-python.yml@v1.0.0

  lint-markdown:
    uses: saratrajan/ci-cd-templates/.github/workflows/lint-markdown.yml@v1.0.0

  tests:
    uses: saratrajan/ci-cd-templates/.github/workflows/test-python.yml@v1.0.0
    with:
      python-versions: '["3.12", "3.13"]'

  secrets:
    uses: saratrajan/ci-cd-templates/.github/workflows/scan-secrets.yml@v1.0.0

  trivy:
    uses: saratrajan/ci-cd-templates/.github/workflows/scan-trivy.yml@v1.0.0
```

A Spring Boot service would call the Java build in place of the Python jobs:

```yaml
  build:
    uses: saratrajan/ci-cd-templates/.github/workflows/build-java-springboot.yml@v1.0.0
    with:
      java-version: "21"
```

### Releasing on merge

The two release templates are used together, in a workflow of their own that
runs on every push to `main`:

```yaml
name: Release

on:
  push:
    branches: [main]

permissions:
  contents: read

concurrency:
  group: release
  cancel-in-progress: false

jobs:
  tag:
    permissions:
      contents: write
      pull-requests: read
    uses: saratrajan/ci-cd-templates/.github/workflows/release-tag.yml@v1.1.0

  publish:
    needs: tag
    if: needs.tag.outputs.tag != ''
    permissions:
      contents: write
    uses: saratrajan/ci-cd-templates/.github/workflows/release-publish.yml@v1.1.0
    with:
      tag: ${{ needs.tag.outputs.tag }}
```

Then label a pull request before merging it:

| Label | Meaning | Example |
| --- | --- | --- |
| `release:major` | A change that breaks existing users | `v1.4.2` to `v2.0.0` |
| `release:minor` | Something new that breaks nothing | `v1.4.2` to `v1.5.0` |
| `release:patch` | A fix | `v1.4.2` to `v1.4.3` |

A pull request with none of these labels releases nothing when it is merged,
which is right for changes to documentation. With more than one, the largest
step wins. The labels must exist in your repository; create them once under
Issues, Labels.

The two jobs are chained with `needs` on purpose. A tag created by a workflow
does not start other workflows, so a separate workflow waiting for a new tag
would never run.

## Inputs

Every workflow also takes `runs-on` (default `ubuntu-latest`).

### `lint-python.yml`

| Input | Default | Meaning |
| --- | --- | --- |
| `python-version` | `"3.13"` | Python version to run ruff on |
| `ruff-version` | `">=0.8"` | A pip version specifier for ruff |
| `paths` | `"."` | Files or folders to lint, separated by spaces |

### `lint-markdown.yml`

| Input | Default | Meaning |
| --- | --- | --- |
| `globs` | `'"**/*.md"'` | Files to lint, as quoted glob patterns separated by spaces |
| `markdownlint-version` | `"0.50.1"` | Version of the markdownlint command-line tool |

### `lint-shell.yml`

| Input | Default | Meaning |
| --- | --- | --- |
| `patterns` | `"*.sh *.bash"` | File name patterns to lint, found anywhere in the repository |
| `severity` | `warning` | The least serious finding that fails the job: `error`, `warning`, `info` or `style` |

### `lint-powershell.yml`

| Input | Default | Meaning |
| --- | --- | --- |
| `path` | `"."` | Folder searched for `.ps1`, `.psm1` and `.psd1` files |
| `severity` | `"Error,Warning"` | Severities that fail the job |
| `settings` | empty | Path to a PSScriptAnalyzer settings file in your repository |

### `lint-yaml.yml`

| Input | Default | Meaning |
| --- | --- | --- |
| `paths` | `"."` | Files or folders to lint, separated by spaces; folders are searched for `.yaml` and `.yml` files |
| `config-file` | empty | Path to a yamllint settings file, if it is not one of the standard names in the repository root |
| `strict` | `false` | Fail on warnings as well as errors |
| `python-version` | `"3.13"` | Python version to run yamllint on |
| `yamllint-version` | `">=1.35"` | A pip version specifier for yamllint |

With no settings file, the rules are yamllint's defaults minus four that
object to ordinary workflow files: line length, a `---` first line, the `on:`
key, and a comment one space after the code.

### `lint-json.yml`

| Input | Default | Meaning |
| --- | --- | --- |
| `patterns` | `"*.json"` | File name patterns to check; files tracked by git are matched anywhere in the repository |
| `exclude` | empty | Patterns to skip, separated by spaces |
| `allow-duplicate-keys` | `false` | Accept a key that appears twice in the same object |

Files that allow comments or trailing commas, such as `tsconfig.json` and the
files in `.vscode/`, are not strict JSON and will fail; list them in `exclude`.

### `test-python.yml`

| Input | Default | Meaning |
| --- | --- | --- |
| `python-versions` | `'["3.13"]'` | A JSON list of Python versions; one job runs per version |
| `install` | `-e ".[dev]"` | Arguments to `pip install` for the project |
| `pre-install` | empty | Arguments to a `pip install` that must run first, for example a CPU-only PyTorch with its own index URL |
| `test-command` | `python -m pytest -q` | The command that runs the tests |
| `cache-dependency-path` | `pyproject.toml` | The file that decides when the pip cache is refreshed |

The `install`, `pre-install` and `test-command` inputs are run as shell
commands. They come from your own workflow file, so treat them as code: never
build them from pull request titles, branch names or other text a contributor
controls.

### `build-python.yml`

| Input | Default | Meaning |
| --- | --- | --- |
| `python-version` | `"3.13"` | Python version to build with |
| `working-directory` | `"."` | Folder that holds `pyproject.toml` |
| `artifact-name` | `python-dist` | Name of the uploaded artifact; empty skips the upload |

### `build-java-springboot.yml`

| Input | Default | Meaning |
| --- | --- | --- |
| `java-version` | `"21"` | Java version |
| `distribution` | `temurin` | JDK distribution |
| `build-tool` | `auto` | `maven`, `gradle`, or `auto` to choose by which build file is present. A wrapper (`mvnw`, `gradlew`) is used when there is one |
| `working-directory` | `"."` | Folder that holds `pom.xml` or `build.gradle` |
| `skip-tests` | `false` | Build without running the tests |
| `artifact-name` | `app-jar` | Name of the uploaded artifact; empty skips the upload |

### `scan-secrets.yml`

| Secret | Meaning |
| --- | --- |
| `GITLEAKS_LICENSE` | Only needed when the calling repository belongs to an organisation |

The calling workflow must grant `contents: read` and `pull-requests: read`.

### `scan-trivy.yml`

| Input | Default | Meaning |
| --- | --- | --- |
| `scan-type` | `fs` | `fs` for the repository's files, `image` for a container image |
| `scan-ref` | `"."` | For `fs`, the folder to scan |
| `image-ref` | empty | For `image`, the image to scan |
| `scanners` | `"vuln,misconfig,secret"` | What to look for; `license` is also available |
| `severity` | `"CRITICAL,HIGH"` | Severities that fail the job |
| `ignore-unfixed` | `true` | Ignore vulnerabilities with no fixed version yet |
| `fail-on-findings` | `true` | Fail the job when something is found; `false` only reports |
| `upload-sarif` | `false` | Also send results to the Security tab. The calling job must then grant `security-events: write` |

### `scan-codeql.yml`

| Input | Default | Meaning |
| --- | --- | --- |
| `languages` | required | A JSON list, for example `'["python"]'` or `'["java-kotlin"]'` |
| `build-mode` | `none` | `none` for interpreted languages, `autobuild` for compiled ones |
| `queries` | `security-extended` | Query suite |

The calling job must grant `security-events: write`. Free for public
repositories; private ones need GitHub Advanced Security.

### `scan-dependencies.yml`

| Input | Default | Meaning |
| --- | --- | --- |
| `fail-on-severity` | `high` | The least serious vulnerability that fails the job |
| `deny-licenses` | empty | Licences to refuse, as SPDX ids separated by commas |

Runs on pull requests only; on other events the job is skipped. The calling repository must have the
dependency graph switched on (Settings, Advanced Security, Dependency graph);
without it the job fails with "Forbidden".

### `release-tag.yml`

The calling job must grant `contents: write` and `pull-requests: read`.

| Input | Default | Meaning |
| --- | --- | --- |
| `bump` | empty | Force `major`, `minor` or `patch` and ignore the labels |
| `label-prefix` | `"release:"` | The start of the label names |
| `tag-prefix` | `v` | The start of the tag names, before the version number |
| `initial-version` | `"0.0.0"` | The version to count from when there is no version tag yet |
| `dry-run` | `false` | Work out the tag and report it, but create nothing. Always on for pull request events |

| Output | Meaning |
| --- | --- |
| `tag` | The tag for this commit, such as `v1.2.0`; empty when there is nothing to release |
| `version` | The tag without its prefix, such as `1.2.0` |
| `bump` | The step that was applied, or empty |
| `created` | `true` when this run created the tag |

Running it again for a commit that already has a version tag reports that tag
and creates nothing.

### `release-publish.yml`

The calling job must grant `contents: write`.

| Input | Default | Meaning |
| --- | --- | --- |
| `tag` | required | The tag to publish a release for; it must exist |
| `title` | empty | The release title; empty means the tag name |
| `generate-notes` | `true` | Let GitHub write the notes from the pull requests merged since the previous release |
| `notes` | empty | Text for the notes; with `generate-notes`, placed above the generated list |
| `draft` | `false` | Save the release as a draft |
| `prerelease` | `false` | Mark the release as a pre-release |
| `dry-run` | `false` | Check the tag and report, but create nothing |

The output `url` is the address of the release. Running it again for a tag
that already has a release changes nothing.

### `media-pipeline.yml`

```yaml
jobs:
  render:
    uses: saratrajan/ci-cd-templates/.github/workflows/media-pipeline.yml@v1.2.0
    with:
      runs-on: '["self-hosted", "build"]'
      tools: ffmpeg python chrome
      requirements: requirements.txt
      script: scripts/render.py
      args: --input "data/one.json"
      upload-folder: out
      upload-folder-id: ${{ vars.DRIVE_OUTPUT_FOLDER }}
    secrets:
      GOOGLE_OAUTH_TOKEN: ${{ secrets.GOOGLE_OAUTH_TOKEN }}
```

The workflow takes its two actions from its own commit, so the version you call
is the version of everything it runs.

| Input | Default | Meaning |
| --- | --- | --- |
| `runs-on` | `ubuntu-latest` | A label, or a JSON list such as `'["self-hosted","build"]'` |
| `script` | required | Script to run, from `working-directory`. `.py`, `.sh` and `.js` files get their interpreter |
| `args` | empty | Arguments for the script |
| `working-directory` | `"."` | Folder the script runs in |
| `tools` | empty | Tools to install; see `setup-media-toolchain` below |
| `python-version` | `"3.13"` | Python version |
| `node-version` | `"22"` | Node version |
| `node-cache-dependency-path` | empty | A `package-lock.json`; turns on the npm cache |
| `requirements` | empty | Python requirements file |
| `whisper-model` | `small.en` | faster-whisper model |
| `drive-manifest` | empty | Manifest of Drive files to fetch first |
| `drive-folder-id` | empty | A folder to fetch, or the folder manifest names are relative to |
| `drive-destination` | `"."` | Where fetched files are written |
| `upload-folder` | empty | Local folder or file to upload after the script succeeds |
| `upload-folder-id` | empty | Drive folder to upload into |
| `drive-dry-run` | `false` | Report the Drive transfers without doing them |
| `artifact-name` | `preview` | Name of the artifact |
| `artifact-path` | empty | A small file or folder to attach to the run |
| `artifact-max-mb` | `10` | Refuse a larger artifact |
| `artifact-retention-days` | `7` | How long it is kept |
| `timeout-minutes` | `60` | Job time limit |

`script` and `args` are run by the shell. They come from your own workflow file,
so treat them as code: never build them from text a contributor controls.

| Secret (all optional) | Meaning |
| --- | --- |
| `GOOGLE_OAUTH_TOKEN` | Drive sign-in, see `drive-transfer` below |
| `GOOGLE_OAUTH_CLIENT_ID`, `GOOGLE_OAUTH_CLIENT_SECRET` | Only if the token was made with your own OAuth client |
| `GOOGLE_SA_JSON` | A service account key, used when there is no OAuth token |
| `ELEVENLABS_API_KEY` | Set in the script's environment only |

The calling job needs `contents: read`.

### `setup-media-toolchain`

```yaml
      - uses: saratrajan/ci-cd-templates/actions/setup-media-toolchain@v1.2.0
        with:
          tools: ffmpeg chrome python whisper
          requirements: requirements.txt
```

| Input | Default | Meaning |
| --- | --- | --- |
| `tools` | required | Any of `ffmpeg node python chrome whisper gh gcloud rclone elevenlabs` |
| `node-version` | `"22"` | Node version, for `node` |
| `node-cache-dependency-path` | empty | A `package-lock.json`; turns on the npm cache |
| `python-version` | `"3.13"` | Python version, for `python`, `whisper` and `elevenlabs` |
| `requirements` | empty | Requirements file, installed into the virtual environment; needs `python` |
| `whisper-model` | `small.en` | Model to have ready, for `whisper` |
| `whisper-revision` | empty | Model revision; `tiny.en`, `base.en` and `small.en` are pinned |
| `cache-dir` | `~/.cache/media-toolchain` | Where the tools are kept |

The versions and checksums are in
[`versions.env`](actions/setup-media-toolchain/versions.env). Linux x64 only.
On a GitHub-hosted runner the folder is saved in the Actions cache; a
self-hosted runner keeps it on disk (delete the folder to reclaim space).

Each tool is added to `PATH`. Also set: `CHROME_HEADLESS_SHELL`,
`WHISPER_MODEL_DIR` and `VIRTUAL_ENV`. Outputs give the paths and versions:
`cache-dir`, `ffmpeg`, `ffprobe`, `ffmpeg-version`, `node-version`, `python`,
`python-version`, `venv`, `chrome-path`, `chrome-version`, `whisper-model`,
`whisper-model-dir`, `gh-version`, `gcloud-version`, `rclone`, `rclone-version`
and `elevenlabs-version`.

### `drive-transfer`

```yaml
      - uses: saratrajan/ci-cd-templates/actions/drive-transfer@v1.2.0
        with:
          mode: fetch
          manifest: drive-manifest.json
          oauth-token: ${{ secrets.GOOGLE_OAUTH_TOKEN }}
```

| Input | Default | Meaning |
| --- | --- | --- |
| `mode` | required | `fetch` or `upload` |
| `oauth-token` | empty | The token JSON from `rclone authorize drive`; wins over the service account |
| `oauth-client-id`, `oauth-client-secret` | empty | Your own OAuth client, if the token was made with one |
| `service-account-json` | empty | A service account key |
| `manifest` | empty | `fetch`: manifest file in your repository |
| `folder-id` | empty | `fetch`: folder to copy, or the folder manifest names are relative to |
| `destination` | `"."` | `fetch`: where files are written |
| `source` | empty | `upload`: local file or folder |
| `destination-folder-id` | empty | `upload`: Drive folder to upload into |
| `dry-run` | `false` | Check the inputs and report; needs no credentials |

The output `files` is the number of files.

A manifest names files by id, or by path inside a folder. `dest` is relative to
`destination`; `size`, `md5` and `sha256` are checked when given, and a file
that already matches its checksum is not downloaded again.

```json
{
  "folder_id": "ID-OF-A-FOLDER",
  "files": [
    { "id": "ID-OF-A-FILE", "dest": "assets/logo.png", "sha256": "..." },
    { "name": "music/theme.mp3" }
  ]
}
```

Two ways to sign in:

- **Your own account.** Run `rclone authorize "drive"` once on a machine with a
  browser and save the JSON it prints as a secret. It can do what you can.
- **A service account.** Share the folder with its address. It can read, but it
  has no storage quota, so it cannot upload into a My Drive folder; uploads
  need a shared drive (Google Workspace).

The key or token is written to a private temporary file that is deleted when the
step ends.

### `runner/setup-ubuntu.sh`

> Register a self-hosted runner on **private repositories only**. On a public
> repository a pull request from a fork could run its code on your machine.

On an Ubuntu 24.04 x64 machine:

```bash
curl -fsSLO https://raw.githubusercontent.com/saratrajan/ci-cd-templates/v1.2.0/runner/setup-ubuntu.sh
sudo bash setup-ubuntu.sh --url https://github.com/OWNER/PRIVATE-REPO --labels build
```

It asks for the registration token (Settings, Actions, Runners, New runner), or
reads `RUNNER_TOKEN` (use `sudo --preserve-env=RUNNER_TOKEN`). It installs the
base packages (including `tesseract-ocr`, for checks that read text off rendered frames), makes a swap file when RAM is small, creates the `gha-runner`
account, and installs the runner as a systemd service. Running it again skips
what is done. Tools such as ffmpeg come from `setup-media-toolchain`.

| Option | Default | Meaning |
| --- | --- | --- |
| `--url` | required | The private repository |
| `--name` | host name | Runner name |
| `--labels` | empty | Extra labels, separated by commas |
| `--swap-size` | `auto` | `auto` makes 4G when RAM is under 8 GB; `0` makes none |
| `--work-dir` | `<runner-dir>/_work` | Job work folder |
| `--runner-dir` | `/opt/actions-runner` | Where the runner is installed |
| `--user` | `gha-runner` | Account the service runs as |
| `--runner-version`, `--runner-sha256` | pinned | Another runner release |
| `--replace` | off | Register again |
| `--no-register` | off | Stop before registration |
| `--dry-run` | off | Only report |

## Versions

Releases follow [semantic versioning](https://semver.org): `v1.1.0` adds a
template or an input, `v1.0.1` fixes one, and `v2.0.0` changes something that
breaks callers. Each version is a tag with a release that lists what changed,
and a published tag never moves.

Call the templates by version, as in `@v1.0.0`, not by branch. To adopt a
newer release, change the version in the calling workflow.

## Changing a template

This repository is trunk-based: branch from `main`, open a pull request, and
merge when the checks pass. Its self-check validates every workflow file with
actionlint and runs each template against a small fixture in
`tests/fixtures/`, so a broken template is caught here first. A new template
needs a fixture and a job in `self-check.yml`.

Releases are made by [`release.yml`](.github/workflows/release.yml), which
uses the two release templates on this repository itself. Label the pull
request `release:major`, `release:minor` or `release:patch` and the version
is tagged and published when it is merged; leave the label off for a change
that needs no release.

## Licence

[MIT](LICENSE).
