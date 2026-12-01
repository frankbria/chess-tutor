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

## One-time setup

The deploy stops at its first step, naming what is missing, until these exist. Each value is
new for this repository; none is copied from another repo.

1. **Tailscale OAuth client** (admin console > Settings > Trust credentials, formerly OAuth
   clients > new OAuth credential): scope *Auth Keys* with write access, tag `tag:ci` only. Save its ID and secret as repository
   secrets `TS_CLIENT_ID` and `TS_AUTH_SECRET`. The workflow requests exactly `tag:ci`, which
   must equal the client's whole tag set; the tailnet policy already lets `tag:ci` reach
   `tag:staging-server`.
2. **SSH deploy key**: `ssh-keygen -t ed25519 -N '' -C chess-tutor-ci -f chess-tutor-ci`.
   Append `chess-tutor-ci.pub` to root's `~/.ssh/authorized_keys` on the box. Save the
   private key as secret `STAGING_SSH_KEY`, and `root` as `STAGING_SSH_USER` (`deploy.sh`
   writes an nginx site and runs certbot, so it needs root).
3. **Host**: the box's MagicDNS name as secret `STAGING_TS_HOST`.
4. **Pinned host key**: on the box,
   `awk '{print "chess-tutor-staging", $1, $2}' /etc/ssh/ssh_host_ed25519_key.pub`;
   save the line as secret `STAGING_KNOWN_HOSTS`. Every ssh/scp refuses any other key.
