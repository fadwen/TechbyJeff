# New-post email for a Hugo site

Example code for emailing each new post of a Hugo blog to subscribers through Amazon SES, with a
double opt-in signup form served by Azure Static Web Apps managed Functions.

It is a sanitized copy of what runs behind [techbyjeff.net](https://www.techbyjeff.net), whose own
repository is private. The domain, the sender name and the AWS profile name are replaced with
`example.com` stand-ins, and the blog's build steps are left out of the deploy workflow. The code is
otherwise the code the blog runs.

- A GitHub Actions job finds posts that were published for the first time and sends each one to
  every opted-in contact on an SES contact list, once.
- A PowerShell script does the sending and records each send on the contact, so a re-run carries
  on where the last one stopped.
- Two HTTP Functions add a pending contact, send a confirmation, and opt the contact in when its
  owner presses a button.
- A weekly workflow removes signups that were never confirmed.

It is for someone building the same thing on their own site. It is not a package: read it, copy the
parts you need, and change the names.

## Contents

- [Quick start](#quick-start)
- [Requirements](#requirements)
- [What is in the folder](#what-is-in-the-folder)
- [Installation](#installation)
- [Configuration](#configuration)
- [Usage](#usage)
- [Troubleshooting](#troubleshooting)
- [Tests](#tests)
- [License](#license)

## Quick start

Neither command needs an AWS account. Run them from this folder.

```powershell
pwsh scripts/Send-PostEmail.ps1 -Slug example-post -PreviewDir ./preview -SkipAgeCheck
Get-Content -LiteralPath ./preview/example-post.txt
```

Expected output:

```text
Preview of 'example-post' written to ./preview (subject: It's an Example Post)
It's an Example Post

A post that exists so the preview command has something to render. Its title has an apostrophe in it, which the front matter reader has to turn back into one.

Read it: https://www.example.com/example-post/

--
You get this because you asked for an email when Example Blog publishes.
Unsubscribe: {{amazonSESUnsubscribeUrl}}
```

SES fills in the unsubscribe placeholder when it sends. `-SkipAgeCheck` is there because the script
skips a post dated more than 14 days ago.

Next: [Installation](#installation) and [Configuration](#configuration).

## Requirements

| Component | Minimum | Declared in |
| --- | --- | --- |
| PowerShell | 7.0 | The `#requires` line of each script |
| Node.js | 22 | `engines` in [api/package.json](api/package.json) |
| AWS CLI | Version 2, on the runner or computer that sends | Called by [scripts/lib/Ses.ps1](scripts/lib/Ses.ps1) |
| Hugo with the PaperMod theme | Not pinned here | The pages use PaperMod front matter keys |

The scripts need no PowerShell modules.

<details>
<summary>Permissions and access</summary>

Three identities call SES, and each one needs only the operations listed.

| Identity | Used by | SES operations it calls |
| --- | --- | --- |
| A role that GitHub Actions assumes over OIDC | The `email` job and `newsletter-test.yml` | `SendEmail`, `ListContacts`, `GetContact`, `UpdateContact` |
| A second role that GitHub Actions assumes | `newsletter-prune.yml` | `ListContacts`, `GetContact`, `DeleteContact` |
| An IAM user whose access key is in the Static Web Apps settings | The signup Functions | `SendEmail`, `GetContact`, `CreateContact`, `UpdateContact` |

The IAM policies and the role trust policies are not part of this example.

</details>

## What is in the folder

| Path | Purpose |
| --- | --- |
| [workflows/deploy.yml](workflows/deploy.yml) | A deploy job with a placeholder build step, followed by the `email` job |
| [workflows/newsletter-test.yml](workflows/newsletter-test.yml) | Sends one live post by hand, to the test address or to everyone |
| [workflows/newsletter-prune.yml](workflows/newsletter-prune.yml) | Removes unconfirmed signups on a schedule |
| [scripts/Send-PostEmail.ps1](scripts/Send-PostEmail.ps1) | Sends a post to each opted-in contact and records the result on the contact |
| [scripts/Remove-PendingContact.ps1](scripts/Remove-PendingContact.ps1) | Deletes contacts that never confirmed |
| [scripts/lib/Ses.ps1](scripts/lib/Ses.ps1) | The SES calls both scripts share, through the AWS CLI |
| [scripts/lib/FrontMatter.ps1](scripts/lib/FrontMatter.ps1) | A small front matter reader |
| [scripts/lib/published.sh](scripts/lib/published.sh) | Shell functions that find newly published posts in a range of commits |
| [api/](api/) | The signup Functions and their tests |
| [content/](content/) | The subscribe pages, and one example post for the preview |
| [layouts/_shortcodes/turnstile.html](layouts/_shortcodes/turnstile.html) | Writes the Cloudflare Turnstile widget into the form when a site key is set |
| [assets/css/extended/subscribe.css](assets/css/extended/subscribe.css) | Styles for the subscribe pages |
| [hugo.example.toml](hugo.example.toml) | The `hugo.toml` blocks to merge into your own |
| [staticwebapp.config.example.json](staticwebapp.config.example.json) | The Functions runtime and a content security policy that allows Turnstile |

## Installation

Copy the folders into the root of your Hugo repository. Two paths change on the way:

| Here | In your repository |
| --- | --- |
| `workflows/` | `.github/workflows/` |
| `staticwebapp.config.example.json` | `static/staticwebapp.config.json`, merged with what you have |

Then merge [hugo.example.toml](hugo.example.toml) into your `hugo.toml`, and replace the placeholder
build step in `deploy.yml` with your own.

Check the copy with the commands under [Quick start](#quick-start) and [Tests](#tests).

## Configuration

Values to change in the code:

| Value | Where |
| --- | --- |
| Site address | `-Site` in `scripts/Send-PostEmail.ps1`, and `site` in `api/src/functions/signup.js` |
| Sender | `$From` in `scripts/Send-PostEmail.ps1`, and `FROM` in `api/src/lib/ses.js` |
| Contact list, topic and Region | The parameters of both scripts, `api/src/lib/ses.js`, and `aws-region` in the workflows |
| Configuration set | `$ConfigurationSet` in `scripts/Send-PostEmail.ps1`, and `sendConfirmation` in `api/src/lib/ses.js` |
| The wording of both emails | `Format-PostText` and `Format-PostHtml` in the send script, `confirmationEmail` in `api/src/lib/handlers.js` |

GitHub repository settings:

| Name | Kind | Purpose |
| --- | --- | --- |
| `NEWSLETTER_MODE` | Variable | `off` or unset sends nothing, `self` sends to the test address, `live` sends to everyone |
| `NEWSLETTER_TEST_ADDRESS` | Secret | The one address that `self` mode sends to |
| `AWS_SEND_ROLE_ARN` | Variable | The role that the send jobs assume |
| `NEWSLETTER_PRUNE` | Variable | `on` lets the scheduled prune run |
| `AWS_PRUNE_ROLE_ARN` | Variable | The role that the prune job assumes |

Static Web Apps application settings:

| Name | Purpose |
| --- | --- |
| `TOKEN_SECRET` | Seals the confirm link's token |
| `AWS_REGION`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | Read by the AWS SDK in the Functions |
| `TURNSTILE_SECRET` | Optional. The Functions check Turnstile tokens only while it is set |

## Usage

### Preview an email

```powershell
pwsh scripts/Send-PostEmail.ps1 -Slug example-post -PreviewDir ./preview -SkipAgeCheck
```

Writes `example-post.html` and `example-post.txt` without calling AWS.

### Dry run against the real list

```powershell
$env:AWS_PROFILE = 'example-blog'
$env:NEWSLETTER_TEST_ADDRESS = 'you@example.com'
pwsh scripts/Send-PostEmail.ps1 -Slug example-post -Mode self -SkipAgeCheck -WhatIf
```

Reads the contact list and each recipient's record, sends nothing and writes nothing. It needs the
AWS CLI, a profile that can read the list, and a test address that is an opted-in contact.

### Count the unconfirmed signups

```powershell
$env:AWS_PROFILE = 'example-blog'
pwsh scripts/Remove-PendingContact.ps1 -WhatIf
```

Reports how many contacts would be deleted and deletes none.

## Troubleshooting

<details>
<summary>Every signup comes back with the "check hadn't finished" note</summary>

- Cause: `TURNSTILE_SECRET` is set and the page has no widget, because `params.turnstile.siteKey` is
  empty or has not been deployed.
- Solution: deploy the site key first, or remove the secret.

</details>

<details>
<summary>A post went to nobody</summary>

- Cause: the script skips a post dated more than 14 days ago, and the job leaves out a push that
  published more than two posts. Both write a warning to the run.
- Solution: send it with `newsletter-test.yml` in `live` mode.

</details>

<details>
<summary>SES refuses a contact update</summary>

- Cause: a contact's `AttributesData` holds 1,000 characters at most. SES answers a longer write
  with "Attributes must be valid JSON and it can contain up to 1000 characters".
- Solution: the send script trims what it writes to 850 characters. Count any field you add to a
  contact against that limit.

</details>

## Tests

```bash
cd api
npm ci
npm test
```

The handlers run against an in-memory SES, so the tests need no AWS account. The PowerShell scripts
and the workflows have no tests in this folder, and the workflows have not been run from it.

## License

See [LICENSE](../../LICENSE) in the repository root.
