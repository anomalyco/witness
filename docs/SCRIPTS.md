# Scripts and Script Projects

Witness stores saved teleprompter scripts locally on your iPhone in `Documents/Scripts/`. Each script acts as a project: when you record with it active, every take is numbered automatically, linked in `info.json`, and saved with a snapshot of the exact text you read in `slate/script.json`.

No account, cloud service, or outbound connection is used. All four loading paths below are local.

## 1. Direct file drop (`Documents/Scripts/`)

Copy `.md`, `.markdown`, `.txt`, or `.json` files into `Documents/Scripts/` using `devicectl`, Finder, the iOS Files app, or AirDrop. Witness checks the folder when it launches, returns to the foreground, or opens **Scripts**.

With Xcode's `devicectl` (replace `<device>` with your iPhone's name or identifier from `xcrun devicectl list devices`):

```sh
xcrun devicectl device copy to \
  --device <device> \
  --domain-type appDataContainer \
  --domain-identifier anomaly.witness \
  --source ./why-fake-backgrounds.md \
  --destination Documents/Scripts/why-fake-backgrounds.md
```

- Dropped `.md`, `.markdown`, and `.txt` files are imported into canonical `Documents/Scripts/<id>.json` files and the dropped source file is removed once the write succeeds. Re-dropping a file with the same `id` (or filename stem) updates the script and keeps its `createdAt` timestamp.
- Dropped `.json` files can be a single script object, a JSON array `[{"title": "...", "body": "..."}]`, or `{"scripts": [...]}` (up to 100 scripts, 1 MB max per file).
- Script IDs must start with an ASCII letter or digit and contain only `A-Z`, `a-z`, `0-9`, `.`, `_`, or `-` (1–80 characters, no `..`, no trailing `.`). Symlinks, hidden files, and files over 1 MB are ignored.

### Markdown and frontmatter format

YAML frontmatter is optional. All fields are optional:

```markdown
---
id: why-fake-backgrounds-look-fake
title: Why Fake Backgrounds Look Fake
notes: Hold up the grey and chrome ball during the lighting beat.
camera: front
wpm: 145
beats:
  - Hook
  - Black Levels
  - Edge Light
  - Wrap
---

## Hook
Most fake backgrounds give themselves away in the first half second, and it is almost never the resolution.

[Cut to raw plate]

## Black Levels
Look at the darkest shadow behind my shoulder compared to the shadow under my chin.
```

| Field | Values | Notes |
| --- | --- | --- |
| `id` | Safe slug or UUID | Used as `<id>.json` and for upserts. Defaults to a slug of the filename or title. |
| `title` | String (max 120 chars) | Falls back to a leading `# Title` heading, then the filename. |
| `notes` | String (max 2,000 chars) | Shown in the Script Project view (props, framing, angle). Supports `\|` and `>` blocks. |
| `camera` | `front`, `back`, or `both` | Applied when you tap **Record Take N** (if supported by the iPhone). |
| `wpm` | Integer (`100`–`220`) | Default `140`. Used for read-time estimates and Auto-Scroll. |
| `beats` | Inline `[a, b]` or `- item` list | Optional fallback when the body has no `##` headings. |
| `archived` | `true` or `false` | Also accepts `isArchived`, `is_archived`, or `done`. |

- **Headings (`## Beat`)** become tappable jump points in the teleprompter and are skipped by voice-following and word counts.
- **Bracketed cues (`[Hold up chrome ball]`)** stay visible, subtly dimmed, as visual reminders and are skipped by voice-following and word counts. Single-line `[ride]` and `[doors]` continue to trigger Practical Light cues.

### Canonical JSON format (`Documents/Scripts/<id>.json`)

```json
{
  "id": "why-fake-backgrounds-look-fake",
  "title": "Why Fake Backgrounds Look Fake",
  "body": "## Hook\nMost fake backgrounds...",
  "notes": "Hold up the grey and chrome ball during the lighting beat.",
  "camera": "front",
  "wpm": 145,
  "createdAt": "2026-12-28T20:00:00.000Z",
  "updatedAt": "2026-12-28T20:00:00.000Z",
  "isArchived": false
}
```

## 2. Local Wi-Fi HTTP API (Send to Mac)

Open **Library → ••• → Send to Mac** (or **Settings → Send to Mac**) and tap **Start**. The server is off by default, stops when you close Send to Mac, and pauses in the background.

When **Require PIN** is on (the default), pass the 6-digit PIN in `X-Witness-PIN` or `Authorization: Bearer <pin>` (JSON `POST` requests may also include a top-level `"pin"` field). Query-parameter `?pin=` is not accepted on `/api/scripts`. Missing or wrong PINs return `401` with exponential backoff and lockout on repeated failures. Request bodies are capped at 1 MB and require `Content-Length`.

### List scripts and linked takes

```sh
curl -sS -H "X-Witness-PIN: 123456" \
  "http://<iphone-ip>:<port>/api/scripts"
```

Returns a JSON array of scripts, each with `id`, `title`, `wpm`, `isArchived`, `createdAt`, `updatedAt`, `takeCount`, `circledTakeCount`, and `takes` (`id`, `folderName`, `takeNumber`, `duration`, `circled`, `createdAt`, `health`, `sizeBytes`, `downloadPath`, `filesPath`, plus `manifestPath` and `scriptSnapshotPath` when present).

### Add or update a script (JSON, batch, or Markdown)

Single JSON object (returns `201` with the saved script object):

```sh
curl -sS -X POST \
  -H "X-Witness-PIN: 123456" \
  -H "Content-Type: application/json" \
  -d '{
    "id": "hologram-prop",
    "title": "The $0.40 Hologram Prop",
    "notes": "Angle the acrylic sheet 45 degrees away from the window.",
    "camera": "both",
    "wpm": 140,
    "body": "## Hook\nThis entire hologram is a scrap of clear acrylic.\n\n[Tilt clear acrylic sheet]"
  }' \
  "http://<iphone-ip>:<port>/api/scripts"
```

Batch JSON array or `{"scripts": [...]}` (returns `201` with `{"scripts": [...], "count": N}`):

```sh
curl -sS -X POST \
  -H "Authorization: Bearer 123456" \
  -H "Content-Type: application/json" \
  --data-binary @batch.json \
  "http://<iphone-ip>:<port>/api/scripts"
```

Markdown or plain text (optional YAML frontmatter, optional `X-Script-Title` and `X-Script-ID` headers):

```sh
curl -sS -X POST \
  -H "X-Witness-PIN: 123456" \
  -H "Content-Type: text/markdown; charset=utf-8" \
  -H "X-Script-Title: Matching Handheld Lens Shake" \
  --data-binary @lens-shake.md \
  "http://<iphone-ip>:<port>/api/scripts"
```

### Get one script and download its circled takes

```sh
curl -sS -H "X-Witness-PIN: 123456" \
  "http://<iphone-ip>:<port>/api/scripts/hologram-prop"
```

Each entry in `takes` includes `circled` and `downloadPath` (for example `/api/takes/2026-12-28%2015.12.04.witness/bundle.tar`). Download a take with:

```sh
curl -sS -H "X-Witness-PIN: 123456" \
  "http://<iphone-ip>:<port>/api/takes/<encoded-folder>/bundle.tar" \
  -o take.tar
```

### Delete or archive a script

Deleting a script removes only its file in `Documents/Scripts/`. Recorded `.witness` takes are never deleted.

```sh
# Delete the script file
curl -sS -X DELETE -H "X-Witness-PIN: 123456" \
  "http://<iphone-ip>:<port>/api/scripts/hologram-prop"

# Or archive instead of deleting
curl -sS -X DELETE -H "X-Witness-PIN: 123456" \
  "http://<iphone-ip>:<port>/api/scripts/hologram-prop?archive=true"
```

## 3. URL scheme (`witness://script`) and file import

Opening a `witness://script` link (or opening a `.md`/`.txt` file in Witness) **always** shows a preview sheet with **Cancel**, **Save**, and **Save & Record**. Links never silently write files or start recording. If a recording is in progress, the sheet waits until it stops. Payloads are capped at 64 KB (decoded).

Query parameters (short scripts):

```text
witness://script?title=Quick%20Breakdown&camera=front&wpm=140&notes=Hold%20up%20the%20prop&body=%23%23%20Hook%0AHere%20is%20how%20this%20shot%20works.
```

Base64url-encoded UTF-8 JSON (longer scripts or batches; accepts a single object, an array, or `{"scripts": [...]}`):

```sh
DATA=$(python3 -c 'import base64,json,sys; print(base64.urlsafe_b64encode(json.dumps({"title":"Quick Breakdown","camera":"front","body":"## Hook\nHere is how this shot works."}).encode()).decode().rstrip("="))')
echo "witness://script?data=${DATA}"
```

Inside **Scripts**, you can also tap **••• → Import File…** (`.md`, `.txt`, `.json`) or **Paste Script**.

## 4. Apple Shortcuts (App Intents)

Witness includes two built-in Shortcuts actions:

- **Add Script to Witness** — accepts `Title`, `Script`, and optional `Notes`, `Camera` (`Front`, `Back`, `Both`), `Words per Minute`, and `Script ID`. Saves directly to `Documents/Scripts/` without opening the app.
- **Open Script in Witness** — opens Witness straight to the chosen saved script.

## How takes link back to a script

Recording with an active script keeps `.witness` `info.json` at **`version: 2`** and adds optional fields:

```json
{
  "format": "witness",
  "version": 2,
  "title": "Why Fake Backgrounds Look Fake · Take 2",
  "script_id": "why-fake-backgrounds-look-fake",
  "script_title": "Why Fake Backgrounds Look Fake",
  "script_take_number": 2
}
```

It also writes `slate/script.json` (included in `manifest.sha256.json`) with the exact script text as read, so editing or deleting the script later never breaks a recorded take:

```json
{
  "schema": 1,
  "script_id": "why-fake-backgrounds-look-fake",
  "script_title": "Why Fake Backgrounds Look Fake",
  "take_number": 2,
  "body": "## Hook\n...",
  "notes": "Hold up the grey and chrome ball during the lighting beat.",
  "camera": "front",
  "wpm": 145,
  "beats": [
    { "index": 0, "title": "Hook", "word_index": 0 }
  ],
  "scroll_mode": "voice",
  "beat_timestamps": [
    { "index": 0, "title": "Hook", "word_index": 0, "t_host": 1204.12, "elapsed_s": 0.0 }
  ],
  "captured_at": "2026-12-28T20:12:04.000Z",
  "script_updated_at": "2026-12-28T20:00:00.000Z"
}
```

`scroll_mode` is `"voice"`, `"auto"`, `"voice_fallback_auto"` (when Voice-Follow automatically fell back to Auto-Scroll), or `"tap"`. `beat_timestamps` is omitted when no beats were reached. Existing takes can also be assigned to or removed from a script in **Take → Info**, which updates `info.json`, `slate/script.json`, and `manifest.sha256.json`.