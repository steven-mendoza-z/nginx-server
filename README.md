# nginx-server

Reusable reverse proxy and TLS infrastructure for application servers. This repository does not deploy itself: an application repository calls the reusable workflow in [`.github/workflows/deploy.yml`](.github/workflows/deploy.yml) as part of its own deployment.

Each application environment calls this workflow with its own GitHub Environment name, secrets, and target server. The `deployment_environment` input selects the Environment in the caller repository, so deployment secrets remain scoped to that environment. Each target server gets its own Nginx proxy and persistent certificate directory. No central list of applications or destinations is maintained here.

## What the workflow does

The reusable workflow:

1. Checks out this repository and copies the Compose file, runtime email, and install script to the consumer's target server.
2. Installs Docker Engine and Compose v2 on a new Debian/Ubuntu server when missing. The SSH user must have `sudo` access for installation.
3. Creates `nginx-proxy-net` if it does not exist, then starts or updates Nginx and the ACME companion.
4. Waits for all four containers to run, validates the Nginx configuration with `nginx -t`, and fails with container status and logs if startup does not succeed.

Before changing containers, the server script checks that ports 80 and 443 are not already held by a different listener. Resolve any conflict before deployment; this prevents a new proxy rollout from disrupting an existing web service.

The proxy uses Docker discovery through `docker-socket-proxy`. Only that filter mounts the host Docker socket. Nginx has no Docker API access; the generator and ACME companion use a private Docker API network. Application services must join the external `nginx-proxy-net` network and set `VIRTUAL_HOST`, `LETSENCRYPT_HOST`, and `LETSENCRYPT_EMAIL`; set `VIRTUAL_PORT` when the app's listening port cannot be inferred. DNS for each hostname must resolve to that server, and ports 80/443 must be reachable. Start the app after this workflow so ACME can discover it and request a certificate.

The socket filter allows container listing and event watching. It denies general write requests, but allows container stop, restart, and kill operations so the generator and ACME companion can signal/reload containers. Those operations are not restricted to only the proxy containers, and container inspection can expose other containers' environment metadata. Treat the filter and the generator/ACME containers as privileged infrastructure; do not run untrusted containers with access to the private filter network. Nginx and application containers cannot reach the filter network directly.

## Call from an application workflow

Call this as a job in an application's deployment workflow. The `version` input selects the infrastructure files that are installed.

```yaml
jobs:
  proxy:
    uses: steven-mendoza-z/nginx-server/.github/workflows/deploy.yml@main
    with:
      host: ${{ vars.HOST }}
      username: ${{ vars.HOST_USER }}
      port: ${{ vars.HOST_PORT }}
      email: ${{ vars.EMAIL }}
      deployment_environment: Production
      version: latest
      install_path: nginx-infra
      # Optional overrides. Applications must join the selected network.
      # network_name: nginx-proxy-net
      # proxy_container_name: nginx-proxy
      # acme_container_name: nginx-proxy-acme
      # docker_gen_container_name: nginx-proxy-gen
      # socket_proxy_container_name: nginx-socket-proxy
    secrets:
      ssh_private_key: ${{ secrets.SSH_PRIVATE_KEY }}
      ssh_host_fingerprint: ${{ vars.SSH_HOST_FINGERPRINT }}
      # Required only if this repository is private and the caller's GITHUB_TOKEN
      # cannot read it:
      # repository_token: ${{ secrets.INFRA_REPO_READ_TOKEN }}

  app:
    needs: proxy
    # Run the application's existing deploy steps here.
```

Configure `HOST`, `HOST_USER`, `HOST_PORT` (use `22` if unset), `EMAIL`, and `SSH_HOST_FINGERPRINT` as repository or organization variables, or resolve environment-scoped variables in a preceding job and pass them as outputs. Configure `SSH_PRIVATE_KEY` as a secret in the GitHub Environment named by `deployment_environment`; the caller must pass it through the `ssh_private_key` mapping. The call job itself cannot select an environment, so the reusable workflow's `deploy` job selects it. `SSH_HOST_FINGERPRINT` is the server's SSH host-key fingerprint (not the deploy user's key); obtain it from a trusted server console with `ssh-keygen -l -f /etc/ssh/ssh_host_ed25519_key.pub` and store the `SHA256:...` field. SCP and SSH verify it before connecting. Each target can use a different environment and target server.

The `version` input accepts `latest` (the current `main` branch), a published semantic version tag such as `v1.2.3`, or a full 40-character commit SHA. For a release deployment, pin both the reusable workflow reference and `version` to the same release. For the newest code, use `@main` and `version: latest`.

For private repositories, enable access to this reusable workflow under the infrastructure repository's Actions settings and pass a read-only token as `repository_token` if the default caller token cannot check out the infrastructure files.

The calling application workflow should run this job before its app deployment job and declare `needs: proxy` on the app job. All application stacks that use a given server should join the same proxy network and use the same proxy; the default network name is `nginx-proxy-net`. Although network and container names can be customized to avoid naming collisions, **a server can run only one public proxy** because only one service can bind its host ports 80 and 443. Share one `install_path` and proxy per server/environment.

### Migrating an existing proxy

Plan a maintenance window because the old and new proxies cannot both bind ports 80 and 443. Keep the old proxy running while copying its state, then stop it immediately before the first deployment of this workflow:

```sh
mkdir -p "$HOME/nginx-infra/nginx"
sudo rsync -a --chown="$(id -un):$(id -gn)" /path/to/current/nginx/ "$HOME/nginx-infra/nginx/"
# Back up the copied state before switching proxies.
tar -czf "$HOME/nginx-infra-nginx-backup.tgz" -C "$HOME/nginx-infra" nginx
```

Copy the full `nginx` directory, including `certs`, `vhost.d`, `html`, `conf.d`, and `acme`. Confirm the new install path matches the path used in the copy. Stop the old Compose project without deleting its data, then run the consumer workflow. Confirm the proxy job reports all four containers running, Nginx configuration valid, Docker API reads allowed, and container creation denied before deploying the application stack. Keep the backup until HTTPS and certificate renewal are confirmed. If ports are occupied, the workflow stops and reports the listening sockets; it does not stop the existing service automatically.

## Server and Compose details

- Compose definition: [`docker-compose.infra.yml`](docker-compose.infra.yml)
- Server bootstrap/update script: [`.github/scripts/deploy-infra.sh`](.github/scripts/deploy-infra.sh)
- Network: external Docker network `nginx-proxy-net`
- Persistent ACME and Nginx state: `nginx/certs`, `nginx/vhost.d`, `nginx/html`, `nginx/conf.d`, and `nginx/acme` under the installation directory
- Automatic Docker installation: Debian or Ubuntu with `apt-get`, `sudo`, and outbound package registry access. Other Linux distributions are supported only when Docker Engine and Compose v2 are installed and running before deployment.
- Required server access: SSH plus Docker access; the deployment user must be able to use Docker directly or run it with `sudo`.
- Network access: inbound TCP ports 80 and 443, DNS records resolving to the server, and outbound HTTPS access to Let's Encrypt and container registries.
- Pinned image tags: Nginx `1.31.9-alpine`, nginx-proxy docker-gen `1.11-dockergen`, ACME companion `2.8.2`, and socket proxy `3.4.9-r0-ls109`. Update these deliberately after reviewing upstream releases.

The workflow is safe to rerun: it preserves the installation directory and certificate/ACME state and updates containers with `docker compose up -d`. It does not remove the Compose project or prune volumes.

The socket proxy has no published host port and sits on an internal Compose network. Only `docker-socket-proxy` mounts `/var/run/docker.sock`; the mount's `:ro` flag protects the socket file from writes, while the proxy's API rules restrict requests. `ALLOW_RESTARTS=1` grants stop/restart/kill API operations and can affect any container on the host. The supported image does not scope those operations by container ID.

Container metadata access can reveal environment variables from containers on the host. Docker discovery requires this access; only trusted proxy infrastructure should connect to the socket proxy. Image tags are version-pinned but not digest-pinned; for immutable deployment inputs, pin verified per-platform image digests.
