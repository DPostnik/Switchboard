# Switchboard web client

Browser access to the agent chats of your Mac: a static single-page app (Vite, React, TypeScript,
`@supabase/supabase-js`) that talks to the same Supabase project as the iPhone app. The Mac stays the
only executor: the site reads the published state and inserts commands into `remote_commands`.
The protocol is described in `docs/web-client-plan.md`; the Swift sources in `Sources/AppCore/MobileRemote.swift`
and `MobileRealtime.swift` are the source of truth.

## Setup

```sh
cd Web
npm ci
# Local configuration (never commit it): the project URL and the publishable key,
# the same values as `url` and `key` in ~/Library/Application Support/Switchboard/mobile-remote.json.
printf 'VITE_SUPABASE_URL=%s\nVITE_SUPABASE_KEY=%s\n' "<url>" "<publishable key>" > .env.local
npm run dev        # http://localhost:5173
npm test           # vitest: protocol layer and i18n
npm run build      # tsc + vite build into dist/
```

Sign in with the Supabase Auth owner account (email and password); public sign-up stays off.

## Environment variables

| Name | Value |
| --- | --- |
| `VITE_SUPABASE_URL` | `https://<project-ref>.supabase.co` |
| `VITE_SUPABASE_KEY` | Publishable key (`sb_publishable_…`) or the legacy anon key. Never a service role or secret key: the app refuses to start with one. |

Both are baked into the static build, so they must be set in the Vercel project for every environment.

## Deploy (Vercel)

- Vercel project `switchboard-web` (team "daniil's projects"), connected to `DPostnik/Switchboard`; every push to
  `main` deploys automatically. Project root directory: `Web` (framework preset Vite, build `npm run build`, output `dist`).
- The build stamps `index.html` with the version from `scripts/app-version.py`, the same per-commit version as the Mac app
  (`buildVersion.ts`). Vercel clones only the latest commits, so the build first fetches the full history from `origin` or,
  without that remote, from the public GitHub URL. If the version still cannot be computed, the build fails and the previous
  deployment stays live. The build log shows `[switchboard-build] version=... source=... commit=...`.
- The root `.vercelignore` allowlists `Web/`, `VERSION`, `app-identity.json`, `scripts/app-version.py` and `.git`. Vercel also applies it to its
  own clone, so without `.git` the build has no history to count.
- Manual CLI deploys are normally unnecessary. Do not run one from the checkout: it would upload the whole local `.git`,
  including unpushed branches. Export the commit and pass its version; use `-p switchboard-web` from the export's root
  (never from `Web/`, because Vercel's Root Directory is already `Web`):

  ```sh
  export_dir="$(mktemp -d)"
  git archive HEAD VERSION app-identity.json Web scripts/app-version.py .vercelignore | tar -x -C "$export_dir"
  version="$(python3 -B scripts/app-version.py)"
  (cd "$export_dir" && npx vercel deploy -p switchboard-web --build-env SWITCHBOARD_APP_VERSION="$version")
  ```
- `vercel.json` rewrites every path except `/assets/` to `index.html` (single-page app) and adds basic security headers.
  A missing asset is a 404; `index.html` then reloads the page once, because a deployment may still be spreading.
- Domain: `switchboard.daniilpostnik.com` (DNS on Vercel).
- Password sign-in needs no redirect URLs in Supabase Auth.

Sign out ends only this browser's session (`scope: 'local'`). The default global scope would also end the
Mac's and the iPhone's sessions, because all clients share the owner account.

## Layout

- `src/protocol/` – wire types, command construction and validation (mirror of `RemoteCommand.validate()`),
  snapshot delta merge, web transcripts, `switchboard-chat:` links, REST calls, receipts. No React.
  `live.ts` puts streamed text together: the Mac sends it as `live` packets on the private `dictation:<owner>` topic
  (`RemoteLiveReply.swift`), and the database gets a message once, when it is finished. The tab says `live: 1` in its Presence and
  sends `watch` with the chat on screen; without an answer it drops `live`, and the Mac writes the growing text to the database again.
- `src/sync/engine.ts` – Realtime channel (`remote:<owner>`, Presence role `phone`), synchronization and command delivery.
- `src/components/` – the React UI, drawn after the Mac app (`AppPalette`, sidebar, transcript, composer).
  `src/styles.css` holds the palette (light from `AppPalette.swift`, dark from `prefers-color-scheme`). `src/i18n/` – Russian and English strings.
- `src/preview/` – dev-only sample data: `npm run dev`, then open `/?preview=1` (add `&lang=ru|en`, `&theme=dark`,
  `&screen=signin`, `&mac=offline`, `&restart=pending|restarting`, `&server=offline`). It uses an in-memory engine, never creates a Supabase client and sends nothing; the dev server
  swaps the entry (`vite.config.ts`, `apply: 'serve'`), so production builds do not contain it.

- `src/remarq.ts` – design feedback with [web-remarq](https://www.npmjs.com/package/web-remarq): toggle **WebRemarq** in Web settings (Tools) or open the site with `?remarq=1` to mark elements
  by click or voice, then copy the report and paste it into an agent chat. The browser remembers the choice; turn the switch off or use `?remarq=0` to hide it. Without
  it the package is never downloaded. Also works with `/?preview=1&remarq=1`.

### Original files and PsyWiki

Apply the five `20261206` migrations in timestamp order to the same Supabase
project used by the Mac and iPhone. Use an unversioned private Storage bucket.
Before the cleanup migration, provision the project HTTPS origin as
`project_url` and a server-only service-role JWT as
`attachment_cleanup_service_jwt` in Supabase Vault. The cleanup job uses the
Storage API every 15 minutes (after `202612300003_remote_attachment_cleanup_interval.sql`). Check the cron run status and Storage usage in that
project. Keep these Vault values out of the web and iOS configuration.

The Mac's Mobile access settings include **Accept original files**, initially
off. Set it before enabling mobile access. Both clients accept AAC, M4A, MP3,
PNG, JPEG and WebP files up to 128 MiB. A transfer uses 4 MiB objects and
expires after 24 hours. An interrupted upload requires selecting the same file
in the same chat and client. After the server confirms the command, processing
can continue with the client closed. The Mac must be running to process it.

For PsyWiki, use synthetic recordings for acceptance. The project needs its
existing Deepgram and transcript encryption permissions. Mac job receipts track
the journal under the user's default local state directory. A project that
overrides XDG_STATE_HOME needs the same journal location for both the job and
the host. Only chat-scoped image and video IDs resolve through the original download
command. The Mac retains immutable slide copies for later revisions.

### Videos in chats

Apply `202612290001_remote_video.sql` to let the Mac send videos (MP4, M4V, MOV,
WebM, up to 40 MiB). The Mac publishes a poster frame and an opaque ID for a
video that a message links to, under the same folder rules as local images. The
browser requests the bytes when the user opens the video. Without this migration
or **Accept original files**, video links stay plain text.

### Any file and message timestamps

Apply both `20261230` migrations in this order. Each one can be applied again.

- `202612300001_remote_any_file.sql` (after `202612290001_remote_video.sql`): clients can upload any file to the
  Mac as `application/octet-stream`, up to 128 MiB. Downloads keep the audio, image and video types. Without it,
  `remote_attachment_version()` stays 1 and clients offer only the audio and image types.
- `202612300002_remote_web_timestamps.sql` (after `202611100001_remote_web_images.sql`): messages store their time
  (`at`) and the duration of a reply (`duration`). Older Macs omit both, and the values stay empty.

### Attachment cleanup interval

Apply `202612300003_remote_attachment_cleanup_interval.sql` (after
`202612060002_remote_attachment_cleanup.sql`, safe to apply again) to run the
`switchboard-attachment-cleanup` pg_cron job every 15 minutes (`*/15 * * * *`)
instead of every minute. Throughput is up to 512 objects per 15 minutes; the
24-hour TTL for unhandled attachments is unchanged.
