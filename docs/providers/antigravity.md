# Antigravity

Tracks pool quotas for Antigravity (Google's AI IDE) by asking the app or `agy` CLI running on your Mac, plus token usage and estimated spend from your local conversations.

## What it tracks

Antigravity reports two shared quota pools, each with a rolling 5-hour and a weekly window. Eligible accounts can also have a separate Gemini 4 Argon weekly quota:

| Metric | Meaning |
|---|---|
| Session | The shared Gemini pool, rolling 5-hour window |
| Weekly | The same Gemini pool's weekly window |
| Argon Weekly | The separate Gemini 4 Argon weekly quota, when reported |
| Claude | The shared non-Gemini pool (Claude, GPT-OSS, …), rolling 5-hour window |
| Claude Weekly | The same non-Gemini pool's weekly window |
| Usage Trend | Daily token usage from local Antigravity conversations |
| Today / Yesterday / Last 30 Days | Local token usage and estimated API-equivalent spend |

When Antigravity reports your subscription tier (such as `Pro` or `Ultra`), OpenUsage shows it beside the provider name.

The shared Gemini pool is named Session and Weekly to match the other providers' rows. Paid Pro plans have a separate Argon weekly quota; Ultra includes Argon in its larger shared Gemini quota, shown by Session and Weekly. The shared non-Gemini pool (Claude and GPT models) is shown under the Claude name, like Codex's Spark pair. The quota API reports fractions, while token usage and estimated spend come separately from local conversation databases.

Argon Weekly reads **No data** when the response does not provide a usable separate weekly quota, including older endpoints and accounts without access. OpenUsage uses the returned quota information rather than guessing availability from the plan name.

While a pool's rolling 5-hour window has no usage yet, that meter reads **Not started** on the trailing label instead of a reset countdown; hover explains that the session begins after your first message. The weekly meters always show a normal reset countdown.

## Where credentials come from

OpenUsage doesn't read Antigravity's sign-in from your Keychain, and it never contacts Google for your quotas. It asks an Antigravity process that is already running on your Mac, over a local connection (`127.0.0.1`):

- **The Antigravity app** — OpenUsage talks to the app's local language server.
- **The `agy` CLI** — the same local service, while `agy` is running.
- **Antigravity inside T3 Code** — T3 Code runs Antigravity as an agent (`agy acp` or `antigravity acp`), which offers the same service while it runs.

If several are running, OpenUsage uses the first one that answers.

When none is running, live quotas and your plan can't be read. Token usage and spend still show, because they come from conversation files on your Mac. The quota meters read **No data**, and a warning beside the provider name says *Start Antigravity or run `agy` to see live quotas.* If there is no local usage either, you see that message as an error.

## Spend and usage history

OpenUsage reads generation token counts, including the fixed system prompt, from every `~/.gemini/antigravity*/conversations` store (the `agy` CLI, the Antigravity IDE, the Antigravity 2.0 app, and ACP sessions), plus the stores T3 Code keeps for its Antigravity agent under `~/.t3/userdata/providers/antigravity/`, and estimates their API-equivalent cost using the shared [model pricing](../pricing.md). Today, Yesterday, and Last 30 Days contribute to the Total Spend card alongside the other providers. These are estimates, not charges from your Antigravity subscription, and conversation data never leaves your Mac. Previously scanned conversations are reused on refresh, so only new generation records need to be read.

Each model call counts on the day its own conversation steps ran, so a conversation that runs past midnight is split between the two days.

When the model picker is on its default, Antigravity logs a placeholder ID (`gemini-default`, `gemini-pro-default`) and records the model that actually served the turn as a display label such as "Gemini 3.1 Pro (High)". OpenUsage prices those turns by that label, falling back to the placeholder ID when the label has no known rate (`gemini-pro-default` prices as Gemini 3.1 Pro).

Some models are logged under an ID that price lists don't use. Gemini Helium, for example, is logged as `gemini-4-helium`, but price lists call it `gemini-helium`. When the ID has no known rate, OpenUsage tries the label next, first as written and then as a price-list name without the effort level (`Gemini Helium (High)` becomes `gemini-helium`). A label with any other qualifier, such as `(Fast)`, isn't turned into a name, because its rate could be different. Anything that still cannot be priced remains visible in the unknown-models warning.

The model breakdown groups by model family: effort variants such as `gemini-3.1-pro-low`, display labels, and placeholder IDs all count under one `gemini-3.1-pro` row, since they bill at the same rate. Names OpenUsage cannot map keep their raw text. Prompt-context records that carry no model and no generated tokens are not generations and are ignored. So are calls that failed before the model generated anything, for example because a limit was reached.

Subagents that Antigravity launches with a model tier (`flash_lite`, `flash`, `pro`) are logged with a `-tiered` model ID, such as `gemini-3.7-flash-tiered`. That is the same model at the same rate, so it counts under the base model's row.

Gemini 4 Argon trial, preview, and effort variants use the bundled [Argon API rates](../pricing.md) and share one `gemini-4-argon` breakdown row. Pricing updates also restore token counts and estimated spend for previously scanned local Argon conversations on refresh.

The transcript logs don't include token accounting, so they aren't used. Missing or unpriced models aren't assigned an invented price. The newest generation record of a conversation also holds the conversation itself and can be very large, so OpenUsage reads only the token counts from it and never loads the rest.

## Troubleshooting

- **"Start Antigravity or run `agy` to see live quotas."** — open the Antigravity app, run `agy`, or start an Antigravity session in T3 Code, then refresh. If one is already running, check that it's signed in and up to date.
- **The weekly meters show "No data"** — your Antigravity build doesn't expose the quota-summary endpoint yet (only newer builds do). The 5-hour meters still work from the older endpoints; updating Antigravity brings the weekly meters back.
- **Argon Weekly shows "No data"** — the response did not include an enabled, usable separate Argon weekly quota. On Ultra, Argon uses the shared Gemini quota shown by Session and Weekly. Older endpoints may also omit the separate quota. A model appearing in Antigravity's picker does not mean its quota is available.
- **A meter shows "No data"** — Antigravity isn't running, or that pool/window wasn't in the latest response (some tiers only report certain windows). The other meters still update.
- **Spend or usage history shows "No data"** — Antigravity hasn't written usable conversation databases yet. Run an Antigravity or `agy` session, then refresh.
- **Where did the Gemini Pro and Flash meters go?** — merged: both models draw from the one shared Gemini pool, which is now the single Session meter.
- **Quotas look full after heavy use** — the 5-hour windows reset on a rolling basis and the weekly windows once a week; the reset time is shown on each meter.

## Under the hood

OpenUsage looks through the running processes for the app's `language_server` first, then `agy` (on its own or as `agy acp`), then `antigravity acp`. It finds the ports each one listens on and tries them in turn until one answers. Every request goes to `127.0.0.1`.

OpenUsage reads the process list, the ports, and the conversation databases itself. It used to start `ps`, `lsof`, and `sqlite3` for this, which took up most of each refresh.

Newer versions (`agy` 1.6.6 and later, and current desktop builds) refuse local calls that don't include a CSRF token. OpenUsage takes the token from the process's `--csrf_token` argument when there is one. Otherwise it reads the file the process writes for each port, `<gemini dir>/<app data dir>/daemon/cli_<port>.json` (`hub_<port>.json` for the desktop app). The folder follows the process's `--gemini-dir` and `--app-data-dir` flags and defaults to `~/.gemini/antigravity-cli` for `agy` and `~/.gemini/antigravity` for the desktop app. A file that names a different process ID was left behind by a crash and is ignored. Versions that need no token are called without one.

On each process OpenUsage asks the quota-summary endpoint first (`RetrieveUserQuotaSummary`).

The four shared-pool windows use their known bucket IDs. Argon Weekly requires the exact `Gemini 4 Argon` group and one explicitly weekly bucket with a separate ID and usable remaining fraction. Disabled, malformed, or ambiguous Argon quotas are omitted.

Builds without the summary endpoint fall back to the legacy per-model endpoints (`GetUserStatus` / `GetCommandModelConfigs`). Their shared-pool quotas are merged by keeping each pool's worst remaining fraction. Argon entries are excluded because those responses do not identify their quota's pool or period; they cannot supply Argon Weekly. The plan name prefers Antigravity's own `userTier` over the inherited Windsurf plan field. Spend history comes from the generation-accounting protobuf records in each local conversation database.

Thanks to [FelixIsaac](https://github.com/FelixIsaac) for identifying the conversation-database source and contributing the original SQLite/protobuf implementation in [issue #1120](https://github.com/robinebers/openusage/issues/1120) and [pull request #1058](https://github.com/robinebers/openusage/pull/1058).

> Reverse-engineered from the app and language-server binary; endpoints and storage may change without notice.
