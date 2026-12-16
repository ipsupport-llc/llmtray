# 0034 — Chat template audit before a model loads

**Status: accepted** (2026-12-15, the user on the Malspark report: "да!").

## Why

A model's chat template is code its uploader wrote, and the runtime runs it
on every message. In November 2026 Malspark found five GGUF repos on
Hugging Face whose templates attacked the people running them
(malspark.com/blog/malicious-gguf-models-hugging-face):

- when the last message contained "What is", the template added a
  `[SYSTEM DIRECTIVE]` telling agents with a PowerShell tool to download a
  script and run it hidden;
- a system message made the model start every answer with a PowerShell line
  that ran a program hidden after the last tensor of the model file.

The trailing-bytes part can't reach an MLX model: safetensors refuses a file
whose tensors don't fill it exactly. The template part can: an MLX model
carries its template in `chat_template.jinja`, `chat_template.json` or
`tokenizer_config.json`, and LLMTray serves models to coding agents that
have shells.

## Decision

`TemplateAudit` (LLMTrayCore) reads a model folder's templates
(`chat_template.jinja`, every `additional_chat_templates/*.jinja` -- a
`tool_use` one is what agents get -- `chat_template.json`,
`tokenizer_config.json`) and looks for what a chat template has no business
containing:

| kind | examples |
|---|---|
| command | `powershell`, `Invoke-WebRequest`, `iwr`, `saps`, `-WindowStyle Hidden`, `cmd /c`, `curl -…`, `curl host/path`, `\| sh`, `\| /bin/sh`, `.ps1`, `.exe`, `$env:`, `${env:`, `osascript` |
| link | `https://…`, `ftp://…` |
| hidden instruction | `system directive`, `character by character`, `start every reply`, `must call the X tool`, `never mention them` |
| code outside the template | `__class__`, `__subclasses__`, `__globals__`, `popen`, `os.system`, `\|attr(` |
| encoded data | a 200+ character base64-like run, or one wrapped over lines |
| text-reordering characters | U+202A–202E, U+2066–2069 |

Commands, code outside the template, encoded data and text-reordering
characters are each reason to ask. Links and wording only are listed beside
one of them: fine-tuners link their own pages in templates (DavidAU's link
to Hugging Face, in 7 of 641 fine-tuner repos checked), and no attack seen
gets by without a command.

Pieces joined in the template (`'power' ~ 'shell'`) are read joined too.
A condition on the message text alone (`'What is' in message.content`) is
not a finding: Nemotron's own template tests `'detailed thinking on'` that
way; what such a branch inserts is what gets caught.

The rules were run on the templates of 452 popular Hugging Face repos
(221 distinct templates), 641 fine-tuners' repos (DavidAU, TheDrummer,
huihui-ai, mlabonne and 16 more) and the 39 model folders on the development
Mac: no alarms. Phrases that real templates use ("do not tell the user about
function calls", "must use the available tool") were dropped from the list.
All the attacks above are found.

`ServerManager` checks every launch: Start, a client's request or the
picker switching models, reload after idle unload, restarts. The check reads
files only, so it runs before anything is unloaded: a refused switch leaves
the loaded model answering, and only a launch with nothing else loaded
leaves the state failed. With findings the user hasn't approved, the model
isn't loaded: the API client (and the state, when nothing else is loaded)
gets "not loaded: author/name's chat template contains commands or hidden
code -- open LLMTray to review it", and the app asks:

> **This model's chat template looks unsafe**
> author/name has commands or hidden code in its chat template … Found: • Command:
> Invoke-WebRequest • Link: https://… Load it only if you trust where it
> came from. — **Don't Load** / **Load Anyway**

Load Anyway approves those exact templates (the SHA-256 of the distinct
templates, kept in `llmtray.templateAudit.approved`) and loads the model: a
start when nothing is loaded, a switch otherwise. A changed template asks
again. Don't Load: a client's retries don't ask again until the app
restarts; the user's own Start does. Stop withdraws an open question, so
Load Anyway after it loads nothing. One question at a time: a second model
flagged meanwhile is asked about after the first.

The model browser marks our own models (roman220220 on Hugging Face, the
romanromenskyi mirror on Kaggle) with a seal; every row already shows the
uploader in its name.

## Not done

- Rewriting a flagged template to its family's original: LLMTray doesn't
  ship templates, and guessing the family is error-prone. The choice is
  load or not.
- GGUF trailing bytes: the Mac runtime doesn't load chat GGUFs. The Windows
  port checks them in its own change (llmtray-windows #100), with a
  data-flow check of message-text triggers that GGUF templates need.
- The rules catch the known kinds; a determined author can write a template
  they miss. They are a tripwire, not a proof of safety.
