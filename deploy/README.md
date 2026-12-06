# AlpenGlow backend: where it runs and how to deploy

The backend is a self-hosted Supabase stack on the server `84.247.184.195`
(Contabo, Ubuntu 24.04; since 2 Nov 2026), reached at
`https://api.alpenglowglobal.com` (nginx with TLS in front of Kong). The
frontend (`AlpenGlow/*.html`, `*.js`) is on Cloudflare Pages and deploys on a
`git push`; the backend does not.

The same server also runs Perfect Study Space (PSS) in its own, separate stack
(`pss-*` containers, `https://api.perfectstudyspace.in`). Neither stack can
affect the other; never stop or change `pss-*` containers from this repo.

## Deploy the backend

After any change to `supabase/functions/*` or `supabase/migrations/*.sql`:

```bash
git pull
bash deploy/vps-deploy.sh
```

It mirrors `supabase/functions/` to the server (a function missing from your
checkout is removed there), applies only the migrations not yet recorded in
`public._migrations_applied`, and restarts the edge-functions container.
It needs your SSH key on `deploy@84.247.184.195` (see
`scripts/setup-new-laptop.sh`; password login is off).

## On the server

| What | Where |
|---|---|
| AlpenGlow stack (`supabase-*` containers; Studio is stopped on purpose) | `~/projects/alpenglow-global/backend` |
| Secrets (`.env`) | only on the server, never in git |
| Health check every 5 minutes, alert emails | `~/ops/healthcheck.sh` (`--status` for a summary) |
| Backups every 6 hours, gpg-encrypted, 14 days, copy in Cloudflare R2 | `~/ops/backup-nightly.sh`, `~/backups` |
| Restore (keeps table permissions) | `~/ops/restore-public.sh`, never a plain `psql < dump` |
| Monthly restore test (2nd, 05:00 CET) | `~/ops/restore-test.sh` |
| Security updates nightly 03:30 IST; full update first Sunday 04:00 IST, with a report email | systemd timers, `~/ops/install-auto-updates.sh` |

The source of every `~/ops` script, the disaster-recovery plan and the full
record of the move are in `deploy/server-migration/` (`DISASTER-RECOVERY.md`
first for a rebuild). Change a script there first, then copy it to the server.

## Older files in this folder

`01-vps-setup.sh`, `02-migrate-data.sh`, `03-deploy-functions.sh`,
`04-apply-frontend-values.sh`, `generate-keys.js` and
`docker-compose.override.yml` are from the first move (Supabase cloud to the
old VPS `169.58.43.191`, which is no longer used). They are kept for reference
only; do not run them against the current server.
