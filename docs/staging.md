# Staging

Staging is **https://chess.frankbria.net**, on the owner's shared staging box (other apps
run there too). It deploys the way frankbria/auto-author deploys to the same box. Addresses,
logins and firewall details are in the operator's private infrastructure runbook, not here.

```
nginx :443  chess.frankbria.net   site chess-tutor.conf, Let's Encrypt (certbot, ECDSA)
  /api/  -> 127.0.0.1:8410  backend  (/api stripped, buffering off for server-sent events)
  /      -> 127.0.0.1:3410  frontend
/opt/chess-tutor/  docker-compose.yml, docker-compose.staging.yml, deploy.sh (shipped each deploy)
                   .env (created once with CHESS_TUTOR_LLM_PROVIDER=none; then the box's own)
volume chess-tutor_chess_tutor_data   SQLite database and the Maia-3 weights
```

Ports, domain and paths are set at the top of `deploy/staging/deploy.sh`.

## Deploying

1. **Build Images** (`build-images.yml`) runs on every push to `main` that changes the app and
   publishes `ghcr.io/frankbria/chess-tutor-backend:sha-<short>` and
   `ghcr.io/frankbria/chess-tutor-frontend:sha-<short>-staging`. The frontend bakes in the
   repository variable `STAGING_API_BASE_URL` (`https://chess.frankbria.net/api`).
2. Run **Deploy Staging** (`deploy-staging.yml`, Actions > Run workflow) with that `sha-` tag:

   ```bash
   gh workflow run deploy-staging.yml -f image_tag=sha-abc1234
   ```

   It joins the tailnet, SSHes to the box and runs `deploy.sh`, which pulls the tag, starts
   it, waits for both services to answer 200, and adds the nginx site if it is missing or
   changed (`nginx -t` before every reload; the previous file is restored if the test fails).
   The first deploy also requests the certificate. Nothing else on the box is restarted.

**Roll back** by running Deploy Staging with an earlier `sha-` tag.

The coach is off on staging (`CHESS_TUTOR_LLM_PROVIDER=none`). To turn it on, edit
`/opt/chess-tutor/.env` on the box and deploy again; the deploy never overwrites that file.

**Check a deploy** with the E2E suite, from `frontend/`:

```bash
E2E_COACH=off E2E_BASE_URL=https://chess.frankbria.net E2E_API_URL=https://chess.frankbria.net/api \
  npx playwright test -c e2e/playwright.config.ts
```

`E2E_COACH=off` skips the one flow that needs the coach, which is off here. The suite's games stay
in staging's database and its resignations lower the player's rating. To clear **every** game,
rating and setting on staging (the model weights stay), on the box:

```bash
docker exec chess-tutor-backend-1 sh -c 'rm -f /data/chess_tutor.db*' && docker restart chess-tutor-backend-1
```

## One-time setup

The deploy stops at its first step, naming what is missing, until these exist. Each value is
new for this repository; none is copied from another repo. Save all six as secrets of the
`staging` environment (Settings > Environments > staging), not as repository secrets: that
environment only accepts deployments from `main`, so no other branch can read them.

1. **Tailscale OAuth client** (admin console > Settings > Trust credentials, formerly OAuth
   clients > new OAuth credential): scope *Auth Keys* with write access, tag `tag:ci` only.
   Save its ID and secret as `TS_CLIENT_ID` and `TS_AUTH_SECRET`. The workflow requests
   exactly `tag:ci`, which must equal the client's whole tag set.
2. **SSH deploy key**: `ssh-keygen -t ed25519 -N '' -C chess-tutor-ci -f chess-tutor-ci`.
   Authorize `chess-tutor-ci.pub` for the deploy login named in the private infrastructure
   runbook (`deploy.sh` writes an nginx site and runs certbot, so that login needs those
   rights). Save the private key as `STAGING_SSH_KEY` and the login name as
   `STAGING_SSH_USER`.
3. **Host**: the box's MagicDNS name as `STAGING_TS_HOST`.
4. **Pinned host key**: on the box,
   `awk '{print "chess-tutor-staging", $1, $2}' /etc/ssh/ssh_host_ed25519_key.pub`;
   save the line as `STAGING_KNOWN_HOSTS`. Every ssh/scp refuses any other key.
